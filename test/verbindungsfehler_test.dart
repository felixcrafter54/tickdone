// Offline-Erkennung gegen den ECHTEN CalDavService und das echte Paket, mit
// einem kleinen lokalen HTTP-Server. Bewusst ohne Flutter-Test-Binding (das
// würde alle HTTP-Aufrufe abfangen).
import 'dart:io';

import 'package:caldav/caldav.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:tickdone/services/caldav_service.dart';

const _antwort = '''<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
  <D:response><D:href>/caldav/</D:href><D:propstat><D:prop>
    <D:current-user-principal><D:href>/caldav/</D:href></D:current-user-principal>
    <C:calendar-home-set><D:href>/caldav/</D:href></C:calendar-home-set>
  </D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
</D:multistatus>''';

void main() {
  late HttpServer server;
  late CalDavService dienst;
  late Uri basis;
  var status = 207;

  Future<void> verbinde() => dienst.verbinden(
      serverUrl: '$basis', benutzer: 'b', passwort: 'p');

  Future<Object> fehlerVon(Future<void> Function() arbeit) async {
    try {
      await arbeit();
    } catch (fehler) {
      return fehler;
    }
    fail('Es wurde ein Fehler erwartet');
  }

  setUp(() async {
    status = 207;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    basis = Uri.parse('http://127.0.0.1:${server.port}/caldav/');
    server.listen((anfrage) async {
      await anfrage.drain<void>();
      anfrage.response.statusCode = status;
      if (status == 207) anfrage.response.write(_antwort);
      await anfrage.response.close();
    });
    dienst = CalDavService();
  });

  tearDown(() async {
    dienst.trennen();
    await server.close(force: true);
  });

  Calendar liste() =>
      Calendar(uid: 'a', href: basis.resolve('a/'), displayName: 'a');

  test('Laden bei weggebrochenem Server ist ein Verbindungsfehler', () async {
    await verbinde();
    await server.close(force: true);
    final fehler = await fehlerVon(() => dienst.ladeAufgaben(liste()));
    expect(fehler, isA<CalDavException>());
    expect(istVerbindungsfehler(fehler), isTrue);
  });

  test('Laden: Proxy-502 ist offline, 403 und 500 nicht', () async {
    await verbinde();
    for (final (code, erwartet) in [(502, true), (403, false), (500, false)]) {
      status = code;
      final fehler = await fehlerVon(() => dienst.ladeAufgaben(liste()));
      expect(istVerbindungsfehler(fehler), erwartet, reason: '$code');
    }
  });

  test('Anmelden ohne erreichbaren Server ist ein Verbindungsfehler',
      () async {
    await server.close(force: true);
    final fehler = await fehlerVon(verbinde);
    expect(fehler, isA<NichtErreichbarFehler>());
    expect(istVerbindungsfehler(fehler), isTrue);
  });

  test('falsches Passwort oder falscher Pfad gilt nicht als offline',
      () async {
    for (final code in [401, 404]) {
      status = code;
      expect(istVerbindungsfehler(await fehlerVon(verbinde)), isFalse,
          reason: '$code');
    }
  });

  test('Trennen während des Verbindens lässt keine Verbindung zurück',
      () async {
    final laufend = fehlerVon(verbinde);
    dienst.trennen();
    await laufend;
    expect(dienst.istVerbunden, isFalse);
  });

  test('unbrauchbare Antworten gelten nicht als offline', () {
    expect(istVerbindungsfehler(const ParseException('x')), isFalse);
    expect(istVerbindungsfehler(const DiscoveryException('x')), isFalse);
    expect(
        istVerbindungsfehler(
            const CalDavException('Failed to parse calendar list: x')),
        isFalse);
    expect(istVerbindungsfehler(DioException(requestOptions: RequestOptions())),
        isTrue);
  });
}
