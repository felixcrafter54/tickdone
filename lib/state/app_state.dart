import 'dart:async';

import 'package:caldav/caldav.dart';
import 'package:flutter/foundation.dart';

import '../models/aufgabe.dart';
import '../services/app_konfiguration.dart';
import '../services/caldav_service.dart';
import '../services/einstellungen_speicher.dart';
import '../services/lokaler_speicher.dart';
import '../services/sync_queue.dart';
import '../services/vtodo_patch.dart';
import '../services/zugangsspeicher.dart';

/// Sortierung der Aufgabenliste (Spec, Abschnitt 3).
enum Sortierung {
  manuell('Manuell'),
  faelligkeit('Fälligkeit'),
  wichtig('Wichtig'),
  titel('Titel'),
  erstellt('Erstellt');

  const Sortierung(this.anzeige);
  final String anzeige;

  /// Standard-Richtung je Kriterium – so, dass sie dem gewohnten Verhalten
  /// entspricht (z.B. "Erstellt" = neueste zuerst = absteigend). Wird benutzt,
  /// solange der Nutzer die Richtung nicht selbst umgeschaltet hat.
  SortRichtung get standardRichtung => switch (this) {
        Sortierung.erstellt => SortRichtung.absteigend,
        _ => SortRichtung.aufsteigend,
      };

  /// "Manuell" ist die per Drag & Drop gepflegte Reihenfolge – dort gibt es
  /// KEIN auf-/absteigend (kein Pfeil, kein Umschalten).
  bool get hatRichtung => this != Sortierung.manuell;
}

/// Richtung einer Sortierung (auf-/absteigend).
enum SortRichtung {
  aufsteigend('Aufsteigend'),
  absteigend('Absteigend');

  const SortRichtung(this.anzeige);
  final String anzeige;

  SortRichtung get umgekehrt =>
      this == SortRichtung.aufsteigend ? absteigend : aufsteigend;
}

/// Listenübergreifende Smart-Listen (wie MS To Do).
enum Smartliste {
  meinTag('Mein Tag'),
  wichtig('Wichtig'),
  geplant('Geplant');

  const Smartliste(this.anzeige);
  final String anzeige;
}

/// Zentraler App-Zustand: Verbindung und geladene Aufgabenlisten.
///
/// Bewusst einfach gehalten: EIN ChangeNotifier, den `provider` der
/// Widget-Hierarchie bereitstellt. Mehr Struktur (z.B. mehrere Notifier)
/// erst, wenn die App wirklich danach verlangt.
class AppState extends ChangeNotifier {
  final CalDavService _caldav;
  final Zugangsspeicher _speicher;
  final Einstellungenspeicher _einstellungenSpeicher;
  final LokalerSpeicher _cache;

  AppState([
    Zugangsspeicher? speicher,
    Einstellungenspeicher? einstellungen,
    LokalerSpeicher? cache,
    CalDavService? caldav,
  ])  : _speicher = speicher ?? Zugangsspeicher(),
        _einstellungenSpeicher = einstellungen ?? Einstellungenspeicher(),
        _cache = cache ?? LokalerSpeicher(),
        _caldav = caldav ?? CalDavService() {
    unawaited(_ladeEinstellungen());
    unawaited(_ladeSortierungen());
    unawaited(_ladeAppKonfiguration());
  }

  // ---- Offline: ausstehende Änderungen (Sync-Queue) ----

  /// Änderungen, die (noch) nicht zum Server geschrieben werden konnten.
  /// Wird beim Start aus dem Cache geladen und online abgearbeitet.
  SyncQueue _queue = SyncQueue();

  /// Der laufende Sync – null, wenn keiner läuft.
  Future<void>? _laufenderSync;

  /// Während eines Syncs kam eine weitere Anforderung (noch ein Durchgang).
  bool _syncErneut = false;

  /// Anzahl ausstehender Offline-Änderungen (für die Sync-Anzeige).
  int get ausstehendeAnzahl => _queue.anzahl;

  /// Ausstehende Änderungen jetzt zum Server schreiben (z.B. per Retry-Button
  /// oder wenn die Verbindung zurück ist).
  Future<void> synchronisiereJetzt() =>
      istVerbunden ? _synchronisiere() : aktualisieren();

  /// Ob eine Änderung ein Verbindungsproblem ist (dann offline vormerken)
  /// oder eine echte Server-Ablehnung (dann zusätzlich Hinweis zeigen).
  bool _istNetzwerkfehler(Object fehler) => istVerbindungsfehler(fehler);

  /// Änderung vormerken und persistieren, dann neu zeichnen (für die Anzeige).
  Future<void> _merkeVor(void Function() aenderung) async {
    aenderung();
    await _cache.speichereQueue(_queue);
    notifyListeners();
  }

  /// Ausstehende Änderungen der Reihe nach zum Server schreiben. Läuft nur
  /// einmal gleichzeitig; kommt währenddessen eine weitere Anforderung, folgt
  /// ein zusätzlicher Durchgang. Es wird NIE ein Eintrag verworfen (kein
  /// Datenverlust): bei Verbindungsproblemen wird abgebrochen (gesamter Rest
  /// bleibt für später), bei anderen Fehlern bleibt der Eintrag erhalten und
  /// die übrigen werden weiter versucht.
  Future<void> _synchronisiere() {
    if (!istVerbunden || _queue.istLeer) return Future.value();
    final laufend = _laufenderSync;
    if (laufend != null) {
      _syncErneut = true;
      return laufend;
    }
    return _laufenderSync = _syncAusfuehren();
  }

  Future<void> _syncAusfuehren() async {
    _speichernBegonnen();
    try {
      do {
        _syncErneut = false;
        await _syncDurchgang();
        // Auch nach einem Verbindungsproblem: Die neue Anforderung kann
        // gerade bedeuten, dass das Netz zurück ist.
      } while (_syncErneut);
    } finally {
      // Ohne await nach der Schleifenprüfung, damit keine Anforderung
      // dazwischen verloren geht.
      _laufenderSync = null;
      _speichernBeendet();
      // Neuer Stand (ETags, iCal) muss auch einen Neustart überleben.
      unawaited(_speichereSnapshot());
    }
  }

  /// Ein Durchgang über die Queue; bricht ab, wenn die Verbindung weg ist.
  Future<void> _syncDurchgang() async {
    for (final uid in [for (final a in _queue.ausstehend) a.uid]) {
      try {
        // In der Kette der UID: So läuft nie gleichzeitig ein direktes
        // Speichern oder Löschen derselben Aufgabe.
        await _inKette(uid, () async {
          // Erst JETZT lesen – der Eintrag kann sich beim Warten geändert
          // haben oder schon erledigt sein.
          final aenderung = _queue.eintragFuer(uid);
          if (aenderung == null) return;
          await _verarbeiteAenderung(aenderung);
          offline = false;
          await _merkeVor(() => _queue.bestaetige(aenderung));
        });
      } catch (fehler) {
        // Bei Verbindungsproblem ganz abbrechen – die Verbindung ist weg,
        // der komplette Rest wird später erneut versucht.
        if (_istNetzwerkfehler(fehler)) {
          offline = true;
          return;
        }
        // Anderer Fehler: Eintrag NICHT verwerfen (Daten bleiben erhalten),
        // Hinweis zeigen und mit den übrigen weitermachen.
        aufgabenFehler = 'Synchronisieren einer Änderung fehlgeschlagen: '
            '${_lesbareMeldung(fehler)}';
      }
    }
  }

  /// Sendet eine ausstehende Änderung. Liefert den neuen Serverstand – null
  /// beim Löschen, oder wenn die Aufgabe am Server gelöscht wurde und hier
  /// nur umsortiert war (dann bleibt sie gelöscht).
  Future<Aufgabe?> _verarbeiteAenderung(AusstehendeAenderung aenderung) async {
    final href = Uri.parse(aenderung.href);
    if (aenderung.art == AenderungsArt.loeschen) {
      await _caldav.loescheHref(href, aenderung.ifMatch);
      return null;
    }
    final felder = aenderung.felder;
    final Aufgabe gespeichert;
    try {
      gespeichert = await _caldav.schreibeRoh(
        href,
        aenderung.ical!,
        ifMatch: aenderung.ifMatch,
        ifNoneMatch: aenderung.neu,
        beiKonflikt: felder == null ? null : felderPatch(felder),
        neuAnlegen: aenderung.neu ||
            felder == null ||
            !Feld.nurReihenfolge(felder),
      );
    } on AmServerGeloescht {
      _entferneLokal(aenderung.uid);
      return null;
    }
    _ersetzeAufgabe(gespeichert);
    return gespeichert;
  }

