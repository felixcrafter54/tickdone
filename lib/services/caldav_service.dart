import 'dart:convert';

import 'package:caldav/caldav.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:xml/xml.dart';

import '../models/aufgabe.dart';
import 'vtodo_patch.dart';

/// Der Server war auf keinem der versuchten Wege erreichbar (kein Netz,
/// Server aus) – im Unterschied zu falschen Zugangsdaten oder Pfaden.
class NichtErreichbarFehler implements Exception {
  final String meldung;
  const NichtErreichbarFehler(this.meldung);

  @override
  String toString() => meldung;
}

/// Die Aufgabe wurde am Server gelöscht und soll nicht neu angelegt werden.
class AmServerGeloescht implements Exception {
  const AmServerGeloescht();

  @override
  String toString() => 'Die Aufgabe wurde am Server gelöscht.';
}

/// Ob ein Fehler ein Verbindungsproblem ist (offline) oder eine echte
/// Antwort des Servers.
///
/// - Native App: DNS-/Verbindungsfehler ("Failed host lookup") → keine
///   Antwort → kein Status.
/// - Web hinter dem nginx-Reverse-Proxy: erreicht der Proxy den CalDAV-Server
///   nicht, kommt 502/503/504 zurück; ein abgebrochener Browser-XHR gibt 0.
///
/// Beide Fehlertypen kommen vor: Direkte WebDAV-Aufrufe (PUT/DELETE) werfen
/// [DioException], die Lade-Methoden des Pakets verpacken sie in
/// [CalDavException].
bool istVerbindungsfehler(Object fehler) {
  bool ohneAntwort(int? status) =>
      status == null || const {0, 502, 503, 504}.contains(status);
  return switch (fehler) {
    NichtErreichbarFehler() => true,
    DioException() => ohneAntwort(fehler.response?.statusCode),
    // Diese haben nie einen Status: Der Server hat geantwortet, aber
    // unbrauchbar.
    DiscoveryException() || ParseException() => false,
    CalDavException() => ohneAntwort(fehler.statusCode) &&
        !fehler.message.startsWith('Failed to parse'),
    StateError() => true, // z.B. "Nicht verbunden"
    _ => false,
  };
}

/// Kapselt die CalDAV-Verbindung zum Server.
///
/// Der Nutzer gibt meist nur die Domain ein. Das Paket `caldav` übernimmt die
/// eigentliche Discovery (.well-known/caldav, Principal, Calendar-Home).
/// Zusätzlich probieren wir gängige Pfad-Kandidaten durch (siehe Spec,
/// Abschnitt 2), falls der Server kein .well-known anbietet.
class CalDavService {
  CalDavClient? _client;
  String? _verbundeneUrl;

  /// Zählt Verbindungsversuche/Trennungen. So merkt ein noch laufender
  /// [verbinden]-Aufruf, dass er überholt ist (z.B. Abmelden währenddessen).
  int _versuch = 0;

  bool get istVerbunden => _client != null;

  /// Die URL, mit der die Verbindung geklappt hat
  /// (wird später gecacht, um Discovery-Requests zu sparen).
  String? get verbundeneUrl => _verbundeneUrl;

  CalDavClient get client {
    final c = _client;
    if (c == null) {
      throw StateError('Nicht verbunden – zuerst verbinden() aufrufen.');
    }
    return c;
  }

