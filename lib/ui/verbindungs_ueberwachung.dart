import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../services/verbindung_waechter.dart';
import '../state/app_state.dart';

/// Umhüllt die App und stößt bei RÜCKKEHR der Netzwerkverbindung automatisch
/// das Nachsynchronisieren an – so muss der Nutzer offline gesammelte
/// Änderungen nicht von Hand hochladen.
class VerbindungsUeberwachung extends StatefulWidget {
  const VerbindungsUeberwachung(
      {super.key, required this.child, this.waechter});

  final Widget child;

  /// Nur für Tests austauschbar.
  final VerbindungWaechter? waechter;

  @override
  State<VerbindungsUeberwachung> createState() =>
      _VerbindungsUeberwachungState();
}

class _VerbindungsUeberwachungState extends State<VerbindungsUeberwachung> {
  /// Das Netz wird oft schon gemeldet, bevor Anfragen durchkommen. Bleibt die
  /// App danach offline, wird in diesen Abständen erneut versucht.
  static const _wartezeiten = [
    Duration(seconds: 3),
    Duration(seconds: 10),
    Duration(seconds: 30),
  ];

  StreamSubscription<bool>? _abo;
  Timer? _wiederholung;
  bool? _warOnline;

  @override
  void initState() {
    super.initState();
    _abo = (widget.waechter ?? VerbindungWaechter()).online.listen(_beiVerbindungswechsel);
  }

  void _beiVerbindungswechsel(bool online) {
    // Beim Übergang offline -> online: Rückstand hochschreiben UND die aktuelle
    // Ansicht neu laden (aktualisieren meldet bei Bedarf erst an, synct, lädt
    // dann frisch und löscht das Offline-Flag).
    if (online && _warOnline != true && mounted) {
      _wiederholung?.cancel();
      unawaited(_versuche(0));
    }
    if (!online) _wiederholung?.cancel();
    _warOnline = online;
  }

  Future<void> _versuche(int nummer) async {
    final app = context.read<AppState>();
    await app.aktualisieren();
    if (!mounted || _warOnline != true || !app.offline) return;
    if (nummer >= _wartezeiten.length) return;
    _wiederholung?.cancel();
    _wiederholung = Timer(_wartezeiten[nummer], () => _versuche(nummer + 1));
  }

  @override
  void dispose() {
    _abo?.cancel();
    _wiederholung?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
