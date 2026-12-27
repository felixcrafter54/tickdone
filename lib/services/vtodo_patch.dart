import 'dart:math';

import 'package:enough_icalendar/enough_icalendar.dart';

import '../models/aufgabe.dart';

/// Eine Änderung am Roh-iCalendar einer Aufgabe: nimmt den Text vom Server
/// und liefert den geänderten Text. Als Funktion, damit sie bei einem
/// ETag-Konflikt (412) auf den frisch geholten Stand erneut angewendet
/// werden kann.
typedef IcalPatch = String Function(String ical);

/// Wendet [aenderung] auf die VTODO im iCalendar-Text an und erhöht dabei
/// SEQUENCE und setzt LAST-MODIFIED (Spec, Abschnitt 2 "Speichern/Sync").
///
/// Alle nicht angefassten Properties (X-APPLE-SORT-ORDER, CATEGORIES,
/// RELATED-TO, ...) bleiben erhalten: Das Dokument wird geparst, punktuell
/// geändert und komplett wieder serialisiert – nichts wird neu aufgebaut.
String patcheVTodo(
  String ical,
  void Function(VTodo vtodo) aenderung, {
  DateTime? jetzt,
}) {
  final komponente = VComponent.parse(ical);
  final VComponent wurzel;
  final VTodo vtodo;
  if (komponente is VCalendar) {
    wurzel = komponente;
    vtodo = komponente.children.whereType<VTodo>().first;
  } else if (komponente is VTodo) {
    wurzel = komponente;
    vtodo = komponente;
  } else {
    throw ArgumentError('Text enthält kein VTODO');
  }

  aenderung(vtodo);
  vtodo.sequence = (vtodo.sequence ?? 0) + 1;
  vtodo.lastModified = (jetzt ?? DateTime.now()).toUtc();

  return wurzel.toString();
}

/// Welche Felder der Nutzer geändert hat, samt neuem Wert. Im Gegensatz zu
/// einem [IcalPatch] lässt sich das als JSON speichern – so kann auch eine
/// offline gemerkte Änderung später auf einen inzwischen fremd geänderten
/// Stand angewendet werden, ohne dessen übrige Felder zu überschreiben.
typedef Feldaenderungen = Map<String, Object?>;

/// Erzeugt [Feldaenderungen]. Alle Werte sind JSON-tauglich, Zeitpunkte
/// stehen als ISO-Text darin. Die Schlüssel stehen in gespeicherten Queues –
/// nicht umbenennen.
abstract final class Feld {
  static const _erledigt = 'erledigt';
  static const _titel = 'titel';
  static const _notiz = 'notiz';
  static const _notizBasis = 'notizBasis';
  static const _faellig = 'faellig';
  static const _sortierung = 'sortierung';
  static const _wichtig = 'wichtig';
  static const _meinTag = 'meinTag';
  static const _hochgestuft = 'hochgestuft';

  /// Merkt den Zeitpunkt des Abhakens (null = wieder offen), damit COMPLETED
  /// auch bei späterem Sync stimmt.
  static Feldaenderungen erledigt(bool wert, {DateTime? jetzt}) => {
        _erledigt:
            wert ? (jetzt ?? DateTime.now()).toUtc().toIso8601String() : null,
      };

  static Feldaenderungen titel(String wert) => {_titel: wert};

  /// [basis] ist die Notiz, auf der die Änderung aufbaut. Steht am Server
  /// inzwischen etwas anderes, bleiben beide Fassungen erhalten (siehe
  /// [fuehreNotizenZusammen]); ohne [basis] wird überschrieben.
  static Feldaenderungen notiz(String wert, {String? basis}) =>
      {_notiz: wert, _notizBasis: ?basis};

  static Feldaenderungen faellig(DateTime? wert) =>
      {_faellig: wert?.toIso8601String()};
  static Feldaenderungen sortierung(int wert) => {_sortierung: wert};
  static Feldaenderungen wichtig(bool wert) => {_wichtig: wert};

  /// Merkt den Tag, für den markiert wurde (null = Markierung entfernt).
  static Feldaenderungen meinTag(bool wert, {DateTime? heute}) => {
        _meinTag: wert ? (heute ?? DateTime.now()).toIso8601String() : null,
      };