  /// Ob eine Ressource direkt in dieser Liste liegt. Verglichen werden die
  /// dekodierten Pfade, weil Server z.B. "@" als "%40" zurückliefern.
  static bool _liegtIn(String href, Calendar liste) {
    final datei = Uri.parse(href).pathSegments;
    final ordner =
        liste.href.pathSegments.where((s) => s.isNotEmpty).toList();
    return datei.length == ordner.length + 1 &&
        listEquals(datei.sublist(0, ordner.length), ordner);
  }

  /// Legt die ausstehenden Änderungen über einen geladenen Stand (Server oder
  /// Snapshot). Ohne das zeigte die App alte Daten, und die nächste
  /// Bearbeitung würde die noch nicht gesendete Änderung überschreiben.
  List<Aufgabe> _mitAusstehenden(Calendar liste, List<Aufgabe> geladen) {
    final ergebnis = List<Aufgabe>.from(geladen);
    for (final a in _queue.ausstehend) {
      if (!_liegtIn(a.href, liste)) continue;
      if (a.art == AenderungsArt.loeschen) {
        ergebnis.removeWhere((x) => x.uid == a.uid);
        continue;
      }
      final Aufgabe? lokal;
      try {
        lokal = Aufgabe.ausICalendar(a.ical!,
            etag: a.ifMatch, href: Uri.parse(a.href));
      } catch (_) {
        continue; // Unlesbarer Eintrag: geladenen Stand zeigen.
      }
      if (lokal == null) continue;
      final index = ergebnis.indexWhere((x) => x.uid == a.uid);
      if (index >= 0) {
        ergebnis[index] = lokal;
      } else {
        ergebnis.add(lokal);
      }
    }
    return ergebnis;
  }

  // ---- Einstellungen ----

  Einstellungen einstellungen = const Einstellungen();

  Future<void> _ladeEinstellungen() async {
    try {
      einstellungen = await _einstellungenSpeicher.laden();
      notifyListeners();
    } catch (_) {
      // Kein Speicher verfügbar (z.B. Test) – bei Standardwerten bleiben.
    }
  }

  Future<void> _speichereEinstellungen(Einstellungen neu) async {
    einstellungen = neu;
    notifyListeners();
    await _einstellungenSpeicher.speichern(neu);
  }

  Future<void> setzeTheme(ThemeWahl theme) =>
      _speichereEinstellungen(einstellungen.copyWith(theme: theme));

  Future<void> setzeNeueAufgabeOben(bool oben) =>
      _speichereEinstellungen(einstellungen.copyWith(neueAufgabeOben: oben));

  Future<void> setzeWichtigeOben(bool oben) {
    final neu = _speichereEinstellungen(
        einstellungen.copyWith(wichtigeOben: oben));
    notifyListeners(); // Sortierung neu anwenden
    return neu;
  }

  Future<void> setzeLoeschenBestaetigen(bool an) => _speichereEinstellungen(
      einstellungen.copyWith(loeschenBestaetigen: an));

  bool laedt = false;
  String? fehlermeldung;
  List<Calendar> aufgabenlisten = [];

  bool get istVerbunden => _caldav.istVerbunden;
  String? get verbundeneUrl => _caldav.verbundeneUrl;

  /// Im Web: der echte CalDAV-Host (aus der Deploy-ENV `CALDAV_HOST`, geliefert
  /// als `/app-config.json`) für die „Verbunden mit …"-Anzeige. Auf nativen
  /// Plattformen `null` (dort kennt die App den Server ohnehin).
  String? caldavAnzeigeHost;

  Future<void> _ladeAppKonfiguration() async {
    final host = await AppKonfiguration.ladeCaldavHost();
    if (host != null) {
      caldavAnzeigeHost = host;
      notifyListeners();
    }
  }

  /// Gespeicherte Zugangsdaten (für das Vorbefüllen des Login-Formulars,
  /// falls die automatische Anmeldung scheitert).
  Zugang? gespeicherterZugang;

  /// Aktuelle Ansicht auffrischen (Aktualisieren-Knopf, Pull-to-Refresh, Netz
  /// wieder da). Startete die App offline, gibt es noch keine Verbindung –
  /// dann wird die Anmeldung nachgeholt.
  Future<void> aktualisieren() async {
    if (istVerbunden) return aufgabenNeuLaden();
    // Vor dem Laden von Cache und Queue nichts tun: Der Startbildschirm
    // meldet danach selbst an.
    if (_cacheGeladen) await automatischAnmelden();
  }

  /// Die laufende automatische Anmeldung – null, wenn keine läuft.
  Future<bool>? _laufendeAnmeldung;

  /// Während der Anmeldung kam eine weitere Anforderung (z.B. Netz wieder da).
  bool _anmeldungErneut = false;

  /// Zählt Abmeldungen. Eine noch laufende Anmeldung merkt daran, dass sie
  /// überholt ist, und stellt das Konto nicht wieder her.
  int _sitzung = 0;

  /// Mit gespeicherten Zugangsdaten anmelden – beim Start und immer, wenn
  /// ohne Verbindung aktualisiert wird. Läuft nur einmal gleichzeitig.
  /// Nutzt die zuletzt funktionierende URL (spart die Discovery-Kette).
  /// Gibt true zurück, wenn die automatische Anmeldung geklappt hat.
  Future<bool> automatischAnmelden() {
    final laufend = _laufendeAnmeldung;
    if (laufend != null) {
      _anmeldungErneut = true;
      return laufend;
    }
    return _laufendeAnmeldung = _automatischAnmelden();
  }

  Future<bool> _automatischAnmelden() async {
    try {
      bool erfolg;
      do {
        _anmeldungErneut = false;
        erfolg = await _anmeldeversuch();
        // Kam das Netz erst während des Versuchs zurück: gleich noch einmal.
      } while (!erfolg && offline && _anmeldungErneut);
      return erfolg;
    } finally {
      _laufendeAnmeldung = null;
    }
  }

  Future<bool> _anmeldeversuch() async {
    final sitzung = _sitzung;
    final Zugang? zugang;
    try {
      zugang = await _speicher.laden();
    } catch (_) {
      return false; // Kein sicherer Speicher verfügbar.
    }
    if (sitzung != _sitzung) return false;
    gespeicherterZugang = zugang;
    if (zugang == null) return false;
    aufgabenLaden = true; // Fortschritt in der Aufgabenansicht zeigen
    try {
      return await anmelden(
        serverUrl: zugang.aufloesung ?? zugang.server,
        benutzer: zugang.benutzer,
        passwort: zugang.passwort,
        // Beim Auto-Login den ursprünglich eingegebenen Server als Anzeige
        // behalten (nicht die aufgelöste URL).
        anzeigeServer: zugang.server,
        imHintergrund: true,
      );
    } finally {
      aufgabenLaden = false;
      notifyListeners();
    }
  }