  /// Baut die Verbindung auf und prüft die Zugangsdaten.
  ///
  /// Probiert nacheinander: eingegebene URL → Ziel von
  /// `<basis>/.well-known/caldav` → `<basis>/caldav/` → `<basis>/radicale/`
  /// (Reihenfolge aus der Spec, Abschnitt 2). Bei falschen Zugangsdaten
  /// (401) wird sofort abgebrochen, weitere Pfade bringen dann nichts.
  ///
  /// WICHTIG: Abschließende Slashes werden bei Kandidaten NICHT entfernt –
  /// manche Server beantworten PROPFIND auf /caldav mit 405,
  /// auf /caldav/ aber korrekt.
  ///
  /// Das .well-known-Ziel muss VOR connect() selbst aufgelöst werden:
  /// connect() prüft die Zugangsdaten per PROPFIND auf der Basis-URL und
  /// scheitert bei Servern wie Nextcloud (CalDAV unter /remote.php/dav),
  /// bevor die paket-interne Discovery .well-known überhaupt probiert.
  Future<void> verbinden({
    required String serverUrl,
    required String benutzer,
    required String passwort,
  }) async {
    trennen();
    final versuch = _versuch;
    var nurVerbindungsfehler = true;

    // Protokoll aller Versuche – landet bei Misserfolg in der Fehlermeldung,
    // damit man sieht, welcher Kandidat woran gescheitert ist.
    final diagnose = <String>[];

    final String basis;
    final kandidaten = <String>[];
    if (kIsWeb) {
      // Im Web läuft CalDAV über einen Same-Origin-Reverse-Proxy (löst CORS).
      // Der nginx reicht sowohl `.well-known` als auch die WebDAV-Methoden an
      // den echten Server durch – die RFC-6764-Discovery funktioniert also
      // über den Proxy. So sind BELIEBIGE Server/Basispfade möglich (nicht mehr
      // fest `/caldav/`). Basis = eigene Domain; die eingegebene URL entfällt.
      basis = _ohneEndSlash(Uri.base.origin);
    } else {
      // Eingegebene URL nur um das Schema ergänzen, sonst unangetastet lassen
      // (ein evtl. vorhandener End-Slash bleibt bewusst erhalten).
      final eingegeben = _ergaenzeSchema(serverUrl.trim());
      basis = _ohneEndSlash(eingegeben);
      kandidaten.add(eingegeben);
    }

    final wellKnownZiel =
        await _loeseWellKnownAuf(basis, benutzer, passwort, diagnose);
    if (wellKnownZiel != null && !kandidaten.contains(wellKnownZiel)) {
      kandidaten.add(wellKnownZiel);
    }
    for (final pfad in ['$basis/caldav/', '$basis/radicale/']) {
      if (!kandidaten.contains(pfad)) {
        kandidaten.add(pfad);
      }
    }

    for (final url in kandidaten) {
      final CalDavClient neu;
      try {
        neu = await CalDavClient.connect(
          baseUrl: url,
          username: benutzer,
          password: passwort,
          // Kürzere Timeouts: offline/lahmer Server scheitert schneller.
          connectTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 20),
          // HTTP nur für lokale Test-Server zulassen (z.B. Radicale im LAN).
          allowInsecure: url.startsWith('http://'),
        );
      } on CalDavException catch (fehler) {
        if (fehler.statusCode == 401) {
          throw Exception('Anmeldung fehlgeschlagen: '
              'Benutzername oder Passwort ist falsch.');
        }
        nurVerbindungsfehler &= istVerbindungsfehler(fehler);
        diagnose.add('$url → $fehler');
        continue;
      } on DioException catch (fehler) {
        final status = fehler.response?.statusCode;
        nurVerbindungsfehler &= istVerbindungsfehler(fehler);
        diagnose.add(
            '$url → ${status != null ? 'HTTP $status' : fehler.type.name}');
        continue;
      } catch (fehler) {
        nurVerbindungsfehler = false;
        diagnose.add('$url → $fehler');
        continue;
      }
      if (versuch != _versuch) {
        neu.close();
        throw Exception('Verbindungsaufbau abgebrochen.');
      }
      _client = neu;
      _verbundeneUrl = url;
      return;
    }
    final meldung = 'Keine CalDAV-Verbindung zu "$basis" möglich.\n'
        'Versuchte Wege:\n${diagnose.map((z) => '  $z').join('\n')}';
    if (nurVerbindungsfehler) throw NichtErreichbarFehler(meldung);
    throw Exception(meldung);
  }

  /// Lädt alle Collections des Nutzers und filtert auf solche,
  /// die Aufgaben (VTODO) unterstützen.
  Future<List<Calendar>> ladeAufgabenlisten() async {
    final alle = await client.getCalendars();
    final mitVtodo = alle.where((liste) => liste.supportsTodos).toList();
    // Manche Server melden kein supported-calendar-component-set.
    // Dann lieber alle Collections anzeigen statt gar keine.
    return mitVtodo.isEmpty ? alle : mitVtodo;
  }

  /// Lädt alle Aufgaben einer Liste – in EINEM REPORT.
  ///
  /// getTodos() schickt genau den calendar-query aus der Spec
  /// (comp-filter VTODO, calendar-data + getetag, KEIN STATUS-Filter)
  /// und liefert das unveränderte iCalendar je Aufgabe mit. Daraus
  /// parsen wir unser eigenes Model.
  Future<List<Aufgabe>> ladeAufgaben(Calendar liste) async {
    final todos = await client.getTodos(liste);
    final aufgaben = <Aufgabe>[];
    for (final todo in todos) {
      final roh = todo.rawIcalendar;
      if (roh == null || roh.isEmpty) continue;
      final aufgabe = Aufgabe.ausICalendar(roh, etag: todo.etag, href: todo.href);
      if (aufgabe != null) {
        aufgaben.add(aufgabe);
      }
    }
    return aufgaben;
  }

  /// Neue Aufgabenliste anlegen – MKCALENDAR mit
  /// supported-calendar-component-set VTODO (Spec, Abschnitt 2).
  Future<void> erstelleListe(String name) async {
    await client.createCalendar(name, supportedComponents: const ['VTODO']);
  }

  /// Liste samt Inhalt löschen (DELETE auf die Collection).
  Future<void> loescheListe(Calendar liste) async {
    await client.deleteCalendar(liste);
  }

  /// Liste umbenennen (Anzeigename der Collection ändern).
  Future<void> benenneListeUm(Calendar liste, String neuerName) async {
    await client.updateCalendar(liste, displayName: neuerName);
  }

  /// Liste duplizieren: neue VTODO-Collection anlegen und alle Aufgaben
  /// hineinkopieren. UIDs werden neu vergeben, Eltern-Bezüge (RELATED-TO)
  /// entsprechend umgehängt, damit die Subtask-Hierarchie erhalten bleibt.
  Future<void> dupliziereListe(Calendar quelle, String neuerName) async {
    final neu = await client.createCalendar(neuerName,
        supportedComponents: const ['VTODO']);
    final aufgaben = await ladeAufgaben(quelle);
    final uidMap = {for (final a in aufgaben) a.uid: neueUid()};
    for (final a in aufgaben) {
      final neueUidWert = uidMap[a.uid]!;
      final neuerParent =
          a.parentUid != null ? uidMap[a.parentUid] : null;
      final ical = kopiereVTodo(a.rohIcal,
          neueUid: neueUidWert, neuerParent: neuerParent);
      final href = neu.href.resolve('$neueUidWert.ics');
      await client.webdavClient
          .put(href.toString(), body: ical, ifNoneMatch: '*');
    }
  }

  /// Aufgabe in eine andere Liste verschieben: unverändertes iCalendar
  /// in die Ziel-Collection legen (If-None-Match: *), dann das Original
  /// löschen. Erst nach erfolgreichem Anlegen wird gelöscht –
  /// so geht bei einem Fehler nichts verloren.
  Future<void> verschiebeAufgabe(Aufgabe aufgabe, Calendar ziel) async {
    final dateiname = aufgabe.href?.pathSegments.lastOrNull ??
        '${aufgabe.uid}.ics';
    final zielHref = ziel.href.resolve(dateiname);
    await client.webdavClient.put(
      zielHref.toString(),
      body: aufgabe.rohIcal,
      ifNoneMatch: '*',
    );
    await loescheAufgabe(aufgabe);
  }

  /// Einzelne Aufgabe löschen (DELETE mit If-Match).
  /// 404 gilt als Erfolg – dann war sie schon weg.
  Future<void> loescheAufgabe(Aufgabe aufgabe) async {
    final href = aufgabe.href;
    if (href == null) return;
    try {
      await client.webdavClient
          .delete(href.toString(), ifMatch: aufgabe.etag);
    } on DioException catch (fehler) {
      if (fehler.response?.statusCode == 404) return;
      rethrow;
    }
  }

  /// Speichert eine Änderung an einer Aufgabe verlustfrei.
  ///
  /// Ablauf nach Spec, Abschnitt 2: Roh-iCalendar patchen (SEQUENCE +1,
  /// LAST-MODIFIED), PUT mit ETag als If-Match. Bei 412 (jemand anders hat
  /// zwischenzeitlich gespeichert): Objekt frisch holen, [patch] erneut
  /// anwenden, nochmal speichern. Wurde sie am Server gelöscht, wird sie mit
  /// der Änderung neu angelegt – eine Bearbeitung geht nie still verloren.
  /// Mit [neuAnlegen] false bleibt sie gelöscht ([AmServerGeloescht]).
  Future<Aufgabe> speichereAenderung(Aufgabe aufgabe, IcalPatch patch,
      {bool neuAnlegen = true}) async {
    final href = aufgabe.href;
    if (href == null) {
      throw StateError('Aufgabe ohne href kann nicht gespeichert werden.');
    }
    try {
      return await _putAufgabe(href, patch(aufgabe.rohIcal), aufgabe.etag);
    } on DioException catch (fehler) {
      if (fehler.response?.statusCode != 412) rethrow;
      final frisch = await _holeAufgabe(href);
      if (frisch == null) {
        if (!neuAnlegen) throw const AmServerGeloescht();
        return _putRoh(href, patch(aufgabe.rohIcal), ifNoneMatch: true);
      }
      return _putAufgabe(href, patch(frisch.ical), frisch.etag);
    }
  }

  /// Legt eine neue Aufgabe (oder mit [parentUid] einen Schritt) an.
  ///
  /// If-None-Match: * verhindert, dass eine bestehende Ressource
  /// überschrieben wird.
  Future<void> erstelleAufgabe(
    Calendar liste, {
    required String titel,
    String? parentUid,
  }) async {
    final uid = neueUid();
    final ical = neuesVTodoIcal(uid: uid, titel: titel, parentUid: parentUid);
    final href = liste.href.resolve('$uid.ics');
    await client.webdavClient.put(
      href.toString(),
      body: ical,
      ifNoneMatch: '*',
    );
  }

  /// Legt ein bereits erzeugtes VTODO an (für optimistische Updates:
  /// Das Model wurde lokal schon gebaut, hier nur noch der PUT).
  /// Liefert den vom Server vergebenen ETag zurück.
  Future<String?> legeAnMitIcal({
    required Uri href,
    required String ical,
  }) async {
    final antwort = await client.webdavClient.put(
      href.toString(),
      body: ical,
      ifNoneMatch: '*',
    );
    return antwort.headers.value('etag');
  }

  /// Schreibt ein fertiges iCalendar an [href] – für die Offline-Sync-Queue,
  /// die die konkrete Absicht (nicht den Patch) gespeichert hat.
  ///
  /// [ifNoneMatch] true = Neuanlage (`If-None-Match: *`). Bei 412 (jemand
  /// anders hat zwischenzeitlich geschrieben) wird der aktuelle Stand frisch
  /// geholt und [beiKonflikt] darauf angewendet – so bleiben fremde Änderungen
  /// an anderen Feldern erhalten; beim selben Feld gewinnt die eigene. Ohne
  /// [beiKonflikt] wird der fremde Stand mit [ical] überschrieben. Wurde die Aufgabe am Server gelöscht, wird
  /// sie neu angelegt (sonst bliebe die Änderung für immer hängen) – außer
  /// [neuAnlegen] ist false, dann [AmServerGeloescht].
  Future<Aufgabe> schreibeRoh(
    Uri href,
    String ical, {
    String? ifMatch,
    bool ifNoneMatch = false,
    IcalPatch? beiKonflikt,
    bool neuAnlegen = true,
  }) async {
    // Ohne bekannten ETag würde ein PUT blind überschreiben – dann gleich mit
    // dem aktuellen Stand abgleichen.
    final blind = ifMatch == null && !ifNoneMatch && beiKonflikt != null;
    if (!blind) {
      try {
        return await _putRoh(href, ical,
            ifMatch: ifNoneMatch ? null : ifMatch, ifNoneMatch: ifNoneMatch);
      } on DioException catch (fehler) {
        if (fehler.response?.statusCode != 412) rethrow;
      }
    }
    final frisch = await _holeAufgabe(href);
    if (frisch == null) {
      if (!neuAnlegen) throw const AmServerGeloescht();
      return _putRoh(href, ical, ifNoneMatch: true);
    }
    final neu = beiKonflikt == null ? ical : beiKonflikt(frisch.ical);
    if (neu == frisch.ical) {
      // Nichts zu ändern, z.B. Neuanlage, deren Antwort verloren ging.
      final da =
          Aufgabe.ausICalendar(frisch.ical, etag: frisch.etag, href: href);
      if (da != null) return da;
    }
    return _putRoh(href, neu, ifMatch: frisch.etag);
  }

  Future<Aufgabe> _putRoh(
    Uri href,
    String ical, {
    String? ifMatch,
    bool ifNoneMatch = false,
  }) async {
    final antwort = await client.webdavClient.put(
      href.toString(),
      body: ical,
      ifMatch: ifMatch,
      ifNoneMatch: ifNoneMatch ? '*' : null,
    );
    final neuerEtag = antwort.headers.value('etag');
    if (neuerEtag == null) {
      final frisch = await _holeAufgabe(href);
      final aufgabe = frisch == null
          ? null
          : Aufgabe.ausICalendar(frisch.ical, etag: frisch.etag, href: href);
      if (aufgabe != null) return aufgabe;
    }
    return Aufgabe.ausICalendar(ical, etag: neuerEtag, href: href)!;
  }

  /// Löscht eine Ressource per href + ETag (für die Sync-Queue).
  /// 404 (schon weg) und 412 (fremde Änderung) gelten als Erfolg – im
  /// Konfliktfall wird ohne If-Match nachgelöscht.
  Future<void> loescheHref(Uri href, String? ifMatch) async {
    try {
      await client.webdavClient.delete(href.toString(), ifMatch: ifMatch);
    } on DioException catch (fehler) {
      final status = fehler.response?.statusCode;
      if (status == 404) return;
      if (status == 412 && ifMatch != null) {
        // Auf eine schon gelöschte Aufgabe antworten Server bei If-Match mit
        // 412 – der zweite Versuch liefert dann 404.
        return loescheHref(href, null);
      }
      rethrow;
    }
  }

  /// PUT einer Aufgabe; liefert das Model zum neuen Serverstand.
  Future<Aufgabe> _putAufgabe(Uri href, String ical, String? etag) async {
    final antwort = await client.webdavClient.put(
      href.toString(),
      body: ical,
      ifMatch: etag,
    );
    final neuerEtag = antwort.headers.value('etag');
    if (neuerEtag == null) {
      // Server liefert beim PUT keinen ETag – Stand frisch holen.
      final frisch = await _holeAufgabe(href);
      final aufgabe = frisch == null
          ? null
          : Aufgabe.ausICalendar(frisch.ical, etag: frisch.etag, href: href);
      if (aufgabe != null) return aufgabe;
    }
    return Aufgabe.ausICalendar(ical, etag: neuerEtag, href: href)!;
  }

  /// Holt das aktuelle iCalendar + ETag einer einzelnen Aufgabe – null, wenn
  /// es sie am Server nicht (mehr) gibt.
  ///
  /// Bewusst per REPORT (calendar-multiget) statt GET: In der Web-Version
  /// beantwortet nginx GET mit der App selbst (index.html) und reicht nur die
  /// WebDAV-Methoden an den CalDAV-Server durch.
  Future<({String ical, String? etag})?> _holeAufgabe(Uri href) async {
    final anfrage = XmlBuilder()
      ..processing('xml', 'version="1.0" encoding="utf-8"');
    anfrage.element('C:calendar-multiget', attributes: {
      'xmlns:D': _davNs,
      'xmlns:C': _caldavNs,
    }, nest: () {
      anfrage.element('D:prop', nest: () {
        anfrage.element('D:getetag');
        anfrage.element('C:calendar-data');
      });
      anfrage.element('D:href', nest: href.path);
    });
    final antwort = await client.webdavClient.report(
      href.resolve('.').toString(),
      body: anfrage.buildDocument().toXmlString(),
    );
    final dokument = XmlDocument.parse(antwort.data ?? '');
    // Genau eine Ressource angefragt: Fehlt calendar-data, meldet der Server
    // sie als nicht vorhanden (404 je Eintrag oder leere Antwort).
    final ical = dokument
        .findAllElements('calendar-data', namespace: _caldavNs)
        .firstOrNull
        ?.innerText;
    if (ical == null || ical.trim().isEmpty) return null;
    return (
      ical: ical,
      etag: dokument
          .findAllElements('getetag', namespace: _davNs)
          .firstOrNull
          ?.innerText,
    );
  }

  static const _davNs = 'DAV:';
  static const _caldavNs = 'urn:ietf:params:xml:ns:caldav';

  /// Verbindung schließen und Zustand zurücksetzen.
  void trennen() {
    _versuch++;
    _client?.close();
    _client = null;
    _verbundeneUrl = null;
  }

  /// Löst `<basis>/.well-known/caldav` auf (RFC 6764) und liefert das
  /// Ziel als zusätzlichen Verbindungs-Kandidaten – oder null, wenn der
  /// Server kein .well-known anbietet.
  ///
  /// Mit Zugangsdaten, weil manche Server (z.B. hinter einem Auth-Proxy)
  /// schon auf .well-known ein 401 schicken statt direkt umzuleiten.
  /// Erlaubt der Server kein GET (405), wird PROPFIND probiert.
  Future<String?> _loeseWellKnownAuf(String basis, String benutzer,
      String passwort, List<String> diagnose) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      followRedirects: false,
      // Nichts als Fehler werten – wir wollen den Status selbst auswerten.
      validateStatus: (status) => status != null,
      headers: {
        'Authorization':
            'Basic ${base64Encode(utf8.encode('$benutzer:$passwort'))}',
      },
    ));
    final wellKnownUrl = '$basis/.well-known/caldav';
    const redirects = {301, 302, 307, 308};
    try {
      var antwort = await dio.get<void>(wellKnownUrl);
      var status = antwort.statusCode ?? 0;

      // Manche Server erlauben auf .well-known kein GET,
      // leiten aber bei PROPFIND um.
      if (status == 405) {
        antwort = await dio.request<void>(
          wellKnownUrl,
          options: Options(method: 'PROPFIND', headers: {'Depth': '0'}),
        );
        status = antwort.statusCode ?? 0;
      }

      if (redirects.contains(status)) {
        final ziel = antwort.headers.value('location');
        if (ziel != null && ziel.isNotEmpty) {
          // Ziel unverändert übernehmen – insbesondere den End-Slash
          // NICHT abschneiden (sonst z.B. 405 statt 207).
          final aufgeloest = Uri.parse('$basis/').resolve(ziel).toString();
          diagnose.add('.well-known/caldav → HTTP $status nach $aufgeloest');
          return aufgeloest;
        }
        diagnose.add('.well-known/caldav → HTTP $status ohne Location');
        return null;
      }
      // 2xx ohne Redirect: .well-known ist selbst der Endpunkt.
      if (status >= 200 && status < 300) {
        diagnose.add('.well-known/caldav → HTTP $status (direkter Endpunkt)');
        return wellKnownUrl;
      }
      diagnose.add('.well-known/caldav → HTTP $status (kein Redirect)');
    } catch (fehler) {
      diagnose.add('.well-known/caldav → $fehler');
    } finally {
      dio.close();
    }
    return null;
  }

  /// Ergänzt fehlendes Schema (https), lässt die URL sonst unangetastet.
  String _ergaenzeSchema(String eingabe) {
    if (!eingabe.startsWith('http://') && !eingabe.startsWith('https://')) {
      return 'https://$eingabe';
    }
    return eingabe;
  }

  /// Entfernt abschließende Slashes – nur für die Basis, an die
  /// Pfad-Kandidaten angehängt werden.
  String _ohneEndSlash(String url) {
    var ergebnis = url;
    while (ergebnis.endsWith('/')) {
      ergebnis = ergebnis.substring(0, ergebnis.length - 1);
    }
    return ergebnis;
  }
}