  static Feldaenderungen hochgestuft() => {_hochgestuft: true};

  /// Fasst zwei aufeinanderfolgende Änderungen zusammen: Je Feld zählt der
  /// letzte Wert, bei der Notiz-Basis aber der ERSTE – nur ihn kennt der Server.
  static Feldaenderungen zusammen(
          Feldaenderungen alt, Feldaenderungen neu) =>
      {
        ...alt,
        ...neu,
        if (alt.containsKey(_notiz)) _notizBasis: ?alt[_notizBasis],
      };

  /// Ob NUR die Reihenfolge geändert wurde – keine inhaltliche Bearbeitung.
  /// Beim Umsortieren bekommen auch unbeteiligte Aufgaben neue Werte.
  static bool nurReihenfolge(Feldaenderungen felder) =>
      felder.length == 1 && felder.containsKey(_sortierung);
}

/// Wendet alle [felder] auf ein iCalendar an; alles andere bleibt erhalten.
/// Leere [felder] lassen den Text unverändert.
IcalPatch felderPatch(Feldaenderungen felder) => (ical) {
      DateTime? zeit(Object? wert) =>
          wert == null ? null : DateTime.parse(wert as String);
      var ergebnis = ical;
      for (final MapEntry(key: feld, value: wert) in felder.entries) {
        final patch = switch (feld) {
          Feld._erledigt =>
            erledigtPatch(wert != null, erledigtAm: zeit(wert)),
          Feld._titel => titelPatch(wert as String),
          Feld._notiz => _notizAbgleichPatch(
              wert as String, felder[Feld._notizBasis] as String?),
          Feld._notizBasis => (String text) => text, // gehört zu "notiz"
          Feld._faellig => faelligPatch(zeit(wert)),
          Feld._sortierung => sortOrderPatch(wert as int),
          Feld._wichtig => wichtigPatch(wert as bool),
          Feld._meinTag => meinTagPatch(wert != null, heute: zeit(wert)),
          Feld._hochgestuft => hochstufenPatch(),
          // Lieber hängen bleiben als eine Änderung still verlieren.
          _ => throw FormatException('Unbekanntes Feld: $feld'),
        };
        ergebnis = patch(ergebnis);
      }
      return ergebnis;
    };

/// Abhaken bzw. wieder öffnen. [erledigtAm]: abweichender Zeitpunkt für
/// COMPLETED (offline abgehakt, später synchronisiert).
IcalPatch erledigtPatch(bool erledigt,
        {DateTime? jetzt, DateTime? erledigtAm}) =>
    (ical) => patcheVTodo(ical, (vtodo) {
          if (erledigt) {
            vtodo.status = TodoStatus.completed;
            vtodo.percentComplete = 100;
            vtodo.completed =
                (erledigtAm ?? jetzt ?? DateTime.now()).toUtc();
          } else {
            vtodo.status = TodoStatus.needsAction;
            vtodo.percentComplete = null;
            vtodo.completed = null;
          }
        }, jetzt: jetzt);

/// Titel ändern.
IcalPatch titelPatch(String titel) =>
    (ical) => patcheVTodo(ical, (vtodo) => _setzeText(vtodo, 'SUMMARY', titel));

/// Notiz ändern (leer = Property entfernen).
IcalPatch notizPatch(String notiz) => (ical) => patcheVTodo(
    ical,
    (vtodo) => _setzeText(vtodo, 'DESCRIPTION', notiz.isEmpty ? null : notiz));

IcalPatch _notizAbgleichPatch(String eigene, String? basis) => (ical) {
      if (basis == null) return notizPatch(eigene)(ical);
      final fremde = Aufgabe.ausICalendar(ical)?.notiz ?? '';
      return notizPatch(fuehreNotizenZusammen(
          basis: basis, eigene: eigene, fremde: fremde))(ical);
    };