  /// Anmelden und direkt die Aufgabenlisten laden.
  /// Gibt true zurück, wenn beides geklappt hat. Bei Erfolg werden die
  /// Zugangsdaten sicher gespeichert. Eine bereits offene Ansicht (aus dem
  /// Cache) bleibt offen.
  ///
  /// [imHintergrund]: Ein Verbindungsproblem ist dann kein Fehler, sondern
  /// wird nur als "Offline" angezeigt.
  Future<bool> anmelden({
    required String serverUrl,
    required String benutzer,
    required String passwort,
    String? anzeigeServer,
    bool imHintergrund = false,
  }) async {
    final sitzung = _sitzung;
    laedt = true;
    fehlermeldung = null;
    notifyListeners();
    try {
      await _caldav.verbinden(
        serverUrl: serverUrl,
        benutzer: benutzer,
        passwort: passwort,
      );
      final listen = await _caldav.ladeAufgabenlisten();
      if (sitzung != _sitzung) return false;
      aufgabenlisten = listen;
      offline = false;
      // Zugangsdaten + funktionierende URL sicher speichern.
      await _speicher.speichern(
        server: anzeigeServer ?? serverUrl,
        benutzer: benutzer,
        passwort: passwort,
        aufloesung: _caldav.verbundeneUrl,
      );
      if (sitzung != _sitzung) {
        // Abgemeldet, während gespeichert wurde: nichts zurücklassen.
        await _speicher.loeschen();
        return false;
      }
      final offene = listeMitUid(aktiveListe?.uid);
      if (aktiveSmartliste != null) {
        await aufgabenNeuLaden();
      } else if (offene != null) {
        aktiveListe = offene;
        await aufgabenNeuLaden();
      } else if (aufgabenlisten.isNotEmpty) {
        // Standardliste direkt öffnen, Detailbereich bleibt zu.
        await oeffneListe(aufgabenlisten.first);
      }
      // Offene-Zähler für die Sidebar im Hintergrund nachladen.
      unawaited(aktualisiereOffeneAnzahlen());
      return true;
    } catch (fehler) {
      if (sitzung != _sitzung) return false;
      if (imHintergrund && _istNetzwerkfehler(fehler)) {
        offline = true;
      } else {
        fehlermeldung = _lesbareMeldung(fehler);
        // Im Hintergrund ist die Aufgabenansicht offen, nicht der Login.
        if (imHintergrund) aufgabenFehler = fehlermeldung;
      }
      return false;
    } finally {
      laedt = false;
      notifyListeners();
    }
  }

  /// Listen neu vom Server holen (z.B. per Pull-to-Refresh).
  Future<void> listenNeuLaden() async {
    if (!istVerbunden) return;
    laedt = true;
    fehlermeldung = null;
    notifyListeners();
    try {
      aufgabenlisten = await _caldav.ladeAufgabenlisten();
      unawaited(aktualisiereOffeneAnzahlen());
    } catch (fehler) {
      if (_istNetzwerkfehler(fehler)) {
        offline = true; // Gespeicherte Listen bleiben stehen.
      } else {
        fehlermeldung = _lesbareMeldung(fehler);
      }
    } finally {
      laedt = false;
      notifyListeners();
    }
  }

  // ---- Offene-Aufgaben-Zähler je Liste + Cache für Smart-Listen ----

  /// Gecachte Anzahl offener Wurzel-Aufgaben je Listen-UID (für andere als
  /// die aktive Liste). Die aktive Liste wird live aus [aufgaben] gezählt.
  final Map<String, int> _offeneAnzahl = {};

  /// Zuletzt geladene Aufgaben je Liste (für die listenübergreifenden
  /// Smart-Listen). Wird bei aktualisiereOffeneAnzahlen befüllt.
  final Map<String, List<Aufgabe>> _cacheProListe = {};

  List<Aufgabe> get _alleAufgaben =>
      [for (final liste in _cacheProListe.values) ...liste];

  /// Herkunftsliste einer Aufgabe (per UID) – für die Smart-Listen, wo
  /// Aufgaben aus verschiedenen Listen gemischt sind. null, wenn nicht
  /// zuzuordnen (z.B. noch nicht im Cache).
  Calendar? listeVonAufgabe(String uid) {
    for (final eintrag in _cacheProListe.entries) {
      if (eintrag.value.any((a) => a.uid == uid)) {
        return listeMitUid(eintrag.key);
      }
    }
    return null;
  }

  /// Anzahl offener (nicht erledigter) Wurzel-Aufgaben einer Liste –
  /// null, solange noch nicht ermittelt.
  int? offeneAnzahl(String listenUid) {
    if (listenUid == aktiveListe?.uid) {
      return aufgaben.where((a) => !a.istSchritt && !a.erledigt).length;
    }
    return _offeneAnzahl[listenUid];
  }

  bool _passtZuSmart(Aufgabe a, Smartliste s) => switch (s) {
        // "Mein Tag": manuell markierte UND alles, was HEUTE fällig ist.
        Smartliste.meinTag => a.meinTag || _heuteFaellig(a),
        Smartliste.wichtig => a.wichtig,
        Smartliste.geplant => a.faellig != null,
      };

  /// Ob die Aufgabe am heutigen Tag fällig ist (tagesgenau, lokale Zeit).
  bool _heuteFaellig(Aufgabe a) {
    final f = a.faellig?.toLocal();
    if (f == null) return false;
    final heute = DateTime.now();
    return f.year == heute.year && f.month == heute.month && f.day == heute.day;
  }

  /// Anzahl offener Aufgaben in einer Smart-Liste (listenübergreifend).
  int smartAnzahl(Smartliste s) => _alleAufgaben
      .where((a) => !a.istSchritt && !a.erledigt && _passtZuSmart(a, s))
      .length;

  /// Lädt für alle Listen die Aufgaben, füllt den Cache und zählt die
  /// offenen Wurzel-Aufgaben. Läuft parallel; ist eine Smart-Liste offen,
  /// wird deren Anzeige danach neu aufgebaut.
  Future<void> aktualisiereOffeneAnzahlen() async {
    if (!istVerbunden) return;
    final listen = List<Calendar>.from(aufgabenlisten);
    var erreicht = false;
    var netzFehlt = false;
    await Future.wait(listen.map((liste) async {
      try {
        final aufg =
            _mitAusstehenden(liste, await _caldav.ladeAufgaben(liste));
        _cacheProListe[liste.uid] = aufg;
        _offeneAnzahl[liste.uid] =
            aufg.where((a) => !a.istSchritt && !a.erledigt).length;
        erreicht = true;
      } catch (fehler) {
        // Zähler dieser Liste bleibt einfach unbekannt.
        if (_istNetzwerkfehler(fehler)) netzFehlt = true;
      }
    }));
    if (erreicht) {
      offline = false;
    } else if (netzFehlt) {
      offline = true;
    }
    if (aktiveSmartliste != null) {
      aufgaben = List<Aufgabe>.from(_alleAufgaben);
    }
    notifyListeners();
    // Frischen Gesamtstand für den Sofortstart beim nächsten Mal sichern.
    unawaited(_speichereSnapshot());
  }

  bool _cacheGeladen = false;

  /// Zuletzt gespeicherten Cache laden und SOFORT anzeigen – noch vor der
  /// Server-Verbindung. Öffnet die erste Liste, damit direkt Aufgaben
  /// erscheinen. Ohne Cache (oder wenn schon Serverdaten da sind) passiert
  /// nichts.
  Future<void> ladeCache() async {
    // Ausstehende Offline-Änderungen wiederherstellen (auch ohne Cache).
    _queue = await _cache.ladeQueue();
    _cacheGeladen = true;
    if (aufgabenlisten.isNotEmpty) return;
    final schnappschuss = await _cache.laden();
    if (schnappschuss == null || schnappschuss.listen.isEmpty) return;
    if (aufgabenlisten.isNotEmpty) return; // in der Zwischenzeit verbunden
    aufgabenlisten = schnappschuss.listen;
    _cacheProListe
      ..clear()
      ..addAll(schnappschuss.aufgabenProListe);
    // Offline-Änderungen stecken nur in der Queue – wieder darüberlegen.
    for (final liste in aufgabenlisten) {
      final bisher = _cacheProListe[liste.uid];
      final stand = _mitAusstehenden(liste, bisher ?? const []);
      if (bisher != null || stand.isNotEmpty) _cacheProListe[liste.uid] = stand;
    }
    for (final eintrag in _cacheProListe.entries) {
      _offeneAnzahl[eintrag.key] =
          eintrag.value.where((a) => !a.istSchritt && !a.erledigt).length;
    }
    // Erste Liste öffnen, damit sofort etwas zu sehen ist.
    final erste = aufgabenlisten.first;
    aktiveListe = erste;
    _ladeAnsichtSortierung();
    aufgaben = List<Aufgabe>.from(_cacheProListe[erste.uid] ?? const []);
    notifyListeners();
  }

  /// Aktuellen Gesamtstand (Listen + Aufgaben je Liste) lokal sichern.
  /// Läuft bereits ein Sichern, wird danach EINMAL der neueste Stand
  /// geschrieben (statt z.B. beim Umsortieren einmal je Aufgabe).
  Future<void> _speichereSnapshot() async {
    _snapshotOffen = true;
    if (_snapshotLaeuft) return;
    _snapshotLaeuft = true;
    try {
      while (_snapshotOffen) {
        _snapshotOffen = false;
        if (aufgabenlisten.isEmpty) continue; // nichts geladen/abgemeldet
        await _cache.speichern(Schnappschuss(
          listen: List<Calendar>.from(aufgabenlisten),
          aufgabenProListe: {
            for (final eintrag in _cacheProListe.entries)
              eintrag.key: List<Aufgabe>.from(eintrag.value),
          },
        ));
      }
    } finally {
      _snapshotLaeuft = false;
    }
  }

