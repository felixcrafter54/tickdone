// Regressionstests: Direktes Speichern, Löschen, Verschieben und Neuladen
// müssen sich mit der Sync-Queue abgleichen – sonst gehen Änderungen verloren.
//
// Der Server ist ein kleiner HTTP-Nachbau mit ETags; der echte CalDavService
// (If-Match, 412-Behandlung) läuft also mit. Wie in der Web-Version hinter
// nginx liefert GET nur die index.html, nie eine Aufgabe.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:caldav/caldav.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tickdone/models/aufgabe.dart';
import 'package:tickdone/services/caldav_service.dart';
import 'package:tickdone/services/lokaler_speicher.dart';
import 'package:tickdone/services/sync_queue.dart';
import 'package:tickdone/services/vtodo_patch.dart';
import 'package:tickdone/state/app_state.dart';
import 'package:tickdone/ui/aufgabe_detail_screen.dart';

class TestServer implements HttpClientAdapter {
  final Map<String, ({String ical, String etag})> dateien = {};
  bool erreichbar = true;

  /// false = Server schickt beim PUT keinen ETag mit (erlaubt).
  bool etagBeimPut = true;
  int _zaehler = 0;

  /// Methode, die beim nächsten Aufruf angehalten wird, bis [weiter] fertig ist.
  String? halteAn;
  Completer<void> angehalten = Completer();
  Completer<void> weiter = Completer();

  void lege(String pfad, String ical) =>
      dateien[pfad] = (ical: ical, etag: '"e${++_zaehler}"');

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body,
      Future<void>? cancelFuture) async {
    if (!erreichbar) {
      throw DioException.connectionError(requestOptions: o, reason: 'offline');
    }
    final text = body == null
        ? ''
        : utf8.decode([await for (final teil in body) ...teil]);
    if (halteAn == o.method) {
      halteAn = null;
      angehalten.complete();
      await weiter.future;
    }
    ResponseBody antwort(int status, [String inhalt = '', String? etag]) =>
        ResponseBody.fromString(inhalt, status, headers: {
          if (etag != null) 'etag': [etag],
        });

    final pfad = Uri.decodeFull(o.uri.path);
    final da = dateien[pfad];
    final ifMatch = o.headers['If-Match'];
    if (ifMatch != null && ifMatch != da?.etag) return antwort(412);
    if (o.headers['If-None-Match'] == '*' && da != null) return antwort(412);
    switch (o.method) {
      case 'PUT':
        lege(pfad, text);
        return antwort(201, '', etagBeimPut ? dateien[pfad]!.etag : null);
      case 'DELETE':
        if (da == null) return antwort(404);
        dateien.remove(pfad);
        return antwort(204);
      case 'REPORT':
        return antwort(207, _multiget(text));
      case 'GET':
        return antwort(200, '<!DOCTYPE html><html></html>', '"index"');
      default:
        return antwort(405);
    }
  }

  String _multiget(String anfrage) {
    final href = RegExp('<D:href>(.*?)</D:href>').firstMatch(anfrage)![1]!;
    final da = dateien[Uri.decodeFull(href)];
    final inhalt = da == null
        ? '<D:status>HTTP/1.1 404 Not Found</D:status>'
        : '<D:propstat><D:prop><D:getetag>${da.etag}</D:getetag>'
            '<C:calendar-data>${const HtmlEscape().convert(da.ical)}'
            '</C:calendar-data></D:prop>'
            '<D:status>HTTP/1.1 200 OK</D:status></D:propstat>';
    return '<?xml version="1.0"?><D:multistatus xmlns:D="DAV:" '
        'xmlns:C="urn:ietf:params:xml:ns:caldav"><D:response>'
        '<D:href>$href</D:href>$inhalt</D:response></D:multistatus>';
  }

  @override
  void close({bool force = false}) {}
}

class TestCalDav extends CalDavService {
  TestCalDav(this.server) {
    final dio = Dio(BaseOptions(
        validateStatus: (status) => status != null && status < 400));
    dio.httpClientAdapter = server;
    client = CalDavClient.withDio(baseUrl: 'https://server/', dio: dio);
  }

  final TestServer server;

  @override
  late final CalDavClient client;

  @override
  bool get istVerbunden => true;