/// Führt zwei Fassungen einer Notiz zusammen, die beide auf [basis] aufbauen.
/// Hat nur eine Seite etwas geändert, zählt diese. Haben beide etwas anderes
/// geschrieben, steht die eigene Fassung oben und die fremde darunter – Text
/// geht nie still verloren. Eine geleerte Notiz weicht der geänderten.
String fuehreNotizenZusammen({
  required String basis,
  required String eigene,
  required String fremde,
  DateTime? jetzt,
}) {
  // Zeilenenden und Rand-Leerraum sind kein inhaltlicher Unterschied.
  String norm(String text) => text.replaceAll('\r\n', '\n').trim();
  final e = norm(eigene), f = norm(fremde), b = norm(basis);
  if (f == b || f.isEmpty) return eigene;
  if (e == f || e == b || e.isEmpty) return fremde;
  const marke = '--- Andere Version (';
  // Schon zusammengeführt, nur die Antwort des Servers ging verloren.
  if (f.startsWith('$e\n\n$marke')) return fremde;

  final z = jetzt ?? DateTime.now();
  String zwei(int n) => n.toString().padLeft(2, '0');
  final zeit = '${zwei(z.day)}.${zwei(z.month)}.${z.year}, '
      '${zwei(z.hour)}:${zwei(z.minute)}';
  return '$e\n\n$marke$zeit) ---\n$f';
}

/// Setzt eine Text-Property mit vollständigem RFC-5545-Escaping.
/// (Die Setter des Pakets escapen Semikolon und Backslash nicht.)
void _setzeText(VTodo vtodo, String name, String? wert) {
  vtodo.setOrRemoveProperty(
    name,
    wert == null ? null : TextProperty('$name:${_escapeText(wert)}'),
  );
}

/// Manuelle Reihenfolge setzen (X-APPLE-SORT-ORDER, kleiner = weiter oben).
IcalPatch sortOrderPatch(int wert) => (ical) => patcheVTodo(ical, (vtodo) {
      vtodo.properties.removeWhere((p) => p.name == 'X-APPLE-SORT-ORDER');
      vtodo.properties.add(TextProperty('X-APPLE-SORT-ORDER:$wert'));
    });

/// Fälligkeit setzen oder (mit null) entfernen.
IcalPatch faelligPatch(DateTime? datum) =>
    (ical) => patcheVTodo(ical, (vtodo) => vtodo.due = datum);

/// "Wichtig" (Stern) setzen/entfernen – gespeichert als hohe Priorität
/// (PRIORITY 1). Beim Entfernen wird auch der FAVORITE-Marker aus
/// Bestandsdaten mit ausgeräumt, sonst bliebe der Stern hängen.
IcalPatch wichtigPatch(bool wichtig) =>
    (ical) => patcheVTodo(ical, (vtodo) {
          vtodo.priorityInt = wichtig ? 1 : null;
          if (!wichtig) {
            final kategorien =
                List<String>.from(vtodo.categories ?? const [])
                  ..removeWhere((k) => k == 'FAVORITE');
            vtodo.categories = kategorien.isEmpty ? null : kategorien;
          }
        });

/// "Mein Tag" setzen/entfernen – Marker `MYDAY-<heute>` in CATEGORIES.
/// Alte MYDAY-Marker (auch die alte Schreibweise FELIX-MYDAY-…) werden
/// dabei immer entfernt, so verfällt die Markierung über Nacht von selbst.
IcalPatch meinTagPatch(bool meinTag, {DateTime? heute}) =>
    (ical) => patcheVTodo(ical, (vtodo) {
          final kategorien = List<String>.from(vtodo.categories ?? const [])
            ..removeWhere((k) => k.contains('MYDAY-'));
          if (meinTag) {
            kategorien.add(Aufgabe.mydayMarker(heute ?? DateTime.now()));
          }
          vtodo.categories = kategorien.isEmpty ? null : kategorien;
        });

/// Schritt zur eigenständigen Aufgabe höherstufen: Der Eltern-Bezug
/// (RELATED-TO mit RELTYPE=PARENT oder ohne RELTYPE) wird entfernt
/// (Design-Doc, Abschnitt 4).
IcalPatch hochstufenPatch() => (ical) => patcheVTodo(ical, (vtodo) {
      vtodo.properties.removeWhere((prop) {
        if (prop.name != 'RELATED-TO') return false;
        final reltype = prop.parameters['RELTYPE'];
        return reltype == null ||
            (reltype is RelationshipParameter &&
                reltype.relationship == Relationship.parent);
      });
    });

