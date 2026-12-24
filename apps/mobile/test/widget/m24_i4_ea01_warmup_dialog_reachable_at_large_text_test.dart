import 'dart:async';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/notifications/domain/notification_provider.dart';
import 'package:circle_fitness/features/workout/data/workout_service.dart';
import 'package:circle_fitness/features/workout/domain/load_format.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:circle_fitness/features/workout/presentation/active_workout_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';

import '../support/fit_matrix.dart';
import '../support/two_member_postgrest.dart'
    show initTwoMemberSupabase, memberA, signInAs;
import '../support/workout_members_server.dart';

// Mission 24 · Item 4 · batch X1 · EA-I4-01 (REVIEW_I4_ERRORS_A11Y I4-01):
// the Workout Zone's warm-up dialog keeps its only way out reachable at large
// text.
//
// The dialog is raised for every session that has not answered it, cannot be
// dismissed (barrierDismissible: false; iOS has no back gesture for a popup)
// and was a plain Column: at large text its content was taller than the
// screen, the Column overflowed and "I'm Warmed Up — Let's Go" was clipped
// out of it — neither drawn nor hit-testable. The member's only way on was to
// force-quit, and the next session asked again. Separately its label was one
// unwrapped Row, wider than the button on a 320 dp phone.
//
// Fixed as the four admin dialogs were (I3_C, M17-ENG5): the content scrolls;
// the label wraps (Flexible, centred) and the button grows with it from a 50
// dp minimum (UX-49/50: grow, never shrink). At normal text nothing moves:
// the 1x controls pin the base geometry on 375 and 390 dp, in the default
// theme and in the app's TwelveCircleTheme (whose buttons are 54 dp unless
// told otherwise).
//
// THE PROBE (REVIEW_I4_ERRORS_A11Y §4.1). 320×568, 375×667 and 390×844 at
// linear 1.0/1.3/1.5/2.0 and at Android 14's non-linear 1.5 and 2.0 presets
// (AOSP FontScaleConverterFactory rows, as m24_i3_c3r4_… reads them), each in
// two fonts: the test font (one em per glyph, about twice as wide as a
// phone's: the strict case) and Roboto from the Flutter SDK cache (a phone
// font; NOT the app's own, which is not available here: the device estimate).
// Each cell prints `M24-I4-PROBE` (overflow, the button's place, whether a
// tap at its centre reaches it, whether its label is cut) BEFORE asserting:
// the button lies inside the dialog, a tap reaches it and dismisses the
// dialog (the answer recorded), and nothing in the dialog overflows.
//
// Harness: m17_workout_fit_test's (WorkoutMembersServer, member A, real auth)
// with the Zone opened directly on a sample workout. MOCKED.
// HOW TO SEE IT FAIL: active_workout_screen.dart from
// cplus-run/mission24/impl/I4_X1/before/.

const _family = 'M24I4Roboto';
const _families = [
  _family,
  'SchibstedGrotesk_regular',
  'SchibstedGrotesk_500',
];
const _welcome = 'Welcome to the Workout Zone';

String _sdkFonts() {
  final root = Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable)
          .parent
          .parent
          .parent
          .parent
          .parent
          .parent
          .path;
  return '$root/bin/cache/artifacts/material_fonts';
}

/// AOSP's font scaling tables (frameworks/base, android/content/res/
/// FontScaleConverterFactory.java, Android 14), as
/// m24_i3_c3r4_availability_list_clears_add_slot_test.dart has them: sp in
/// [_from] maps to the row's value, linearly in between.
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

const _phones = [(320.0, 568.0), (375.0, 667.0), (390.0, 844.0)];
final _scalers = <(String, TextScaler)>[
  ('1.0x', const TextScaler.linear(1.0)),
  ('1.3x', const TextScaler.linear(1.3)),
  ('1.5x', const TextScaler.linear(1.5)),
  ('2.0x', const TextScaler.linear(2.0)),
  ('AOSP 1.5', const _Aosp(1.5, [12, 15, 18, 22, 24, 26, 28, 30, 100])),
  ('AOSP 2.0', const _Aosp(2.0, [16, 20, 24, 26, 30, 34, 36, 38, 100])),
];

