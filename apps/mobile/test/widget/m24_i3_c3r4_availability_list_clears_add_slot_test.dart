import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/coach/presentation/coach_availability_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

import '../support/failing_reads_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 3 · batch JR · REVIEW_I3_C3 C3-R4 · Manage Availability:
// the room under the last card, under a NON-LINEAR text scaler.
//
// P0-FL-58 put room under the list for the floating Add Slot button (it
// covered the last card's delete button): `56 + scale(40)`, "96 at 1×; it
// grows with that button". `scale(40)` scales a box as if it were a 40 sp
// font. Under Android 14+'s non-linear scaling a 40 sp font grows far less
// than the button's own label (14 sp, or 13 in the app theme): at 200% 40 →
// 46.9 while 14 → 26. So the room grew with a large font, not with the
// button. It is now `56 + 40 × k`, k = the factor the label's own font gets
// (as AdminSearchBox's cap, M24 C3 · C2-R1): identical at 1x and under
// linear scaling.
//
// What was verified (logs/C3R4_probe.log): on AOSP's real 1.5 and 2.0
// tables the button stays 56 tall and the last delete is NOT covered at 320
// or 390 dp in either theme — the old room was enough there. It is covered
// under the C-1 test's model at 3x (the label at the full factor, 40 sp
// nearly flat), which is not an Android setting. So the fail-first here is
// (a) the model at 3x and (b) the rule itself under AOSP's rows; the AOSP
// overlap checks are controls.
//
// HOW TO SEE IT FAIL: coach_availability_screen.dart from
// cplus-run/mission24/impl/I3_JR/before/. MOCKED (fake PostgREST).

const _uid = '00000000-0000-4000-8000-0000000c3a40';

DateTime _day() {
  final n = DateTime.now();
  return DateTime(n.year, n.month, n.day + 2, 9, 5);
}

String _iso([int addHours = 0]) =>
    _day().add(Duration(hours: addHours)).toUtc().toIso8601String();

/// AOSP's font scaling tables (frameworks/base, android/content/res/
/// FontScaleConverterFactory.java, Android 14): sp in [_from] maps to the
/// row's value, linearly in between; below 8 sp by the first ratio, above
/// 100 sp unchanged. The 1.5 and 2.0 rows, as REVIEW_I3_C3 §1d reads them:
/// at 2.0, 13.5 → 25.5 and 44 → 50.4; at 1.5, 13.5 → 21 and 44 → 44.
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

/// The model from m24_c2_c1_admin_search_box_44_at_1x_test.dart: sizes up to
/// 14 scale by the full [factor]; each unit above 14 adds only 0.5.
class _Model extends TextScaler {
  const _Model(this.factor);
  final double factor;

  @override
  double scale(double fontSize) =>
      fontSize <= 14 ? fontSize * factor : 14 * factor + (fontSize - 14) * 0.5;

  @override
  double get textScaleFactor => factor;

  @override
  bool operator ==(Object other) => other is _Model && other.factor == factor;

  @override
  int get hashCode => Object.hash(_Model, factor);
}

final _themes = <String, ThemeData? Function()>{
  'default theme': () => null,
  'TwelveCircleTheme.theme': () => TwelveCircleTheme.theme,
};

void main() {
  late FailingReadsPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    server = FailingReadsPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    setFailureSink((_) {});
    server.reads['coach_availability'] = [
      for (var i = 0; i < 12; i++)
        {
          'id': 'n$i',
          'slot_time': _iso(i ~/ 2),
          'is_booked': false,
          'duration_minutes': 30,
          'type': 'check_in',
        },
    ];
    server.reads['coaching_calls'] = [];
  });
  tearDown(resetFailureSink);

  Future<void> open(WidgetTester t, TextScaler scaler, ThemeData? theme,
      {double width = 390, double height = 844}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = Size(width, height);
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
        theme: theme,
        // The scaler replaces the view's linear one for the whole app.
        builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: scaler),
            child: child!),
        home: const CoachAvailabilityScreen()));
    await t.pumpAndSettle();
    expect(find.text('YOUR AVAILABILITY'), findsOneWidget,
        reason: 'premise: loaded');
  }

  double roomUnderList(WidgetTester t) =>
      (t.widget<ListView>(find.byType(ListView)).padding! as EdgeInsets).bottom;

  /// The font size the Add Slot label is drawn at, before scaling.
  double labelFont(WidgetTester t) => t
      .renderObject<RenderParagraph>(find.descendant(
          of: find.byType(FloatingActionButton),
          matching: find.text('Add Slot')))
      .text
      .style!
      .fontSize!;

  group('C3-R4 · the last delete is not under Add Slot (non-linear)', () {
    for (final MapEntry(key: themeName, value: theme) in _themes.entries) {
      for (final (name, scaler, w, h) in [
        ('the C-1 model at 3x', const _Model(3), 320.0, 568.0),
        ('the C-1 model at 3x', const _Model(3), 390.0, 844.0),
        ("control: AOSP's 2.0 row", _aosp20, 320.0, 568.0),
        ("control: AOSP's 1.5 row", _aosp15, 320.0, 568.0),
      ]) {
        testWidgets('$name · $themeName · ${w.toInt()}dp', (t) async {
          await open(t, scaler, theme(), width: w, height: h);
          await t.drag(find.byType(ListView), const Offset(0, -40000));
          await t.pumpAndSettle();
          final last =
              t.getRect(find.byIcon(Icons.delete_outline_rounded).last);
          final fab = t.getRect(find.byType(FloatingActionButton));
          // ignore: avoid_print
          print('M24-C3R4 $name · $themeName · ${w.toInt()}dp · '
              'room=${roomUnderList(t).toStringAsFixed(2)} fab=$fab '
              'lastDelete=$last');
          expect(last.overlaps(fab), isFalse,
              reason: 'delete $last under the Add Slot button $fab');
        });
      }
    }
  });

  group('C3-R4 · the room grows by the factor the label gets', () {
    for (final MapEntry(key: themeName, value: theme) in _themes.entries) {
      for (final (name, scaler) in [
        ("AOSP's 2.0 row", _aosp20),
        ("AOSP's 1.5 row", _aosp15),
        ('the C-1 model at 2x', const _Model(2)),
      ]) {
        testWidgets('$name · $themeName', (t) async {
          await open(t, scaler, theme());
          final f = labelFont(t);
          final k = scaler.scale(f) / f;
          expect(k, greaterThan(scaler.scale(40) / 40),
              reason: 'premise: non-linear, the label grows more than 40 sp');
          expect(roomUnderList(t), closeTo(56 + 40 * k, 1e-9),
              reason: 'the room grows with the button (its label, '
                  '${f}sp), not as a 40 sp font would');
        });
      }
    }
  });

  group('C3-R4 · control: identical to before at 1x and under linear', () {
    for (final s in const [0.85, 1.0, 1.3, 2.0, 3.0]) {
      testWidgets('linear ${s}x: 56 + scale(40)', (t) async {
        await open(t, TextScaler.linear(s), null);
        expect(roomUnderList(t), closeTo(56 + 40 * s, 1e-9));
        if (s == 1.0) expect(roomUnderList(t), 96);
      });
    }
  });
}
