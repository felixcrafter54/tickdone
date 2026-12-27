// Die Netzüberwachung muss die GANZE Laufzeit aktiv sein. Früher hing sie am
// Startbildschirm und verschwand mit ihm, sobald die Hauptansicht kam.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tickdone/main.dart';
import 'package:tickdone/services/verbindung_waechter.dart';
import 'package:tickdone/state/app_state.dart';
import 'package:tickdone/ui/login_screen.dart';
import 'package:tickdone/ui/verbindungs_ueberwachung.dart';

class _FakeWaechter extends VerbindungWaechter {
  final melder = StreamController<bool>();
  @override
  Stream<bool> get online => melder.stream;
}

class _ZaehlenderState extends AppState {
  int versuche = 0;
  int scheitern = 0;

  @override
  Future<void> aktualisieren() async {
    versuche++;
    offline = versuche <= scheitern;
  }
}

void main() {
  testWidgets('ganze App: reagiert auch nach dem Startbildschirm', (t) async {
    SharedPreferences.setMockInitialValues({});
    final messenger = t.binding.defaultBinaryMessenger;
    var speicherZugriffe = 0;
    messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (aufruf) async {
      speicherZugriffe++;
      return null;
    });
    MockStreamHandlerEventSink? netz;
    messenger.setMockStreamHandler(
      const EventChannel('dev.fluttercommunity.plus/connectivity_status'),
      MockStreamHandler.inline(
        onListen: (_, sink) {
          netz = sink;
        },
        onCancel: (_) {
          netz = null;
        },
      ),
    );

    await t.pumpWidget(const TickdoneApp());
    await t.pumpAndSettle();
    expect(find.byType(LoginScreen), findsOneWidget);
    expect(netz, isNotNull, reason: 'Überwachung wurde beendet');

    netz!.success(['none']);
    await t.pump();
    final vorher = speicherZugriffe;
    netz!.success(['wifi']);
    await t.pump();
    // Netz zurück: Anmeldung mit gespeicherten Zugangsdaten wird versucht.
    expect(speicherZugriffe, greaterThan(vorher));
  });

  group('erneuter Versuch', () {
    late _FakeWaechter waechter;
    late _ZaehlenderState state;

    Future<void> starte(WidgetTester t, {required int scheitern}) async {
      waechter = _FakeWaechter();
      state = _ZaehlenderState()..scheitern = scheitern;
      await t.pumpWidget(ChangeNotifierProvider<AppState>.value(
        value: state,
        child: VerbindungsUeberwachung(
            waechter: waechter, child: const SizedBox()),
      ));
      waechter.melder.add(false);
      await t.pump();
      waechter.melder.add(true);
      await t.pump();
    }

    testWidgets('wenn das Netz noch nicht trägt, bis es klappt', (t) async {
      await starte(t, scheitern: 2);
      expect(state.versuche, 1);
      await t.pump(const Duration(seconds: 3));
      expect(state.versuche, 2);
      await t.pump(const Duration(seconds: 10));
      expect(state.versuche, 3);
      await t.pump(const Duration(minutes: 5));
      expect(state.versuche, 3);
    });

    testWidgets('endet, wenn das Netz wieder weg ist', (t) async {
      await starte(t, scheitern: 99);
      waechter.melder.add(false);
      await t.pump(const Duration(minutes: 5));
      expect(state.versuche, 1);
    });

    testWidgets('gibt nach drei Wiederholungen auf', (t) async {
      await starte(t, scheitern: 99);
      for (var i = 0; i < 6; i++) {
        await t.pump(const Duration(minutes: 1));
      }
      expect(state.versuche, 4);
    });
  });
}