  bool _snapshotLaeuft = false;
  bool _snapshotOffen = false;

  /// Gibt es gespeicherte Zugangsdaten? Für die Start-Navigation: liegt ein
  /// Konto vor, zeigen wir direkt den Hauptscreen (mit Cache) und melden uns
  /// im Hintergrund an – so ist die App auch offline nutzbar (lesend).
  Future<bool> hatGespeichertesKonto() async {
    gespeicherterZugang ??= await _speicher.laden();
    return gespeicherterZugang != null;
  }

  /// Neue Aufgabenliste anlegen und die Übersicht aktualisieren.
  Future<bool> erstelleListe(String name) async {
    final bereinigt = name.trim();
    if (bereinigt.isEmpty || !istVerbunden) return false;
    try {
      await _caldav.erstelleListe(bereinigt);
      await listenNeuLaden();
      return true;
    } catch (fehler) {
      fehlermeldung = 'Liste anlegen fehlgeschlagen: ${_lesbareMeldung(fehler)}';
      notifyListeners();
      return false;
    }
  }

  /// Liste samt Inhalt löschen.
  Future<bool> loescheListe(Calendar liste) async {
    try {
      await _caldav.loescheListe(liste);
      // Ausstehende Änderungen dieser Liste haben kein Ziel mehr.
      await _merkeVor(() => _queue.entferneWo((a) => _liegtIn(a.href, liste)));
      if (aktiveListe?.uid == liste.uid) {
        aktiveListe = null;
        aufgaben = [];
      }
      await listenNeuLaden();
      return true;
    } catch (fehler) {
      fehlermeldung = 'Liste löschen fehlgeschlagen: ${_lesbareMeldung(fehler)}';
      notifyListeners();
      return false;
    }
  }

  /// Liste umbenennen.
  Future<bool> benenneListeUm(Calendar liste, String neuerName) async {
    final bereinigt = neuerName.trim();
    if (bereinigt.isEmpty || bereinigt == liste.displayName) return false;
    try {
      await _caldav.benenneListeUm(liste, bereinigt);
      await listenNeuLaden();
      return true;
    } catch (fehler) {
      fehlermeldung =
          'Umbenennen fehlgeschlagen: ${_lesbareMeldung(fehler)}';
      notifyListeners();
      return false;
    }
  }

  /// Liste duplizieren (mit allen Aufgaben).
  Future<bool> dupliziereListe(Calendar liste, String neuerName) async {
    final bereinigt = neuerName.trim();
    if (bereinigt.isEmpty) return false;
    laedt = true;
    notifyListeners();
    try {
      await _caldav.dupliziereListe(liste, bereinigt);
      await listenNeuLaden();
      unawaited(aktualisiereOffeneAnzahlen());
      return true;
    } catch (fehler) {
      fehlermeldung =
          'Duplizieren fehlgeschlagen: ${_lesbareMeldung(fehler)}';
      return false;
    } finally {
      laedt = false;
      notifyListeners();
    }
  }

  // ---- Aufgaben der geöffneten Liste / Smart-Liste ----

  Calendar? aktiveListe;

  /// Ist eine Smart-Liste offen, ist [aktiveListe] null und [aufgaben]
  /// enthält die Aufgaben ALLER Listen (gefiltert wird in wurzelAufgaben).
  Smartliste? aktiveSmartliste;

  List<Aufgabe> aufgaben = [];
  bool aufgabenLaden = false;
  String? aufgabenFehler;

  /// true, wenn das letzte Laden an einem Verbindungsproblem scheiterte –
  /// dann wird der gecachte Stand gezeigt und dezent "Offline" angezeigt
  /// (statt einer roten Roh-Fehlermeldung).
  bool offline = false;

  /// Titel der aktuellen Ansicht (Liste oder Smart-Liste).
  String get ansichtTitel =>
      aktiveSmartliste?.anzeige ?? aktiveListe?.displayName ?? 'Aufgaben';

  /// Ob gerade überhaupt eine Ansicht (Liste oder Smart-Liste) offen ist.
  bool get hatAnsicht => aktiveListe != null || aktiveSmartliste != null;

  /// Smart-Liste öffnen (listenübergreifend). Zeigt sofort den Cache und
  /// frischt im Hintergrund auf.
  void oeffneSmartliste(Smartliste s) {
    aktiveSmartliste = s;
    aktiveListe = null;
    aktiveAufgabeUid = null;
    aufgabenFehler = null;
    _ladeAnsichtSortierung();
    aufgaben = List<Aufgabe>.from(_alleAufgaben);
    notifyListeners();
    unawaited(aktualisiereOffeneAnzahlen());
  }

  /// Im Drei-Spalten-Layout (Desktop/Tablet): die gerade im Detailbereich
  /// gezeigte Aufgabe. Auf dem Handy ungenutzt (dort Push-Navigation).
  String? aktiveAufgabeUid;

  /// Aufgabe, über der der Mauszeiger schwebt (Desktop). Tastenkürzel
  /// wirken darauf. Bewusst OHNE notifyListeners – reine Ziel-Info,
  /// die kein Neuzeichnen braucht.
  String? hoverAufgabeUid;

  void setzeHover(String? uid) => hoverAufgabeUid = uid;

  /// Liste, über der der Mauszeiger schwebt (Sidebar). Für die
  /// Listen-Tastenkürzel (F2 umbenennen, Entf löschen). Ohne notify.
  String? hoverListeUid;

  void setzeListenHover(String? uid) => hoverListeUid = uid;

  /// Liste per UID – null, wenn nicht (mehr) vorhanden.
  Calendar? listeMitUid(String? uid) {
    if (uid == null) return null;
    for (final l in aufgabenlisten) {
      if (l.uid == uid) return l;
    }
    return null;
  }

  /// Aufgabe für den Detailbereich wählen (null schließt ihn).
  void waehleAufgabe(String? uid) {
    if (aktiveAufgabeUid == uid) return;
    aktiveAufgabeUid = uid;
    notifyListeners();
  }

  /// Sortierung der aktuell geöffneten Ansicht. Wird beim Öffnen einer Liste/
  /// Smart-Liste aus [_sortProAnsicht] geladen und bei Änderung dort gemerkt.
  Sortierung sortierung = Sortierung.manuell;

  /// Vom Nutzer gewählte Richtung. `null` = die Standard-Richtung der aktuellen
  /// Sortierung ([Sortierung.standardRichtung]).
  SortRichtung? richtung;

  /// Effektive Richtung (Nutzerwahl oder Standard der Sortierung).
  SortRichtung get aktiveRichtung => richtung ?? sortierung.standardRichtung;

  /// Gespeicherte Sortierung je Ansicht (Schlüssel siehe [_ansichtSchluessel]);
  /// Wert = `"<sortierung>,<richtung>"`. Wird beim Start geladen.
  final Map<String, String> _sortProAnsicht = {};

  /// Schlüssel der aktuellen Ansicht für die Sortier-Persistenz. "Geplant" hat
  /// eine feste Sortierung und wird daher NICHT gemerkt (null).
  String? get _ansichtSchluessel {
    if (aktiveSmartliste == Smartliste.geplant) return null;
    if (aktiveSmartliste != null) return 'smart:${aktiveSmartliste!.name}';
    if (aktiveListe != null) return 'liste:${aktiveListe!.uid}';
    return null;
  }

  /// Gespeicherte Sortierungen beim Start laden und auf die aktuelle Ansicht
  /// anwenden (fällt bei fehlendem/ungültigem Speicher auf Standard zurück).
  Future<void> _ladeSortierungen() async {
    try {
      final gespeichert = await _cache.ladeSortierungen();
      _sortProAnsicht
        ..clear()
        ..addAll(gespeichert);
      _ladeAnsichtSortierung();
      notifyListeners();
    } catch (_) {
      // Kein Speicher (z.B. Test) – bei Standard bleiben.
    }
  }