String _r(Rect r) =>
    '(${r.left.toStringAsFixed(1)},${r.top.toStringAsFixed(1)} '
    '${r.width.toStringAsFixed(1)}×${r.height.toStringAsFixed(1)})';

void main() {
  late WorkoutMembersServer server;
  late ProviderContainer c;
  late GoRouter router;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    final dir = _sdkFonts();
    // Roboto under this test's family, and under the two families
    // TwelveCircleTheme asks google_fonts for (not bundled, not fetched here),
    // so the app theme's controls are measured in a phone font too.
    for (final family in _families) {
      final loader = FontLoader(family);
      for (final f in [
        'Roboto-Regular.ttf',
        'Roboto-Medium.ttf',
        'Roboto-Bold.ttf',
        'Roboto-Black.ttf'
      ]) {
        final file = File('$dir/$f');
        expect(file.existsSync(), isTrue,
            reason: 'premise: the Flutter SDK cache has $f');
        loader.addFont(
            Future.value(ByteData.sublistView(file.readAsBytesSync())));
      }
      await loader.load();
    }
    server = WorkoutMembersServer();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    setFailureSink((_) {});
    await signInAs(memberA);
    c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      memberPrefersMetricProvider.overrideWithValue(true),
      notificationsStreamProvider.overrideWith((ref) => const AsyncData([])),
      assignedCoachProvider.overrideWith((ref) async => null),
    ]);
    c.listen(restoringUserIdProvider, (_, __) {});
  });

  tearDown(() {
    resetFailureSink();
    c.dispose();
  });

  Future<void> settle(WidgetTester t, [int n = 12]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The Zone on a sample workout, its warm-up dialog up.
  Future<void> open(WidgetTester t,
      {required double w,
      required double h,
      required TextScaler scaler,
      ThemeData? theme}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = Size(w, h);
    addTearDown(t.view.reset);
    c.read(selectedWorkoutProvider.notifier).state =
        WorkoutService().getSampleWorkouts().first;
    router = GoRouter(initialLocation: '/active-workout', routes: [
      GoRoute(
          path: '/active-workout',
          builder: (_, __) => const ActiveWorkoutScreen()),
      for (final p in ['/home', '/train', '/workouts'])
        GoRoute(path: p, builder: (_, __) => Text('at $p')),
    ]);
    addTearDown(router.dispose);
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp.router(
            theme: theme,
            builder: (ctx, child) => MediaQuery(
                data: MediaQuery.of(ctx).copyWith(textScaler: scaler),
                child: child!),
            routerConfig: router)));
    await settle(t);
    expect(find.text(_welcome), findsOneWidget,
        reason: 'premise: the warm-up dialog is up');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder dialog() => find.byType(Dialog);
  Finder exit() => find.ancestor(
      of: find.textContaining('Warmed Up'),
      matching: find.byType(ElevatedButton));
  Finder label() => find.textContaining('Warmed Up');
  Rect dialogRect(WidgetTester t) => t.getRect(
      find.descendant(of: dialog(), matching: find.byType(Material)).first);

  /// Whether a pointer at [p] reaches [target]'s render object.
  bool reaches(WidgetTester t, Offset p, Finder target) {
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(result, p, t.view.viewId);
    final box = t.renderObject(target);
    return result.path.any((e) => identical(e.target, box));
  }

  /// A member scrolls to it with a finger: drags, which the dialog's scroll
  /// physics govern (ensureVisible would jump there even where no finger
  /// can). On base there is nothing in the dialog to scroll.
  Future<void> dragIntoView(WidgetTester t, Finder target) async {
    final scrollable =
        find.descendant(of: dialog(), matching: find.byType(Scrollable));
    if (scrollable.evaluate().isEmpty) return;
    bool whole() {
      final d = dialogRect(t), b = t.getRect(target);
      return b.top >= d.top - 0.5 &&
          b.bottom <= d.bottom + 0.5 &&
          reaches(t, b.center, target);
    }

    for (var i = 0; i < 30 && !whole(); i++) {
      await t.drag(scrollable.first, const Offset(0, -80));
      await t.pump(const Duration(milliseconds: 300));
    }
  }

  bool labelCut(WidgetTester t) {
    for (final e in find
        .descendant(of: label(), matching: find.byType(RichText))
        .evaluate()) {
      final p = e.renderObject! as RenderParagraph;
      if (p.getMaxIntrinsicHeight(p.size.width + 0.5) - p.size.height > 0.5) {
        return true;
      }
    }
    return false;
  }

  for (final font in ['test font', 'Roboto']) {
    for (final (w, h) in _phones) {
      for (final (name, scaler) in _scalers) {
        testWidgets(
            '${w.toInt()}×${h.toInt()} · $name · $font: the way out is in the '
            'dialog, a tap reaches it, nothing overflows', (t) async {
          final seen = recordOverflows();
          await open(t,
              w: w,
              h: h,
              scaler: scaler,
              theme: font == 'Roboto' ? ThemeData(fontFamily: _family) : null);
          final over = overflowsIn(t, seen, dialog());
          // A member scrolls to it if it is below the fold.
          await dragIntoView(t, exit());
          await t.pump();
          final d = dialogRect(t);
          final b = t.getRect(exit());
          final screen = Offset.zero & Size(w, h);
          final inside = b.top >= d.top - 0.5 &&
              b.bottom <= d.bottom + 0.5 &&
              b.left >= d.left - 0.5 &&
              b.right <= d.right + 0.5 &&
              screen.contains(b.center);
          final hit = reaches(t, b.center, exit());
          final cut = labelCut(t);
          // ignore: avoid_print
          print('M24-I4-PROBE warmup ${w.toInt()}x${h.toInt()} $name $font: '
              'overflows=${over.length} dialog=${_r(d)} button=${_r(b)} '
              'inside=$inside reachable=$hit labelCut=$cut');
          expect(over, isEmpty,
              reason: 'THE defect: the dialog\'s content overflowed');
          expect(inside, isTrue,
              reason: 'THE defect: the only way out is outside the dialog');
          expect(hit, isTrue, reason: 'THE defect: a tap does not reach it');
          expect(cut, isFalse, reason: 'its label is cut off by its box');
          await t.tap(exit());
          await settle(t);
          expect(find.text(_welcome), findsNothing,
              reason: 'the tap dismisses the dialog');
          expect(
              server
                  .writes(to: 'workout_sessions')
                  .where((a) => a.body.contains('warmup_acknowledged_at')),
              hasLength(1),
              reason: 'and the answer is recorded');
          await close(t);
        });
      }
    }
  }

  // ── 1x: nothing moved ─────────────────────────────────────────────────────
  // The base geometry (relative to the dialog), measured on base in Roboto:
  // cplus-run/mission24/impl/I4_X1/logs/EA-I4-01_before.log,
  // `M24-I4-GEOM`. On 390 dp everything fits and NOTHING may move. On 375 dp
  // the base label is 4.8 dp wider than the button's content box in Roboto
  // (175.8 + the 20 dp icon + 8 > 199: a RenderFlex overflow, the label cut):
  // there only the label and its icon may move — the label wraps inside the
  // same 50 dp button — and nothing else.
  Map<String, String> geometry(WidgetTester t) {
    final d = dialogRect(t);
    String rel(Finder f) => _r(t.getRect(f).shift(-d.topLeft));
    return {
      'dialog': '${d.width.toStringAsFixed(1)}×${d.height.toStringAsFixed(1)}',
      'icon': rel(find.byIcon(Icons.local_fire_department_rounded)),
      'title': rel(find.text(_welcome)),
      'body': rel(find.textContaining('Before you load up')),
      'button': rel(exit()),
      'check': rel(find.byIcon(Icons.check_circle_outline_rounded)),
      'label': rel(label()),
    };
  }

  final themes = <String, ThemeData Function()>{
    'default theme · Roboto': () => ThemeData(fontFamily: _family),
    'TwelveCircleTheme · Roboto': () => TwelveCircleTheme.theme,
  };
  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final (w, h) in _phones.skip(1)) {
      final fits = w == 390;
      testWidgets(
          'control: at 1x on ${w.toInt()} dp ($themeName) the dialog is laid '
          'out as before${fits ? '' : ', but for the label, which no longer '
              'overflows'}', (t) async {
        final seen = recordOverflows();
        await open(t, w: w, h: h, scaler: TextScaler.noScaling, theme: theme());
        final got = geometry(t);
        final families = {
          for (final e in find
              .descendant(of: dialog(), matching: find.byType(RichText))
              .evaluate())
            (e.renderObject! as RenderParagraph).text.style?.fontFamily
        };
        final over = overflowsIn(t, seen, dialog());
        // ignore: avoid_print
        print('M24-I4-GEOM warmup ${w.toInt()} $themeName: $got '
            'families=$families overflows=${over.length}');
        expect(families.difference({'MaterialIcons', ..._families}), isEmpty,
            reason: 'premise: measured in Roboto, not the test font');
        final base = _base['${w.toInt()} $themeName']!;
        for (final part in base.keys) {
          if (!fits && (part == 'label' || part == 'check')) continue;
          expect(got[part], base[part], reason: '$part must not move at 1x');
        }
        expect(t.getSize(exit()).height, 50, reason: 'the button is 50 dp');
        if (fits) expectWholeOnOneLine(t, label());
        expect(over, isEmpty);
        expectTextNotClipped(t, label());
        await close(t);
      });
    }
  }
}