  @override
  Future<List<Aufgabe>> ladeAufgaben(Calendar liste) async {
    if (!server.erreichbar) {
      throw DioException(requestOptions: RequestOptions(path: ''));
    }
    return [
      for (final e in server.dateien.entries)
        if (e.key.startsWith(liste.href.path))
          // Wie viele echte Server: "@" im Dateinamen kodiert zurückgeben.
          Aufgabe.ausICalendar(e.value.ical,
              etag: e.value.etag,
              href: Uri.parse(
                  'https://server${e.key.replaceAll('@', '%40')}'))!,
    ];
  }

  @override
  Future<List<Calendar>> ladeAufgabenlisten() async => [liste('a'), liste('b')];
}

Calendar liste(String uid) => Calendar(
      uid: uid,
      href: Uri.parse('https://server/$uid/'),
      displayName: uid,
      supportedComponents: const ['VTODO'],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestServer server;
  late LokalerSpeicher cache;

  /// Laufende Hintergrundarbeit (Sync, Snapshot) abwarten.
  Future<void> ruhe() => pumpEventQueue(times: 200);

  Future<AppState> neuerState() async {
    final state = AppState(null, null, cache, TestCalDav(server));
    await state.ladeCache();
    return state;
  }

  /// State mit Liste "a" offen, Aufgabe "u1" vom Server geladen + im Snapshot.
  Future<AppState> geladenerState() async {
    final state = await neuerState();
    await state.listenNeuLaden();
    await state.oeffneListe(liste('a'));
    await ruhe();
    return state;
  }

  Aufgabe amServer(String pfad) =>
      Aufgabe.ausICalendar(server.dateien[pfad]!.ical)!;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    cache = LokalerSpeicher(SharedPreferences.getInstance());
    server = TestServer()
      ..lege('/a/u1.ics', neuesVTodoIcal(uid: 'u1', titel: 'Alt'));
  });

  test('neuere direkte Änderung wird nicht vom Queue-Eintrag überschrieben',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.setzeTitel('u1', 'A');
    expect(state.ausstehendeAnzahl, 1);

    server.erreichbar = true;
    await state.setzeTitel('u1', 'B');
    await ruhe();

    expect(amServer('/a/u1.ics').titel, 'B');
    expect(state.aufgabeMitUid('u1')!.titel, 'B');
    expect(state.ausstehendeAnzahl, 0);
  });

  test('Offline-Änderung übersteht Neustart und weitere Bearbeitung',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.setzeTitel('u1', 'Offline-Titel');
    await ruhe();

    final neu = await neuerState();
    expect(neu.aufgabeMitUid('u1')!.titel, 'Offline-Titel');
    await neu.setzeNotiz('u1', 'Notiz');

    server.erreichbar = true;
    await neu.synchronisiereJetzt();
    expect(amServer('/a/u1.ics').titel, 'Offline-Titel');
    expect(amServer('/a/u1.ics').notiz, 'Notiz');
  });

  test('Bearbeitung nach Neustart baut auch ohne Anzeige auf der Queue auf',
      () async {
    // Direkt gespeicherte Änderung muss ebenfalls im Snapshot stehen.
    final state = await geladenerState();
    await state.setzeTitel('u1', 'Online-Titel');
    await ruhe();
    server.erreichbar = false;

    final neu = await neuerState();
    expect(neu.aufgabeMitUid('u1')!.titel, 'Online-Titel');
    await neu.setzeNotiz('u1', 'Notiz');
    server.erreichbar = true;
    await neu.synchronisiereJetzt();

    expect(amServer('/a/u1.ics').titel, 'Online-Titel');
  });

  test('Smart-Liste lädt nicht über ausstehende Änderungen hinweg', () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.setzeWichtig('u1', true);
    server.erreichbar = true;

    state.oeffneSmartliste(Smartliste.wichtig);
    await ruhe();

    expect(state.wurzelAufgaben.map((a) => a.uid), ['u1']);
  });

  test('offline angelegte Aufgabe bleibt nach Listenwechsel und Neustart',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.erstelleAufgabe('Neu');
    await state.oeffneListe(liste('b'));
    await state.oeffneListe(liste('a'));
    expect(state.wurzelAufgaben.map((a) => a.titel), containsAll(['Alt', 'Neu']));

    final neu = await neuerState();
    expect(neu.wurzelAufgaben.map((a) => a.titel), containsAll(['Alt', 'Neu']));

    // Nach dem Hochladen genau einmal vorhanden (trotz "%40" im href).
    server.erreichbar = true;
    await neu.aufgabenNeuLaden();
    expect(neu.wurzelAufgaben.where((a) => a.titel == 'Neu'), hasLength(1));
    expect(neu.ausstehendeAnzahl, 0);
  });

  test('offline angelegte, dann online gelöschte Aufgabe bleibt gelöscht',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.erstelleAufgabe('Weg damit');
    final uid =
        state.aufgaben.firstWhere((a) => a.titel == 'Weg damit').uid;

    server.erreichbar = true;
    await state.loescheAufgabe(uid);
    await ruhe();

    expect(server.dateien.keys, ['/a/u1.ics']);
    expect(state.ausstehendeAnzahl, 0);
  });

  test('Löschen räumt eine ausstehende Änderung mit ab', () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.setzeTitel('u1', 'A');
    server.erreichbar = true;
    await state.loescheAufgabe('u1');
    await ruhe();

    expect(server.dateien, isEmpty);
    expect(state.ausstehendeAnzahl, 0);
    expect(state.aufgabenFehler, isNull);
  });

  test('offline gelöschte Aufgabe erscheint nach Neustart nicht wieder',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.loescheAufgabe('u1');

    final neu = await neuerState();
    expect(neu.aufgaben, isEmpty);
    server.erreichbar = true;
    await neu.synchronisiereJetzt();
    expect(server.dateien, isEmpty);
  });

  test('Verschieben nimmt die ausstehende Änderung mit, ohne Duplikat',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.setzeTitel('u1', 'A');
    server.erreichbar = true;

    expect(await state.verschiebeAufgabe('u1', liste('b')), isTrue);
    await ruhe();

    expect(server.dateien.keys, ['/b/u1.ics']);
    expect(amServer('/b/u1.ics').titel, 'A');
    expect(state.ausstehendeAnzahl, 0);
  });

  test('offline gescheitertes Verschieben lässt die Aufgabe sichtbar',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;

    expect(await state.verschiebeAufgabe('u1', liste('b')), isFalse);

    expect(state.aufgabeMitUid('u1'), isNotNull);
    expect(state.aufgabenFehler, contains('Verschieben fehlgeschlagen'));
  });

  test('Race: Änderung während des laufenden Syncs geht nicht verloren',
      () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.setzeTitel('u1', 'A');
    server.erreichbar = true;

    server.halteAn = 'PUT';
    final sync = state.synchronisiereJetzt();
    await server.angehalten.future;
    final aenderung = state.setzeNotiz('u1', 'während Sync');
    await ruhe();
    server.weiter.complete();
    await Future.wait([sync, aenderung]);
    await ruhe();

    expect(amServer('/a/u1.ics').titel, 'A');
    expect(amServer('/a/u1.ics').notiz, 'während Sync');
    expect(state.aufgabeMitUid('u1')!.notiz, 'während Sync');
    expect(state.ausstehendeAnzahl, 0);
  });

  test('Race: Löschen während des laufenden Syncs bleibt gelöscht', () async {
    final state = await geladenerState();
    server.erreichbar = false;
    await state.erstelleAufgabe('Neu');
    final uid = state.aufgaben.firstWhere((a) => a.titel == 'Neu').uid;
    server.erreichbar = true;

    server.halteAn = 'PUT';
    final sync = state.synchronisiereJetzt();
    await server.angehalten.future;
    final loeschen = state.loescheAufgabe(uid);
    await ruhe();
    server.weiter.complete();
    await Future.wait([sync, loeschen]);
    await ruhe();

    expect(server.dateien.keys, ['/a/u1.ics']);
    expect(state.ausstehendeAnzahl, 0);
  });

  test('wartende Änderung überlebt einen Listenwechsel', () async {
    final state = await geladenerState();
    server.halteAn = 'PUT';
    final erste = state.setzeTitel('u1', 'A');
    await server.angehalten.future;
    final zweite = state.setzeNotiz('u1', 'Notiz');
    await state.oeffneListe(liste('b'));
    server.weiter.complete();
    await Future.wait([erste, zweite]);

    expect(amServer('/a/u1.ics').notiz, 'Notiz');
  });

  group('Konflikte mit anderen Geräten', () {
    void fremdGeaendert() => server.lege(
        '/a/u1.ics',
        notizPatch('fremd & <neu>')(
            neuesVTodoIcal(uid: 'u1', titel: 'Alt')));

    test('online: eigene Änderung wird auf den fremden Stand angewendet',
        () async {
      final state = await geladenerState();
      fremdGeaendert();
      await state.setzeTitel('u1', 'Eigen');

      expect(amServer('/a/u1.ics').titel, 'Eigen');
      expect(amServer('/a/u1.ics').notiz, 'fremd & <neu>');
      expect(state.ausstehendeAnzahl, 0);
      expect(state.aufgabenFehler, isNull);
    });

    test('offline: nachgeholte Änderung bleibt nicht in der Queue hängen',
        () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeTitel('u1', 'Eigen');
      server.erreichbar = true;
      fremdGeaendert();
      await state.synchronisiereJetzt();

      expect(amServer('/a/u1.ics').titel, 'Eigen');
      expect(state.ausstehendeAnzahl, 0);
      expect(state.aufgabenFehler, isNull);
    });

    test('offline: fremde Änderung an anderem Feld bleibt erhalten', () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeErledigt('u1', true);
      server.erreichbar = true;
      fremdGeaendert();
      await state.synchronisiereJetzt();

      expect(amServer('/a/u1.ics').erledigt, isTrue);
      expect(amServer('/a/u1.ics').notiz, 'fremd & <neu>');
      // Auch hier sofort sichtbar.
      expect(state.aufgabeMitUid('u1')!.notiz, 'fremd & <neu>');
      expect(state.ausstehendeAnzahl, 0);
    });

    test('offline: mehrere Felder, auch über einen Neustart hinweg', () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeTitel('u1', 'Eigen');
      final neu = await neuerState();
      await neu.setzeWichtig('u1', true);
      server.erreichbar = true;
      fremdGeaendert();
      await neu.synchronisiereJetzt();

      final a = amServer('/a/u1.ics');
      expect((a.titel, a.wichtig, a.notiz), ('Eigen', true, 'fremd & <neu>'));
    });

    test('offline: beim selben Feld gewinnt die eigene Änderung', () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeTitel('u1', 'Eigen');
      server.erreichbar = true;
      server.lege(
          '/a/u1.ics', neuesVTodoIcal(uid: 'u1', titel: 'Fremder Titel'));
      await state.synchronisiereJetzt();
      expect(amServer('/a/u1.ics').titel, 'Eigen');
    });

    final beideFassungen = matches(RegExp(
        r'^eigen\n\n--- Andere Version \(\d\d\.\d\d\.\d{4}, \d\d:\d\d\) ---'
        r'\nfremd & <neu>$'));

    test('Notiz offline auf beiden Seiten geändert: beide Fassungen bleiben',
        () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeNotiz('u1', 'Zwischenstand');
      final neu = await neuerState();
      await neu.setzeNotiz('u1', 'eigen');
      server.erreichbar = true;
      fremdGeaendert();
      await neu.synchronisiereJetzt();

      expect(amServer('/a/u1.ics').notiz, beideFassungen);
      expect(neu.aufgabeMitUid('u1')!.notiz, beideFassungen);
      expect(neu.ausstehendeAnzahl, 0);
    });

    test('Notiz online auf beiden Seiten geändert: beide Fassungen bleiben',
        () async {
      final state = await geladenerState();
      fremdGeaendert();
      await state.setzeNotiz('u1', 'eigen');
      expect(amServer('/a/u1.ics').notiz, beideFassungen);
      expect(state.aufgabeMitUid('u1')!.notiz, beideFassungen);
    });

    test('Notiz mehrfach offline geändert, Server unverändert: ohne Zusatz',
        () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeNotiz('u1', 'eins');
      await state.setzeNotiz('u1', 'zwei');
      server.erreichbar = true;
      await state.synchronisiereJetzt();
      expect(amServer('/a/u1.ics').notiz, 'zwei');
    });

    group('bei offener Detailansicht', () {
      final notizFeld = find.byWidgetPredicate((w) =>
          w is TextField && w.decoration?.hintText == 'Notiz hinzufügen …');
      String text(WidgetTester t) =>
          t.widget<TextField>(notizFeld).controller!.text;

      Future<AppState> oeffne(WidgetTester t) async {
        final state = (await t.runAsync(geladenerState))!;
        await t.pumpWidget(ChangeNotifierProvider.value(
          value: state,
          child: const MaterialApp(home: AufgabeDetailScreen(uid: 'u1')),
        ));
        return state;
      }

      Future<void> fremdLaden(WidgetTester t, AppState state) async {
        fremdGeaendert();
        await t.runAsync(() async {
          await state.oeffneListe(liste('a'));
          await ruhe();
        });
        await t.pump();
      }

      Future<void> schliesse(WidgetTester t) async {
        await t.runAsync(() async {
          await t.pumpWidget(const SizedBox());
          await ruhe();
        });
      }

      testWidgets('unbearbeitet: Feld folgt, Schließen überschreibt nichts',
          (t) async {
        final state = await oeffne(t);
        await fremdLaden(t, state);
        expect(text(t), 'fremd & <neu>');
        await schliesse(t);
        expect(amServer('/a/u1.ics').notiz, 'fremd & <neu>');
      });

      testWidgets('gerade in Bearbeitung: beide Fassungen bleiben', (t) async {
        final state = await oeffne(t);
        await t.enterText(notizFeld, 'eigen');
        await fremdLaden(t, state);
        expect(text(t), 'eigen'); // Eingabe wird nicht gestört.
        await schliesse(t);
        expect(amServer('/a/u1.ics').notiz, beideFassungen);
      });
    });

    test('Neuanlage, deren Antwort verloren ging, überschreibt nichts',
        () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.erstelleAufgabe('Neu');
      final neu = state.aufgaben.firstWhere((a) => a.titel == 'Neu');
      await state.setzeTitel(neu.uid, 'Neu 2');
      // Der Server hatte sie doch bekommen, ein anderes Gerät ergänzte etwas.
      final pfad = '/a/${neu.uid}.ics';
      server.lege(pfad, notizPatch('fremd')(neu.rohIcal));
      server.erreichbar = true;
      await state.synchronisiereJetzt();

      expect(amServer(pfad).titel, 'Neu 2');
      expect(amServer(pfad).notiz, 'fremd');
      expect(state.ausstehendeAnzahl, 0);
    });

    test('ohne bekannten ETag wird nicht blind überschrieben', () async {
      final state = await geladenerState();
      state.aufgaben = [
        Aufgabe.ausICalendar(server.dateien['/a/u1.ics']!.ical,
            href: Uri.parse('https://server/a/u1.ics'))!,
      ];
      server.erreichbar = false;
      await state.setzeTitel('u1', 'Eigen');
      server.erreichbar = true;
      fremdGeaendert();
      await state.synchronisiereJetzt();
      expect(amServer('/a/u1.ics').titel, 'Eigen');
      expect(amServer('/a/u1.ics').notiz, 'fremd & <neu>');
    });

    test('Eintrag aus 1.1.5 (ohne Felder) wird weiterhin gesendet', () async {
      await cache.speichereQueue(SyncQueue()
        ..merkePut(
          uid: 'u1',
          href: 'https://server/a/u1.ics',
          ical: neuesVTodoIcal(uid: 'u1', titel: 'Alte Version'),
          ifMatch: '"veraltet"',
        ));
      final state = await neuerState();
      await state.synchronisiereJetzt();
      expect(amServer('/a/u1.ics').titel, 'Alte Version');
      expect(state.ausstehendeAnzahl, 0);
    });

    test('Verschieben mit ausstehender Änderung: beide Stände, kein Duplikat',
        () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeTitel('u1', 'Eigen');
      server.erreichbar = true;
      fremdGeaendert();

      expect(await state.verschiebeAufgabe('u1', liste('b')), isTrue);
      expect(server.dateien.keys, ['/b/u1.ics']);
      expect(amServer('/b/u1.ics').titel, 'Eigen');
      expect(amServer('/b/u1.ics').notiz, 'fremd & <neu>');
      expect(state.ausstehendeAnzahl, 0);
    });

    test('Server ohne ETag beim PUT: ETag wird nachgeholt', () async {
      server.etagBeimPut = false;
      final state = await geladenerState();
      await state.setzeTitel('u1', 'Eigen');

      expect(state.ausstehendeAnzahl, 0);
      expect(state.aufgabeMitUid('u1')!.etag, server.dateien['/a/u1.ics']!.etag);
    });
  });

  group('Aufgabe am Server gelöscht', () {
    test('online geändert: wird mit der Änderung neu angelegt', () async {
      final state = await geladenerState();
      server.dateien.clear();
      await state.setzeTitel('u1', 'Eigen');

      expect(amServer('/a/u1.ics').titel, 'Eigen');
      expect(state.ausstehendeAnzahl, 0);
    });

    test('offline geändert: Eintrag blockiert nicht, Änderung bleibt',
        () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.setzeTitel('u1', 'Eigen');
      server.erreichbar = true;
      server.dateien.clear();
      await state.synchronisiereJetzt();

      expect(amServer('/a/u1.ics').titel, 'Eigen');
      expect(state.ausstehendeAnzahl, 0);
      expect(state.aufgabenFehler, isNull);
    });

    group('und hier nur umsortiert: bleibt gelöscht', () {
      setUp(() => server.lege(
          '/a/u2.ics', neuesVTodoIcal(uid: 'u2', titel: 'Zweite')));

      Future<void> pruefe(AppState state) async {
        await ruhe();
        expect(server.dateien.keys, ['/a/u2.ics']);
        expect(state.aufgaben.map((a) => a.uid), ['u2']);
        expect(state.ausstehendeAnzahl, 0);
        expect(state.aufgabenFehler, isNull);
        // Auch nach einem Offline-Neustart nicht wieder da.
        server.erreichbar = false;
        expect((await neuerState()).aufgaben.map((a) => a.uid), ['u2']);
      }

      test('online', () async {
        final state = await geladenerState();
        server.dateien.remove('/a/u1.ics');
        await state.ordneAufgabenNeu(0, 1);
        await pruefe(state);
      });

      test('offline', () async {
        final state = await geladenerState();
        server.erreichbar = false;
        await state.ordneAufgabenNeu(0, 1);
        expect(state.ausstehendeAnzahl, 2);
        server.erreichbar = true;
        server.dateien.remove('/a/u1.ics');
        await state.synchronisiereJetzt();
        await pruefe(state);
      });

      test('umsortiert UND bearbeitet: Bearbeitung bleibt erhalten', () async {
        final state = await geladenerState();
        server.erreichbar = false;
        await state.ordneAufgabenNeu(0, 1);
        await state.setzeTitel('u1', 'Eigen');
        server.erreichbar = true;
        server.dateien.remove('/a/u1.ics');
        await state.synchronisiereJetzt();
        expect(amServer('/a/u1.ics').titel, 'Eigen');
      });

      test('offline neu angelegt und umsortiert wird angelegt', () async {
        final state = await geladenerState();
        server.erreichbar = false;
        await state.erstelleAufgabe('Neu');
        await state.ordneAufgabenNeu(0, 2);
        server.erreichbar = true;
        await state.synchronisiereJetzt();
        expect(server.dateien, hasLength(3));
        expect(state.ausstehendeAnzahl, 0);
      });
    });

    test('auch mit "%40" im Dateinamen', () async {
      const pfad = '/a/x@tickdone.ics';
      server.lege(pfad, neuesVTodoIcal(uid: 'x', titel: 'Alt'));
      final state = await geladenerState();
      server.lege(pfad, neuesVTodoIcal(uid: 'x', titel: 'Fremd'));
      await state.setzeTitel('x', 'Eigen');
      expect(amServer(pfad).titel, 'Eigen');
      server.dateien.remove(pfad);
      await state.setzeTitel('x', 'Wieder da');
      expect(amServer(pfad).titel, 'Wieder da');
    });

    test('offline ebenfalls gelöscht: gilt als erledigt', () async {
      final state = await geladenerState();
      server.erreichbar = false;
      await state.loescheAufgabe('u1');
      server.erreichbar = true;
      server.dateien.clear();
      await state.synchronisiereJetzt();

      expect(server.dateien, isEmpty);
      expect(state.ausstehendeAnzahl, 0);
      expect(state.aufgabenFehler, isNull);
    });
  });

  test('bestaetige lässt einen inzwischen ersetzten Eintrag stehen', () {
    final q = SyncQueue()
      ..merkePut(uid: 'u1', href: 'h', ical: 'A', ifMatch: 'e1');
    final gesendet = q.eintragFuer('u1')!;
    q.merkePut(uid: 'u1', href: 'h', ical: 'B', ifMatch: 'e1');
    q.bestaetige(gesendet);
    expect(q.eintragFuer('u1')!.ical, 'B');
    q.bestaetige(q.eintragFuer('u1')!);
    expect(q.istLeer, isTrue);
  });
}