  /// Sortierung/Richtung der aktuellen Ansicht aus [_sortProAnsicht] setzen
  /// (oder Standard, wenn nichts gemerkt ist).
  void _ladeAnsichtSortierung() {
    final schluessel = _ansichtSchluessel;
    final wert = schluessel == null ? null : _sortProAnsicht[schluessel];
    if (wert == null) {
      sortierung = Sortierung.manuell;
      richtung = null;
      return;
    }
    final teile = wert.split(',');
    sortierung = Sortierung.values
            .where((s) => s.name == teile.first)
            .firstOrNull ??
        Sortierung.manuell;
    richtung = teile.length > 1
        ? SortRichtung.values.where((r) => r.name == teile[1]).firstOrNull
        : null;
  }

  /// Sortierung wählen: dieselbe Sortierung erneut kippt die Richtung, eine
  /// andere Sortierung startet mit ihrer Standard-Richtung. Wird pro Ansicht
  /// gemerkt und persistiert.
  void waehleSortierung(Sortierung wert) {
    if (wert == sortierung) {
      // "Manuell" hat keine Richtung – erneutes Wählen tut nichts.
      if (!wert.hatRichtung) return;
      richtung = aktiveRichtung.umgekehrt;
    } else {
      sortierung = wert;
      richtung = null;
    }
    _merkeAnsichtSortierung();
    notifyListeners();
  }

  void _merkeAnsichtSortierung() {
    final schluessel = _ansichtSchluessel;
    if (schluessel == null) return;
    _sortProAnsicht[schluessel] = '${sortierung.name},${aktiveRichtung.name}';
    unawaited(_cache.speichereSortierungen(_sortProAnsicht));
  }

  /// Nur die Wurzel-Aufgaben, gefiltert und sortiert – Schritte (Subtasks)
  /// erscheinen erst in der Detailansicht (Spec, Abschnitt 3).
  List<Aufgabe> get wurzelAufgaben {
    final smart = aktiveSmartliste;
    final gefiltert = aufgaben.where((a) {
      if (a.istSchritt) return false;
      // In einer Smart-Liste nur passende Aufgaben (listenübergreifend).
      if (smart != null && !_passtZuSmart(a, smart)) return false;
      return true;
    }).toList();
    // "Geplant" hat eine FESTE Sortierung: die überfälligsten zuerst (nach
    // Fälligkeit aufsteigend). Die gewählte Sortierung wird hier bewusst NICHT
    // übernommen.
    if (smart == Smartliste.geplant) {
      gefiltert
          .sort(_vergleicher(Sortierung.faelligkeit, SortRichtung.aufsteigend));
      return gefiltert;
    }
    // "Manuell" ignoriert die Richtung (immer nach sortOrder aufsteigend).
    final effektiveRichtung =
        sortierung.hatRichtung ? aktiveRichtung : SortRichtung.aufsteigend;
    final vergleicher = _vergleicher(sortierung, effektiveRichtung);
    if (einstellungen.wichtigeOben) {
      // Wichtige Aufgaben immer zuerst, dann die gewählte Sortierung.
      gefiltert.sort((a, b) {
        if (a.wichtig != b.wichtig) return a.wichtig ? -1 : 1;
        return vergleicher(a, b);
      });
    } else {
      gefiltert.sort(vergleicher);
    }
    return gefiltert;
  }

  /// Vergleicher je Sortierung UND Richtung. Der Basisvergleich ist immer
  /// aufsteigend definiert; bei [SortRichtung.absteigend] wird er umgekehrt.
  /// Fehlende Werte bleiben unabhängig von der Richtung immer am Ende.
  static int Function(Aufgabe, Aufgabe) _vergleicher(
      Sortierung sortierung, SortRichtung richtung) {
    final faktor = richtung == SortRichtung.aufsteigend ? 1 : -1;

    int fehlendeAnsEnde<T>(T? a, T? b, int Function(T, T) vergleich) {
      if (a == null && b == null) return 0;
      if (a == null) return 1; // fehlend immer ans Ende, egal welche Richtung
      if (b == null) return -1;
      return faktor * vergleich(a, b);
    }

    return switch (sortierung) {
      Sortierung.manuell => (a, b) =>
          fehlendeAnsEnde(a.sortOrder, b.sortOrder, (x, y) => x.compareTo(y)),
      Sortierung.faelligkeit => (a, b) =>
          fehlendeAnsEnde(a.faellig, b.faellig, (x, y) => x.compareTo(y)),
      // Aufsteigend = wichtige (Stern) zuerst.
      Sortierung.wichtig => (a, b) {
        if (a.wichtig == b.wichtig) return 0;
        return faktor * (a.wichtig ? -1 : 1);
      },
      Sortierung.titel => (a, b) =>
          faktor * a.titel.toLowerCase().compareTo(b.titel.toLowerCase()),
      // Aufsteigend = älteste zuerst (Standard-Richtung ist absteigend =
      // neueste zuerst, wie bisher).
      Sortierung.erstellt => (a, b) =>
          fehlendeAnsEnde(a.erstellt, b.erstellt, (x, y) => x.compareTo(y)),
    };
  }

  /// Aufgabe per UID – null, wenn sie (nach einem Neuladen) nicht mehr da ist.
  Aufgabe? aufgabeMitUid(String uid) =>
      aufgaben.where((a) => a.uid == uid).firstOrNull;

  /// Die Schritte einer Aufgabe, manuell sortiert (X-APPLE-SORT-ORDER,
  /// ohne Wert ans Ende).
  List<Aufgabe> schritteVon(String parentUid) {
    final schritte = aufgaben.where((a) => a.parentUid == parentUid).toList()
      ..sort(_schrittVergleich);
    return schritte;
  }

  /// Stabile Schritt-Reihenfolge: primär X-APPLE-SORT-ORDER (ohne Wert ans
  /// Ende), sekundär der Erstell-Zeitstempel. Da CREATED sich nie ändert,
  /// bleibt die Reihenfolge auch nach einem Neuladen erhalten (sonst käme
  /// die undeterministische Server-Reihenfolge durch).
  static int _schrittVergleich(Aufgabe a, Aufgabe b) {
    const ohneWert = 1 << 30;
    final sa = a.sortOrder ?? ohneWert;
    final sb = b.sortOrder ?? ohneWert;
    if (sa != sb) return sa.compareTo(sb);
    final ea = a.erstellt ?? DateTime.fromMillisecondsSinceEpoch(0);
    final eb = b.erstellt ?? DateTime.fromMillisecondsSinceEpoch(0);
    return ea.compareTo(eb);
  }

  /// Fortschritt "x von y" – null, wenn die Aufgabe keine Schritte hat.
  ({int erledigt, int gesamt})? fortschrittVon(String uid) {
    final schritte = aufgaben.where((a) => a.parentUid == uid);
    if (schritte.isEmpty) return null;
    return (
      erledigt: schritte.where((s) => s.erledigt).length,
      gesamt: schritte.length,
    );
  }

  /// Liste öffnen und ihre Aufgaben laden.
  Future<void> oeffneListe(Calendar liste) async {
    aktiveListe = liste;
    aktiveSmartliste = null;
    aufgabenFehler = null;
    _ladeAnsichtSortierung();
    // Beim Listenwechsel keine alte Detail-Auswahl behalten.
    aktiveAufgabeUid = null;
    // SOFORT den gecachten Stand zeigen und die UI benachrichtigen – so ist
    // der Listenwechsel offline-fest und blockiert NICHT auf Sync/Server.
    aufgaben = List<Aufgabe>.from(_cacheProListe[liste.uid] ?? const []);
    notifyListeners();
    await aufgabenNeuLaden();
  }

