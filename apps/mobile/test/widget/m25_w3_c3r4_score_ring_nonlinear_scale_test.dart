import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W3 · REVIEW_I3_C3 C3-R4 (the client_detail site): the coach's
// client page, 12 Circle Score ring, under a NON-LINEAR text scaler.
//
// P0-FL-48 grew the ring's box with the text so its readout ("100" over
// "/100", 18 sp and 9 sp) fits: `scale(72).clamp(72, 112)`. That scales the
// box as if it were a 72 sp font. Android 14+ scales fonts non-linearly: at
// 200% a 72 sp font grows to about 75 while the 18 sp readout grows to 30.
// So the box barely grew, and the readout was shrunk to fit it (its
// FittedBox fallback) at exactly the setting it was meant to grow at. The box
// now grows by the factor the readout's own font gets (`scale(18) / 18`), as
// the Manage Availability fix did (M24 · C3-R4): the same at 1x and under
// linear scaling (72 x k is then scale(72)).
//
// HOW TO SEE IT FAIL: client_detail_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/REVIEW_I3_C3-R4_before.log).
// MOCKED (reads overridden).

const _uid = '00000000-0000-4000-8000-0000000c3a44';
const _clientId = '00000000-0000-4000-8000-00000000c344';

/// AOSP's font scaling tables (frameworks/base, android/content/res/
/// FontScaleConverterFactory.java, Android 14): sp in [_from] maps to the
/// row's value, linearly in between; below 8 sp by the first ratio, above
/// 100 sp unchanged (as m24_i3_c3r4_availability_list_clears_add_slot_test).
class _Aosp extends TextScaler {
  const _Aosp(this.preset, this.row);
  final double preset;
  final List<double> row;
  static const _from = <double>[8, 10, 12, 14, 18, 20, 24, 30, 100];

  @override
  double scale(double fontSize) {
    if (fontSize <= _from.first) return fontSize * row.first / _from.first;
    if (fontSize >= _from.last) return fontSize * row.last / _from.last;
    var i = 1;
    while (_from[i] < fontSize) {
      i++;
    }
    final f0 = _from[i - 1], f1 = _from[i];
    return row[i - 1] + (fontSize - f0) / (f1 - f0) * (row[i] - row[i - 1]);
  }

  @override
  double get textScaleFactor => preset;

  @override
  bool operator ==(Object other) => other is _Aosp && other.preset == preset;

  @override
  int get hashCode => Object.hash(_Aosp, preset);
}

const _aosp15 = _Aosp(1.5, [12, 15, 18, 22, 24, 26, 28, 30, 100]);
const _aosp20 = _Aosp(2.0, [16, 20, 24, 26, 30, 34, 36, 38, 100]);

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });

  Future<void> open(WidgetTester t, TextScaler scaler) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(390, 8000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        clientDetailProvider(_clientId).overrideWith((ref) async => {
              'id': _clientId,
              'first_name': 'Jordan',
              'last_name': 'Test',
              'role': 'client',
              // The widest readout: "100".
              'today_score': {
                'total_score': 100,
                'workout_points': 30,
                'nutrition_points': 30,
                'habits_points': 20,
                'checkin_points': 10,
              },
            }),
        clientHasPaidPlanProvider(_clientId).overrideWith((ref) async => false),
        clientScheduleProvider(_clientId).overrideWith((ref) async => null),
        clientScoreProvider(_clientId).overrideWith((ref) async => null),
      ],
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: scaler),
            child: child!),
        home: const ClientDetailScreen(
            clientId: _clientId, clientName: 'Jordan', owner: _uid),
      ),
    ));
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The ring's box: the SizedBox around its progress indicator.
  Size ringBox(WidgetTester t) => t.getSize(find
      .ancestor(
          of: find.byType(CircularProgressIndicator),
          matching: find.byType(SizedBox))
      .first);

  /// The readout ("100" over "/100") at the size it is laid out at, before
  /// any scaling down.
  Size readout(WidgetTester t) => t.getSize(find
      .ancestor(of: find.text('/100'), matching: find.byType(Column))
      .first);

  /// The readout fits the ring as laid out: its FittedBox does not shrink it.
  void expectReadoutNotShrunk(WidgetTester t, String what) {
    final box = ringBox(t);
    final r = readout(t);
    expect(r.width, lessThanOrEqualTo(box.width + 0.01),
        reason: 'THE defect ($what): the readout is ${r.width} wide and the '
            'ring ${box.width}: it is shrunk to fit');
    expect(r.height, lessThanOrEqualTo(box.height + 0.01),
        reason: 'THE defect ($what): the readout is ${r.height} high and the '
            'ring ${box.height}: it is shrunk to fit');
  }

  testWidgets(
      'AOSP 200% (non-linear): the ring grows with its readout, which is '
      'not shrunk', (t) async {
    await open(t, _aosp20);
    expect(find.text('/100'), findsOneWidget, reason: 'premise: the ring');
    expect(_aosp20.scale(72), lessThan(_aosp20.scale(18) / 18 * 72),
        reason: 'premise: a 72 sp font grows less than the readout');
    expectReadoutNotShrunk(t, 'AOSP 2.0');
    expect(t.takeException(), isNull);
  });

  // At 150% a 72 sp font maps to 72 (the box did not grow at all) while the
  // readout's 18 sp grows to 24: "100" no longer fits 72.
  testWidgets(
      'AOSP 150% (non-linear): the ring grows with its readout, which is '
      'not shrunk', (t) async {
    await open(t, _aosp15);
    expect(_aosp15.scale(72), closeTo(72, 1e-9),
        reason: 'premise: a 72 sp font does not grow at 150%');
    // M25 · FIX6 · M25-FIN-08(d): the readout check below fails on BASE by
    // only 0.75 px, through the bold font's widening. This one is structural
    // and does not depend on the font: the box grows by the readout's own
    // factor, 72 x scale(18) / 18 = 96 (BASE: 72, as scale(72)).
    expect(ringBox(t).width, closeTo(72 * _aosp15.scale(18) / 18, 0.001),
        reason: 'the ring grows by the factor its 18 sp readout gets');
    expect(ringBox(t).height, closeTo(72 * _aosp15.scale(18) / 18, 0.001));
    expectReadoutNotShrunk(t, 'AOSP 1.5');
    expect(t.takeException(), isNull);
  });

  testWidgets('control: at 1x the ring is 72 x 72, as before', (t) async {
    await open(t, TextScaler.noScaling);
    expect(ringBox(t), const Size(72, 72));
    expectReadoutNotShrunk(t, '1x');
  });

  testWidgets(
      'control: linear 2x: capped at 112, as before (72 x 2 = scale(72) '
      '= 144)', (t) async {
    await open(t, const TextScaler.linear(2));
    expect(ringBox(t), const Size(112, 112));
    expectReadoutNotShrunk(t, 'linear 2x');
  });

  testWidgets('control: linear 1.3x: 93.6, as before (scale(72))', (t) async {
    await open(t, const TextScaler.linear(1.3));
    expect(ringBox(t).width, closeTo(72 * 1.3, 0.001));
  });
}