/// The base geometry at 1x (logs/EA-I4-01_before.log, M24-I4-GEOM).
const _base = <String, Map<String, String>>{
  '375 default theme · Roboto': {
    'dialog': '295.0×406.0',
    'icon': '(111.5,24.0 72.0×72.0)',
    'title': '(24.0,114.0 247.0×58.0)',
    'body': '(24.0,184.0 247.0×126.0)',
    'button': '(24.0,332.0 247.0×50.0)',
    'check': '(48.0,347.0 20.0×20.0)',
    'label': '(76.0,346.5 175.8×21.0)',
  },
  '390 default theme · Roboto': {
    'dialog': '310.0×406.0',
    'icon': '(119.0,24.0 72.0×72.0)',
    'title': '(24.0,114.0 262.0×58.0)',
    'body': '(24.0,184.0 262.0×126.0)',
    'button': '(24.0,332.0 262.0×50.0)',
    'check': '(53.1,347.0 20.0×20.0)',
    'label': '(81.1,346.5 175.8×21.0)',
  },
  '375 TwelveCircleTheme · Roboto': {
    'dialog': '295.0×406.0',
    'icon': '(111.5,24.0 72.0×72.0)',
    'title': '(24.0,114.0 247.0×58.0)',
    'body': '(24.0,184.0 247.0×126.0)',
    'button': '(24.0,332.0 247.0×50.0)',
    'check': '(48.0,347.0 20.0×20.0)',
    'label': '(76.0,348.0 173.4×18.0)',
  },
  '390 TwelveCircleTheme · Roboto': {
    'dialog': '310.0×406.0',
    'icon': '(119.0,24.0 72.0×72.0)',
    'title': '(24.0,114.0 262.0×58.0)',
    'body': '(24.0,184.0 262.0×126.0)',
    'button': '(24.0,332.0 262.0×50.0)',
    'check': '(54.3,347.0 20.0×20.0)',
    'label': '(82.3,348.0 173.4×18.0)',
  },
};