  /// Aufgaben der aktuellen Ansicht (neu) vom Server holen. Bei Netzwerk-
  /// problemen bleibt der gecachte Stand stehen (kein Datenverlust, keine rote
  /// Fehlermeldung – nur die dezente Offline-Anzeige).
  Future<void> aufgabenNeuLaden() async {
    if (!istVerbunden) return;
    // Offline-Rückstand hochschreiben (No-Op, wenn die Queue leer ist), damit
    // der frische Serverstand die eigenen Änderungen bereits enthält.
    await _synchronisiere();
    // Smart-Liste: alle Listen frisch laden und Anzeige neu aufbauen.
    if (aktiveSmartliste != null) {
      aufgabenLaden = true;
      notifyListeners();
      await aktualisiereOffeneAnzahlen();
      aufgabenLaden = false;
      notifyListeners();
      return;
    }
    final liste = aktiveListe;
    if (liste == null) return;
    aufgabenLaden = true;
    notifyListeners();
    try {
      final geladen =
          _mitAusstehenden(liste, await _caldav.ladeAufgaben(liste));
      _cacheProListe[liste.uid] = geladen;
      // Nur übernehmen, wenn diese Liste noch offen ist (Race bei schnellem
      // Listenwechsel – sonst überschreibt ein später Load die falsche Liste).
      if (aktiveListe?.uid == liste.uid) aufgaben = geladen;
      offline = false;
      aufgabenFehler = null;
      unawaited(_speichereSnapshot());
    } catch (fehler) {
      if (_istNetzwerkfehler(fehler)) {
        // Offline: gecachten Stand behalten, KEINE rote Meldung.
        offline = true;
      } else {
        aufgabenFehler = _lesbareMeldung(fehler);
      }
    } finally {
      aufgabenLaden = false;
      notifyListeners();
    }
  }

  // ---- Ändern, Abhaken, Erstellen (Spec Schritt 6) ----

  /// Pro UID läuft immer nur EIN Speichern gleichzeitig; weitere
  /// Änderungen werden hinten angehängt (Spec, Abschnitt 2).
  final Map<String, Future<void>> _speicherKette = {};

  /// Anzahl laufender Hintergrund-Speicherungen – für die Sync-Anzeige oben.
  int _laufendeSpeicher = 0;
  bool get speichertGerade => _laufendeSpeicher > 0;

  void _speichernBegonnen() {
    _laufendeSpeicher++;
    notifyListeners();
  }

  void _speichernBeendet() {
    if (_laufendeSpeicher > 0) _laufendeSpeicher--;
    notifyListeners();
  }

  /// Abhaken bzw. wieder öffnen – optimistisch.
  Future<void> setzeErledigt(String uid, bool erledigt) =>
      _aendereUndSpeichere(
        uid,
        lokal: (a) =>
            a.kopieMit(erledigt: erledigt, prozent: erledigt ? 100 : 0),
        felder: Feld.erledigt(erledigt),
      );

  /// Titel ändern (Auto-Save beim Verlassen des Feldes).
  Future<void> setzeTitel(String uid, String titel) {
    final bereinigt = titel.trim();
    if (bereinigt.isEmpty || aufgabeMitUid(uid)?.titel == bereinigt) {
      return Future.value();
    }
    return _aendereUndSpeichere(
      uid,
      lokal: (a) => a.kopieMit(titel: bereinigt),
      felder: Feld.titel(bereinigt),
    );
  }

  /// Notiz ändern (Auto-Save beim Verlassen des Feldes, Spec Abschnitt 3).
  /// [basis]: Text, der beim Beginn der Bearbeitung im Feld stand. Hat der
  /// Sync die Notiz seither geändert, bleiben beide Fassungen erhalten.
  Future<void> setzeNotiz(String uid, String notiz, {String? basis}) {
    final aktuell = aufgabeMitUid(uid)?.notiz ?? '';
    final neu = basis == null
        ? notiz
        : fuehreNotizenZusammen(basis: basis, eigene: notiz, fremde: aktuell);
    if (neu == aktuell) return Future.value();
    return _aendereUndSpeichere(
      uid,
      lokal: (a) => a.kopieMit(notiz: neu),
      felder: Feld.notiz(neu, basis: aktuell),
    );
  }

  /// Fälligkeit setzen oder entfernen (sofort speichern).
  Future<void> setzeFaellig(String uid, DateTime? datum) =>
      _aendereUndSpeichere(
        uid,
        lokal: (a) => datum == null
            ? a.kopieMit(faelligEntfernen: true)
            : a.kopieMit(faellig: datum),
        felder: Feld.faellig(datum),
      );

  /// Aufgabe per Drag & Drop umsortieren (nur in Sortierung "Manuell").
  /// [neuIndex] ist bereits um das entfernte Element angepasst
  /// (ReorderableListView.onReorderItem). Vergibt neue
  /// X-APPLE-SORT-ORDER-Werte im Abstand 1024 und speichert nur die
  /// geänderten – optimistisch, ohne Neuladen.
  /// [altIndex]/[neuIndex] beziehen sich auf die Liste der OFFENEN Wurzel-
  /// Aufgaben (erledigte liegen in ihrer eigenen, nicht sortierbaren Sektion).
  Future<void> ordneAufgabenNeu(int altIndex, int neuIndex) => _ordneNeu(
        wurzelAufgaben.where((a) => !a.erledigt).toList(),
        altIndex,
        neuIndex,
      );

  /// Schritte einer Aufgabe per Drag & Drop umsortieren.
  Future<void> ordneSchritteNeu(
          String parentUid, int altIndex, int neuIndex) =>
      _ordneNeu(schritteVon(parentUid), altIndex, neuIndex);

  Future<void> _ordneNeu(
      List<Aufgabe> liste, int altIndex, int neuIndex) async {
    if (altIndex < 0 || altIndex >= liste.length) return;
    final ziel = neuIndex.clamp(0, liste.length - 1);
    if (ziel == altIndex) return;
    final bewegt = liste.removeAt(altIndex);
    liste.insert(ziel, bewegt);
    // Erst ALLE neuen Reihenfolge-Werte lokal setzen und nur EINMAL neu
    // zeichnen: So steht die Liste sofort komplett in der neuen Reihenfolge,
    // statt dass die Karten sichtbar nacheinander an ihren Platz springen.
    final zuSpeichern = <String, int>{};
    for (var i = 0; i < liste.length; i++) {
      final wert = (i + 1) * 1024;
      if (liste[i].sortOrder != wert) {
        _ersetzeAufgabe(liste[i].kopieMit(sortOrder: wert));
        zuSpeichern[liste[i].uid] = wert;
      }
    }
    if (zuSpeichern.isEmpty) return;
    notifyListeners();
    // Danach im Hintergrund speichern (parallel je UID, keine sichtbaren
    // Einzelschritte mehr).
    await Future.wait([
      for (final eintrag in zuSpeichern.entries)
        _speichereNur(eintrag.key, Feld.sortierung(eintrag.value)),
    ]);
  }

  /// "Wichtig" (Stern) setzen/entfernen – gespeichert als PRIORITY 1.
  Future<void> setzeWichtig(String uid, bool wichtig) =>
      _aendereUndSpeichere(
        uid,
        lokal: (a) => a.kopieMit(
          prioritaet: wichtig ? 1 : 0,
          favorit: wichtig ? null : false,
        ),
        felder: Feld.wichtig(wichtig),
      );

  /// "Mein Tag" setzen/entfernen (sofort speichern).
  /// Der Marker trägt das heutige Datum und verfällt über Nacht.
  Future<void> setzeMeinTag(String uid, bool meinTag) =>
      _aendereUndSpeichere(
        uid,
        lokal: (a) => a.kopieMit(meinTag: meinTag),
        felder: Feld.meinTag(meinTag),
      );

