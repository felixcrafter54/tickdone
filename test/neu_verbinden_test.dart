// Offline gestartet: Anmeldung und Sync müssen nachgeholt werden, sobald
// wieder eine Verbindung möglich ist – ohne Neustart der App.
import 'dart:async';

import 'package:caldav/caldav.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tickdone/models/aufgabe.dart';
import 'package:tickdone/services/caldav_service.dart';
import 'package:tickdone/services/lokaler_speicher.dart';
import 'package:tickdone/services/vtodo_patch.dart';
import 'package:tickdone/services/zugangsspeicher.dart';
import 'package:tickdone/state/app_state.dart';

class FakeZugang extends Zugangsspeicher {
  Zugang? zugang =
      const Zugang(server: 'server', benutzer: 'b', passwort: 'p');

  @override
  Future<Zugang?> laden() async => zugang;

  @override
  Future<void> speichern({
    required String server,
    required String benutzer,
    required String passwort,
    String? aufloesung,
  }) async =>
      zugang = Zugang(server: server, benutzer: benutzer, passwort: passwort);

  @override
  Future<void> loeschen() async => zugang = null;
}

class FakeCalDav extends CalDavService {
  bool netz = false;
  bool falschesPasswort = false;
  bool _verbunden = false;
  int versuche = 0;
  final List<String> geschrieben = [];

  /// Wenn gesetzt, wartet verbinden() darauf.
  Completer<void>? bremse;

  @override
  bool get istVerbunden => _verbunden;

  @override
  Future<void> verbinden({
    required String serverUrl,
    required String benutzer,
    required String passwort,
  }) async {
    versuche++;
    final netzBeimStart = netz;
    await bremse?.future;
    if (!netzBeimStart) throw const NichtErreichbarFehler('kein Netz');
    if (falschesPasswort) throw Exception('Anmeldung fehlgeschlagen');
    _verbunden = true;
  }

  @override
  void trennen() => _verbunden = false;

  @override
  Future<List<Calendar>> ladeAufgabenlisten() async => [liste('a'), liste('b')];

  @override
  Future<List<Aufgabe>> ladeAufgaben(Calendar liste) async {
    // So meldet das echte Paket ein Verbindungsproblem beim Laden.
    if (!netz) throw const CalDavException('Failed to list todos: weg');
    return liste.uid == 'b' ? [aufgabe()] : [];
  }

  @override
  Future<Aufgabe> schreibeRoh(Uri href, String ical,
      {String? ifMatch,
      bool ifNoneMatch = false,
      IcalPatch? beiKonflikt,
      bool neuAnlegen = true}) async {
    final neu = Aufgabe.ausICalendar(ical, etag: 'e2', href: href)!;
    geschrieben.add(neu.titel);
    return neu;
  }
}

Calendar liste(String uid) => Calendar(
      uid: uid,
      href: Uri.parse('https://server/$uid/'),
      displayName: uid,
      supportedComponents: const ['VTODO'],
    );

Aufgabe aufgabe() => Aufgabe.ausICalendar(
      neuesVTodoIcal(uid: 'u1', titel: 'Alt'),
      etag: 'e1',
      href: Uri.parse('https://server/b/u1.ics'),
    )!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeCalDav caldav;
  late FakeZugang zugang;
  late AppState state;

  /// App offline gestartet, Liste "b" aus dem Cache geöffnet.
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final cache = LokalerSpeicher(SharedPreferences.getInstance());
    await cache.speichern(Schnappschuss(
      listen: [liste('a'), liste('b')],
      aufgabenProListe: {
        'a': [],
        'b': [aufgabe()],
      },
    ));
    caldav = FakeCalDav();
    zugang = FakeZugang();
    state = AppState(zugang, null, cache, caldav);
    await state.ladeCache();
    await state.automatischAnmelden();
    await state.oeffneListe(liste('b'));
  });

  test('offline gestartet zeigt Offline-Hinweis statt Fehlermeldung', () {
    expect(state.offline, isTrue);
    expect(state.fehlermeldung, isNull);
    expect(state.aufgabenFehler, isNull);
    expect(state.aufgabenLaden, isFalse);
  });

  test('Netz wieder da: meldet an, synct und behält die offene Liste',
      () async {
    await state.setzeTitel('u1', 'Offline geändert');
    state.waehleAufgabe('u1');
    caldav.netz = true;

    await state.aktualisieren();

    expect(state.istVerbunden, isTrue);
    expect(state.offline, isFalse);
    expect(caldav.geschrieben, ['Offline geändert']);
    expect(state.ausstehendeAnzahl, 0);
    expect(state.aktiveListe?.uid, 'b');
    expect(state.aktiveAufgabeUid, 'u1');
  });

  test('"Jetzt syncen" meldet nach Offline-Start ebenfalls an', () async {
    await state.setzeTitel('u1', 'X');
    caldav.netz = true;
    await state.synchronisiereJetzt();
    expect(caldav.geschrieben, ['X']);
  });

  test('offene Smart-Liste bleibt beim Neuverbinden offen', () async {
    state.oeffneSmartliste(Smartliste.wichtig);
    caldav.netz = true;
    await state.aktualisieren();
    expect(state.istVerbunden, isTrue);
    expect(state.aktiveSmartliste, Smartliste.wichtig);
  });

  test('Netz kommt während eines scheiternden Versuchs zurück', () async {
    caldav.versuche = 0;
    caldav.bremse = Completer();
    final erster = state.aktualisieren();
    await pumpEventQueue();
    caldav.netz = true;
    final zweiter = state.aktualisieren();
    caldav.bremse!.complete();
    await Future.wait([erster, zweiter]);

    expect(state.istVerbunden, isTrue);
    expect(caldav.versuche, 2); // nacheinander, nicht parallel
  });

  test('Abmelden während der Anmeldung stellt das Konto nicht wieder her',
      () async {
    caldav.netz = true;
    caldav.bremse = Completer();
    final anmeldung = state.aktualisieren();
    await pumpEventQueue();
    await state.abmelden();
    caldav.bremse!.complete();
    await anmeldung;

    expect(zugang.zugang, isNull);
    expect(state.aufgabenlisten, isEmpty);
    expect(state.aufgaben, isEmpty);
  });

  test('falsches Passwort im Hintergrund wird als Fehler gezeigt', () async {
    caldav
      ..netz = true
      ..falschesPasswort = true;
    await state.aktualisieren();
    expect(state.aufgabenFehler, contains('Anmeldung fehlgeschlagen'));
  });

  test('Laden scheitert am Netz (CalDavException): Offline, kein Fehler',
      () async {
    caldav.netz = true;
    await state.aktualisieren();
    await pumpEventQueue();
    caldav.netz = false;

    await state.aktualisieren();

    expect(state.offline, isTrue);
    expect(state.aufgabenFehler, isNull);
    expect(state.aufgabeMitUid('u1'), isNotNull);
  });

  test('vor dem Laden des Caches wird nicht angemeldet', () async {
    final frisch = FakeCalDav()..netz = true;
    await AppState(zugang, null, null, frisch).aktualisieren();
    expect(frisch.versuche, 0);
  });
}
