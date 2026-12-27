// Regressionstests: Direktes Speichern, Löschen, Verschieben und Neuladen
// müssen sich mit der Sync-Queue abgleichen – sonst gehen Änderungen verloren.
//
// Der Server ist ein kleiner HTTP-Nachbau mit ETags; der echte CalDavService
// (If-Match, 412-Behandlung) läuft also mit.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:caldav/caldav.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tickdone/models/aufgabe.dart';
import 'package:tickdone/services/caldav_service.dart';
import 'package:tickdone/services/lokaler_speicher.dart';
import 'package:tickdone/services/sync_queue.dart';
import 'package:tickdone/services/vtodo_patch.dart';
import 'package:tickdone/state/app_state.dart';

class TestServer implements HttpClientAdapter {
  final Map<String, ({String ical, String etag})> dateien = {};
  bool erreichbar = true;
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
        return antwort(201, '', dateien[pfad]!.etag);
      case 'DELETE':
        if (da == null) return antwort(404);
        dateien.remove(pfad);
        return antwort(204);
      default:
        return da == null ? antwort(404) : antwort(200, da.ical, da.etag);
    }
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