  /// Neue Aufgabe (oder mit [parentUid] einen Schritt) anlegen.
  /// Nur hier wird die Liste neu geladen (Spec, Abschnitt 3).
  /// Neue Aufgabe/Schritt OPTIMISTISCH anlegen: sofort unten anhängen und
  /// anzeigen, im Hintergrund speichern (kein Neuladen, kein Warten – so
  /// bleibt der Fokus im Eingabefeld für schnelle Mehrfacheingabe).
  Future<bool> erstelleAufgabe(String titel, {String? parentUid}) async {
    final liste = aktiveListe;
    final bereinigt = titel.trim();
    if (liste == null || bereinigt.isEmpty) return false;

    final uid = neueUid();
    // Neue Hauptaufgaben nach ganz oben (kleinste Sortierung); Schritte
    // ohne Sortierung, damit sie unten angehängt werden.
    final int? sortOrder = parentUid == null
        ? (einstellungen.neueAufgabeOben
            ? _naechsterSortWertOben()
            : _naechsterSortWertUnten())
        : null;
    final ical = neuesVTodoIcal(
      uid: uid,
      titel: bereinigt,
      parentUid: parentUid,
      sortOrder: sortOrder,
    );
    final href = liste.href.resolve('$uid.ics');
    final lokal = Aufgabe.ausICalendar(ical, href: href);
    if (lokal == null) return false;

    _fuegeHinzu(liste, lokal);
    _speichernBegonnen();
    // In der Kette der UID: Eine schnelle Folge-Änderung wartet so, bis die
    // Neuanlage gespeichert oder vorgemerkt ist.
    return _inKette(uid, () async {
      try {
        final etag = await _caldav.legeAnMitIcal(href: href, ical: ical);
        final aktuelle = _findeAufgabe(uid);
        if (aktuelle != null) _ersetzeAufgabe(aktuelle.kopieMit(etag: etag));
        unawaited(_speichereSnapshot());
      } catch (fehler) {
        // Aufgabe NIE wegen eines Fehlers löschen – lokal behalten und die
        // Neuanlage vormerken (offline ODER sonstiger Fehler). So geht eine
        // gerade erstellte Aufgabe niemals verloren.
        await _merkeVor(() => _queue.merkePut(
              uid: uid,
              href: href.toString(),
              ical: ical,
              neu: true,
              felder: const {},
            ));
        if (!_istNetzwerkfehler(fehler)) {
          aufgabenFehler =
              'Anlegen wird nachgeholt: ${_lesbareMeldung(fehler)}';
        }
      }
      return true;
    }).whenComplete(_speichernBeendet);
  }

  /// Sortierwert, der eine neue Hauptaufgabe an den Anfang stellt:
  /// 1024 unter das aktuelle Minimum (kleiner = weiter oben).
  int _naechsterSortWertOben() {
    final werte = aufgaben
        .where((a) => !a.istSchritt && a.sortOrder != null)
        .map((a) => a.sortOrder!);
    final minWert = werte.isEmpty ? 1024 : werte.reduce((a, b) => a < b ? a : b);
    return minWert - 1024;
  }

  /// Sortierwert, der eine neue Hauptaufgabe ans Ende stellt:
  /// 1024 über das aktuelle Maximum (größer = weiter unten).
  int _naechsterSortWertUnten() {
    final werte = aufgaben
        .where((a) => !a.istSchritt && a.sortOrder != null)
        .map((a) => a.sortOrder!);
    final maxWert = werte.isEmpty ? 1024 : werte.reduce((a, b) => a > b ? a : b);
    return maxWert + 1024;
  }

  /// Schritt zur eigenständigen Aufgabe höherstufen
  /// (Design-Doc, Abschnitt 4: Eltern-Bezug entfernen).
  Future<void> stufeSchrittHoch(String uid) {
    final schritt = aufgabeMitUid(uid);
    if (schritt == null || !schritt.istSchritt) return Future.value();
    return _aendereUndSpeichere(
      uid,
      // Lokal sofort als Wurzel-Aufgabe zeigen: Neu-Parsen des
      // gepatchten iCals passiert nach dem Speichern automatisch.
      lokal: (a) => Aufgabe(
        uid: a.uid,
        titel: a.titel,
        erledigt: a.erledigt,
        parentUid: null,
        faellig: a.faellig,
        prioritaet: a.prioritaet,
        notiz: a.notiz,
        prozent: a.prozent,
        sequence: a.sequence,
        sortOrder: a.sortOrder,
        favorit: a.favorit,
        meinTag: a.meinTag,
        erstellt: a.erstellt,
        etag: a.etag,
        href: a.href,
        rohIcal: a.rohIcal,
      ),
      felder: Feld.hochgestuft(),
    );
  }

  /// Aufgabe samt ihrer Schritte in eine andere Liste verschieben
  /// (Design-Doc, Abschnitt 5).
  Future<bool> verschiebeAufgabe(String uid, Calendar ziel) async {
    final aufgabe = aufgabeMitUid(uid);
    if (aufgabe == null) return false;
    final zuVerschieben = [
      aufgabe,
      ...aufgaben.where((a) => a.parentUid == uid),
    ];
    // Nur aus der Ansicht nehmen (neue Liste!); im Cache bleibt die Aufgabe,
    // bis sie wirklich verschoben ist.
    aufgaben = aufgaben
        .where((a) => a.uid != uid && a.parentUid != uid)
        .toList();
    notifyListeners();
    try {
      for (final einzelne in zuVerschieben) {
        await _inKette(einzelne.uid, () async {
          // Noch nicht Gesendetes erst am alten Ort abgleichen: So landet der
          // zusammengeführte Stand samt aktuellem ETag am Ziel.
          Aufgabe? abgeglichen;
          final ausstehend = _queue.eintragFuer(einzelne.uid);
          if (ausstehend != null) {
            abgeglichen = await _verarbeiteAenderung(ausstehend);
            await _merkeVor(() => _queue.bestaetige(ausstehend));
            if (abgeglichen == null) return; // am Server gelöscht
          }
          final aktuelle =
              abgeglichen ?? _findeAufgabe(einzelne.uid) ?? einzelne;
          await _caldav.verschiebeAufgabe(aktuelle, ziel);
          _entferneLokal(einzelne.uid);
        });
      }
      await aufgabenNeuLaden();
      // Ziel-Liste hat jetzt mehr, Quell-Liste weniger – Zähler auffrischen.
      unawaited(aktualisiereOffeneAnzahlen());
      return true;
    } catch (fehler) {
      // Nicht Verschobenes wieder zeigen – auch ohne Verbindung.
      _zeigeCache();
      await aufgabenNeuLaden();
      aufgabenFehler =
          'Verschieben fehlgeschlagen: ${_lesbareMeldung(fehler)}';
      notifyListeners();
      return false;
    }
  }

  /// Aufgabe samt ihrer Schritte löschen (wie in der Desktop-App:
  /// Schritte hängen an der Aufgabe und gehen mit ihr).
  /// Optimistisch aus der Anzeige entfernt, danach neu geladen
  /// (Spec: bei Anlegen/Löschen neu laden).
  Future<bool> loescheAufgabe(String uid) async {
    final aufgabe = aufgabeMitUid(uid);
    if (aufgabe == null) return false;
    final zuLoeschen = [
      ...aufgaben.where((a) => a.parentUid == uid),
      aufgabe,
    ];
    for (final einzelne in zuLoeschen) {
      _entferneLokal(einzelne.uid);
    }
    notifyListeners();

    Object? fehlschlag;
    var netzWeg = false;
    for (final einzelne in zuLoeschen) {
      final href = einzelne.href;
      if (href == null) continue; // nie gespeichert
      await _inKette(einzelne.uid, () async {
        try {
          // Ohne Netz nicht für jeden Schritt erneut in den Timeout laufen.
          if (netzWeg) throw StateError('Nicht verbunden');
          await _caldav.loescheHref(href, einzelne.etag);
          // Am Server weg: Eine noch ausstehende Änderung oder Neuanlage darf
          // die Aufgabe nicht wieder auferstehen lassen.
          if (_queue.eintragFuer(einzelne.uid) != null) {
            await _merkeVor(() => _queue.entferne(einzelne.uid));
          }
        } catch (fehler) {
          // Löschung NIE verwerfen – lokal entfernt lassen und vormerken
          // (offline ODER sonstiger Fehler). Ein Zurückladen würde die Aufgabe
          // fälschlich wieder einblenden.
          netzWeg = netzWeg || _istNetzwerkfehler(fehler);
          fehlschlag ??= fehler;
          await _merkeVor(() => _queue.merkeLoeschen(
                uid: einzelne.uid,
                href: href.toString(),
                ifMatch: einzelne.etag,
              ));
        }
      });
    }
    final fehler = fehlschlag;
    if (fehler == null) {
      await aufgabenNeuLaden();
    } else if (!_istNetzwerkfehler(fehler)) {
      aufgabenFehler = 'Löschen wird nachgeholt: ${_lesbareMeldung(fehler)}';
      notifyListeners();
    }
    return true;
  }

  /// Kern der optimistischen Updates: lokal sofort ändern und anzeigen,
  /// dann im Hintergrund speichern – OHNE die Liste neu zu laden.
  /// Schlägt das Speichern endgültig fehl, wird neu geladen, damit die
  /// Anzeige wieder dem Server entspricht.
  Future<void> _aendereUndSpeichere(
    String uid, {
    required Aufgabe Function(Aufgabe) lokal,
    required Feldaenderungen felder,
  }) {
    final aufgabe = aufgabeMitUid(uid);
    if (aufgabe == null) return Future.value();

    _ersetzeAufgabe(lokal(aufgabe));
    notifyListeners();
    return _speichereNur(uid, felder);
  }