/// Kopiert ein VTODO mit NEUER UID und (optional) umgehängtem Eltern-Bezug –
/// fürs Duplizieren einer Liste. SEQUENCE wird auf 0 gesetzt, LAST-MODIFIED
/// aktualisiert; alle übrigen Properties bleiben erhalten.
String kopiereVTodo(
  String ical, {
  required String neueUid,
  String? neuerParent,
  DateTime? jetzt,
}) {
  final komponente = VComponent.parse(ical);
  final VComponent wurzel;
  final VTodo vtodo;
  if (komponente is VCalendar) {
    wurzel = komponente;
    vtodo = komponente.children.whereType<VTodo>().first;
  } else if (komponente is VTodo) {
    wurzel = komponente;
    vtodo = komponente;
  } else {
    throw ArgumentError('Text enthält kein VTODO');
  }

  // UID ersetzen.
  vtodo.properties.removeWhere((p) => p.name == 'UID');
  vtodo.properties.add(TextProperty('UID:$neueUid'));

  // Eltern-Bezug (RELATED-TO PARENT / ohne RELTYPE) neu setzen.
  vtodo.properties.removeWhere((p) {
    if (p.name != 'RELATED-TO') return false;
    final reltype = p.parameters['RELTYPE'];
    return reltype == null ||
        (reltype is RelationshipParameter &&
            reltype.relationship == Relationship.parent);
  });
  if (neuerParent != null) {
    vtodo.properties.add(TextProperty('RELATED-TO;RELTYPE=PARENT:$neuerParent'));
  }

  vtodo.sequence = 0;
  vtodo.lastModified = (jetzt ?? DateTime.now()).toUtc();
  return wurzel.toString();
}

/// Erzeugt eine neue eindeutige UID für eine Aufgabe.
String neueUid() {
  final zufall = Random().nextInt(0xFFFFFF).toRadixString(16);
  return '${DateTime.now().millisecondsSinceEpoch}-$zufall@tickdone';
}

/// Erzeugt das iCalendar für eine neue Aufgabe bzw. einen neuen Schritt
/// (mit [parentUid] als RELATED-TO;RELTYPE=PARENT, Spec Abschnitt 2).
/// [sortOrder] setzt X-APPLE-SORT-ORDER (kleiner = weiter oben).
String neuesVTodoIcal({
  required String uid,
  required String titel,
  String? parentUid,
  int? sortOrder,
  DateTime? jetzt,
}) {
  final stempel = _utcStempel((jetzt ?? DateTime.now()).toUtc());
  final zeilen = [
    'BEGIN:VCALENDAR',
    'VERSION:2.0',
    'PRODID:-//Tickdone//DE',
    'BEGIN:VTODO',
    'UID:$uid',
    'DTSTAMP:$stempel',
    'CREATED:$stempel',
    'LAST-MODIFIED:$stempel',
    'SUMMARY:${_escapeText(titel)}',
    'STATUS:NEEDS-ACTION',
    'SEQUENCE:0',
    if (sortOrder != null) 'X-APPLE-SORT-ORDER:$sortOrder',
    if (parentUid != null) 'RELATED-TO;RELTYPE=PARENT:$parentUid',
    'END:VTODO',
    'END:VCALENDAR',
    '',
  ];
  return zeilen.join('\r\n');
}

/// UTC-Zeitstempel im iCalendar-Format, z.B. 20260705T143000Z.
String _utcStempel(DateTime utc) {
  String zweistellig(int wert) => wert.toString().padLeft(2, '0');
  return '${utc.year}${zweistellig(utc.month)}${zweistellig(utc.day)}'
      'T${zweistellig(utc.hour)}${zweistellig(utc.minute)}'
      '${zweistellig(utc.second)}Z';
}

/// Escaped Text nach RFC 5545 (Backslash, Semikolon, Komma, Zeilenumbruch).
String _escapeText(String text) => text
    .replaceAll('\\', '\\\\')
    .replaceAll(';', '\\;')
    .replaceAll(',', '\\,')
    .replaceAll('\n', '\\n');