  /// Reiht nur das Speichern geänderter Felder in die Kette der UID ein – ohne
  /// lokale Änderung und ohne notifyListeners. Der lokale Stand muss also
  /// bereits gesetzt sein (z.B. beim Umsortieren, wo alle Werte auf einmal
  /// lokal geändert und nur einmal gezeichnet werden).
  Future<void> _speichereNur(String uid, Feldaenderungen felder) {
    final patch = felderPatch(felder);
    _speichernBegonnen();
    return _inKette(uid, () async {
      // Frischen Stand nehmen: Ein vorheriges Update in der Kette kann
      // ETag und Roh-iCalendar bereits geändert haben.
      final aktuelle = _findeAufgabe(uid);
      if (aktuelle == null) return;
      final ausstehend = _queue.eintragFuer(uid);
      if (ausstehend?.art == AenderungsArt.loeschen) return;
      // Neues iCal berechnen und lokal übernehmen – so stimmen Cache/Queue und
      // Folgeänderungen bauen darauf auf (SEQUENCE zählt dabei monoton hoch).
      // Steht schon eine Änderung aus, ist SIE die Grundlage.
      final neuesIcal = patch(ausstehend?.ical ?? aktuelle.rohIcal);
      _ersetzeAufgabe(aktuelle.kopieMit(rohIcal: neuesIcal));

      if (ausstehend != null) {
        // Nicht am Queue-Eintrag vorbei speichern: Der würde den neueren
        // Stand sonst später überschreiben. Stattdessen zusammenfassen.
        await _merkeVor(() => _queue.merkePut(
              uid: uid,
              href: ausstehend.href,
              ical: neuesIcal,
              ifMatch: ausstehend.ifMatch,
              felder: felder,
            ));
        _zeigeStand(neuesIcal, aktuelle);
        unawaited(_synchronisiere());
        return;
      }
      try {
        final gespeichert = await _caldav.speichereAenderung(aktuelle, patch,
            neuAnlegen: !Feld.nurReihenfolge(felder));
        _ersetzeAufgabe(gespeichert);
        unawaited(_speichereSnapshot());
        // Erfolgreich = online: evtl. aufgestaute Änderungen nachziehen.
        unawaited(_synchronisiere());
      } on AmServerGeloescht {
        // Woanders gelöscht, hier nur umsortiert: Löschung übernehmen.
        _entferneLokal(uid);
        notifyListeners();
        unawaited(_speichereSnapshot());
      } catch (fehler) {
        // Änderung NIE verwerfen/zurückrollen – für später vormerken (offline
        // ODER sonstiger Fehler). Die lokale (optimistische) Anzeige bleibt so
        // erhalten und geht nicht durch ein Neuladen verloren.
        await _merkeVor(() => _queue.merkePut(
              uid: uid,
              href: aktuelle.href.toString(),
              ical: neuesIcal,
              ifMatch: aktuelle.etag,
              felder: felder,
            ));
        _zeigeStand(neuesIcal, aktuelle);
        if (!_istNetzwerkfehler(fehler)) {
          aufgabenFehler =
              'Speichern wird nachgeholt: ${_lesbareMeldung(fehler)}';
        }
      }
    }).whenComplete(_speichernBeendet);
  }

  /// Reiht [arbeit] hinter alle laufenden Schreibvorgänge derselben Aufgabe
  /// ein – direktes Speichern, Anlegen, Löschen, Verschieben und Queue-Sync
  /// kommen sich so nie in die Quere. Ein Fehler blockiert Nachfolger nicht.
  ///
  /// Achtung: Innerhalb von [arbeit] nie auf dieselbe Kette warten.
  Future<T> _inKette<T>(String uid, Future<T> Function() arbeit) {
    final vorgaenger = _speicherKette[uid] ?? Future<void>.value();
    final eigener = vorgaenger.then((_) => arbeit());
    late final Future<void> ende;
    ende = eigener.then<void>((_) {}, onError: (_) {}).whenComplete(() {
      if (identical(_speicherKette[uid], ende)) _speicherKette.remove(uid);
    });
    _speicherKette[uid] = ende;
    return eigener;
  }

  /// Aufgabe in der Ansicht oder – falls inzwischen eine andere Liste offen
  /// ist – im Cache suchen. Sonst ginge eine wartende Änderung verloren.
  Aufgabe? _findeAufgabe(String uid) =>
      aufgabeMitUid(uid) ??
      _alleAufgaben.where((a) => a.uid == uid).firstOrNull;

  /// Zeigt genau den vorgemerkten Stand an. Nötig, weil ein vorheriges
  /// Speichern in der Kette die optimistische Anzeige ersetzt haben kann.
  void _zeigeStand(String ical, Aufgabe bisher) {
    final neu =
        Aufgabe.ausICalendar(ical, etag: bisher.etag, href: bisher.href);
    if (neu == null) return;
    _ersetzeAufgabe(neu);
    notifyListeners();
  }

  /// Aktuelle Ansicht aus dem Cache neu aufbauen.
  void _zeigeCache() {
    final liste = aktiveListe;
    if (aktiveSmartliste != null) {
      aufgaben = List<Aufgabe>.from(_alleAufgaben);
    } else if (liste != null) {
      aufgaben = List<Aufgabe>.from(_cacheProListe[liste.uid] ?? const []);
    }
    notifyListeners();
  }

  void _zaehleOffene(String listenUid) {
    _offeneAnzahl[listenUid] = _cacheProListe[listenUid]!
        .where((a) => !a.istSchritt && !a.erledigt)
        .length;
  }

  /// Neue Aufgabe in Ansicht UND Cache aufnehmen (der Cache kann dieselbe
  /// Liste sein wie die Ansicht, darum die Prüfung).
  void _fuegeHinzu(Calendar liste, Aufgabe neue) {
    aufgaben.add(neue);
    final cache = _cacheProListe.putIfAbsent(liste.uid, () => []);
    if (!cache.any((a) => a.uid == neue.uid)) cache.add(neue);
    _zaehleOffene(liste.uid);
  }

  /// Aufgabe aus Ansicht und Cache entfernen.
  void _entferneLokal(String uid) {
    aufgaben.removeWhere((a) => a.uid == uid);
    for (final eintrag in _cacheProListe.entries) {
      final vorher = eintrag.value.length;
      eintrag.value.removeWhere((a) => a.uid == uid);
      if (eintrag.value.length != vorher) _zaehleOffene(eintrag.key);
    }
  }

  void _ersetzeAufgabe(Aufgabe neue) {
    final index = aufgaben.indexWhere((a) => a.uid == neue.uid);
    if (index >= 0) {
      aufgaben[index] = neue;
    }
    // Zähler-Cache lokal mitziehen: So passen sich Offen- und Smart-Listen-
    // Zähler sofort an, ohne erneute Server-Abfrage – z.B. wenn in der
    // Wichtig-Liste ein Stern entfernt wird, sinkt die Anzahl direkt.
    for (final eintrag in _cacheProListe.entries) {
      final i = eintrag.value.indexWhere((a) => a.uid == neue.uid);
      if (i >= 0) {
        eintrag.value[i] = neue;
        _offeneAnzahl[eintrag.key] =
            eintrag.value.where((a) => !a.istSchritt && !a.erledigt).length;
        break;
      }
    }
  }

  /// Verbindung trennen, gespeicherte Zugangsdaten löschen, Zustand leeren.
  Future<void> abmelden() async {
    _sitzung++;
    offline = false;
    _caldav.trennen();
    await _speicher.loeschen();
    gespeicherterZugang = null;
    aufgabenlisten = [];
    aktiveListe = null;
    aktiveSmartliste = null;
    aktiveAufgabeUid = null;
    aufgaben = [];
    _cacheProListe.clear();
    _offeneAnzahl.clear();
    _queue = SyncQueue();
    aufgabenFehler = null;
    fehlermeldung = null;
    await _cache.loeschen();
    notifyListeners();
  }

  /// Technische Präfixe entfernen, damit die Meldung in der UI lesbar ist.
  String _lesbareMeldung(Object fehler) {
    return fehler.toString().replaceFirst('Exception: ', '');
  }
}
