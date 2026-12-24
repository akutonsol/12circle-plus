import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_hub.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show todayScoreProvider, weekScoresProvider;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';

// Mission 24 · Item 4 · batch X1 · EA-I4-02 (REVIEW_I4_ERRORS_A11Y I4-02):
// the "Weekly Check-In Complete!" dialog keeps its only way out reachable at
// large text.
//
// The dialog cannot be dismissed (barrierDismissible: false) and was a plain
// Column: the 80 dp mood circle, the title, the subtitle, the "Your coach has
// been notified…" box (when the coach was told) and Back to Home. At large
// text its content was taller than the screen, the Column overflowed, and
// Back to Home was clipped out of it: the check-in is saved, but an iOS
// member is stuck on it. The content now scrolls, as EA-I4-01's warm-up and
// the admin dialogs (I3_C). Back to Home already wraps and grows (UX-13).
// Nothing changes at normal text: the 1x controls pin the base geometry on
// 375 and 390 dp.
//
// THE PROBE is EA-I4-01's (sizes, linear and AOSP non-linear scales, the test
// font and Roboto), on the tallest variant: the coach-notified box shown
// (stress 5 of 5, one active coach). Each cell prints `M24-I4-PROBE`, then
// asserts: Back to Home lies inside the dialog, a tap reaches it and lands
// on Home, and nothing in the dialog overflows.
//
// Harness: daily_checkin_navigation_test's (the real screen in a ShellRoute,
// a seeded session, a fake PostgREST), whose server also answers one active
// coach for the member. MOCKED.
// HOW TO SEE IT FAIL: daily_checkin_screen.dart from
// cplus-run/mission24/impl/I4_X1/before/.

const _uid = '00000000-0000-4000-8000-00000000c42d';
const _done = 'Weekly Check-In Complete!';
const _notified = 'Your coach has been notified about your levels.';
const _family = 'M24I4Roboto';
const _families = [
  _family,
  'SchibstedGrotesk_regular',
  'SchibstedGrotesk_500',
];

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

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _uid,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

/// No check-in this week; exactly one active coach (so the save names one,
/// and the coach-notified box is shown).
class _Backend extends http.BaseClient {
  int checkinWrites = 0;

  http.StreamedResponse _reply(
          http.BaseRequest request, int status, Object body) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        request: request,
        headers: {'content-type': 'application/json'},
      );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/weekly_checkins') && request.method == 'POST') {
      checkinWrites++;
      return _reply(request, 201, []);
    }
    if (path.endsWith('/coach_client_relationships') &&
        request.method == 'GET') {
      return _reply(request, 200, [
        {'coach_id': '00000000-0000-4000-8000-0000000c0ac4'},
      ]);
    }
    return _reply(request, 200, []);
  }
}

/// AOSP's font scaling tables, as EA-I4-01's probe (and
/// m24_i3_c3r4_availability_list_clears_add_slot_test.dart) has them.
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

late _Backend _backend;

void main() {
  setUpAll(() async {
    GoogleFonts.config.allowRuntimeFetching = false;
    final dir = _sdkFonts();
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
    _backend = _Backend();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _backend,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() => _backend.checkinWrites = 0);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The form at [w]×[h] under [scaler]; stress 5 of 5; submitted: the
  /// success dialog up, with the coach-notified box.
  Future<void> openDone(WidgetTester t,
      {required double w,
      required double h,
      required TextScaler scaler,
      required List<String> seen,
      ThemeData? theme}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = Size(w, h);
    addTearDown(t.view.reset);
    final router = GoRouter(
      initialLocation: '/daily-checkin',
      routes: [
        ShellRoute(
          builder: (_, __, child) => Scaffold(body: child),
          routes: [
            GoRoute(path: '/home', builder: (_, __) => const Text('HOME PAGE')),
            GoRoute(
                path: '/checkins', builder: (_, __) => const Text('HUB PAGE')),
            GoRoute(
                path: '/daily-checkin',
                builder: (_, __) => const DailyCheckinScreen()),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    final container = ProviderContainer(overrides: [
      assignedCoachProvider.overrideWith((ref) async => null),
      checkinHistoryProvider
          .overrideWith((ref) async => const <WeeklyCheckin>[]),
      todayScoreProvider.overrideWith((ref) async => const <String, dynamic>{}),
      weekScoresProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
      myScoreProvider.overrideWith((ref) async => null),
      recentScoreEventsProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
    ]);
    addTearDown(container.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        theme: theme,
        builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(textScaler: scaler),
            child: child!),
        routerConfig: router,
      ),
    ));
    await settle(t);
    final stress = find.bySemanticsLabel('Stress Level 5 of 5');
    await t.ensureVisible(stress);
    await settle(t);
    await t.tap(stress);
    await settle(t);
    final submit = find.text(checkinSubmitLabel(const AsyncData(null)));
    await t.ensureVisible(submit);
    await settle(t);
    // Only what is laid out from here on is the dialog's to answer for. The
    // form's own "Your coach will be notified" row (_CoachNotice, no Expanded)
    // overflows at large text before the dialog exists, and the form is gone
    // once the week is saved, so overflowsIn cannot place it and would count
    // it here. It is not this item's (reported, X1 notes.md).
    seen.clear();
    await t.tap(submit);
    await settle(t);
    expect(_backend.checkinWrites, 1, reason: 'premise: the week was saved');
    expect(find.text(_done), findsOneWidget, reason: 'premise: the dialog');
    expect(find.text(_notified), findsOneWidget,
        reason: 'premise: the tallest variant, the coach-notified box shown');
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder dialog() => find.byType(Dialog);
  // The dialog's own: the page under it shows its "Already Checked In!" state
  // now, with a Back to Home of its own.
  Finder label() =>
      find.descendant(of: dialog(), matching: find.text('Back to Home'));
  Finder exit() => find.ancestor(
      of: label(),
      matching: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_GradientBtn'));
  Rect dialogRect(WidgetTester t) => t.getRect(
      find.descendant(of: dialog(), matching: find.byType(Material)).first);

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
            '${w.toInt()}×${h.toInt()} · $name · $font: Back to Home is in '
            'the dialog, a tap reaches it, nothing overflows', (t) async {
          final handle = t.ensureSemantics();
          final seen = recordOverflows();
          await openDone(t,
              w: w,
              h: h,
              scaler: scaler,
              seen: seen,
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
          print('M24-I4-PROBE checkin ${w.toInt()}x${h.toInt()} $name $font: '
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
          expect(find.text(_done), findsNothing,
              reason: 'the tap closes the dialog');
          expect(find.text('HOME PAGE'), findsOneWidget,
              reason: 'and lands on Home');
          handle.dispose();
          await close(t);
        });
      }
    }
  }

  // ── 1x: nothing moved ─────────────────────────────────────────────────────
  // The base geometry (relative to the dialog), measured on base in Roboto:
  // logs/EA-I4-02_before.log, `M24-I4-GEOM`.
  Map<String, String> geometry(WidgetTester t) {
    final d = dialogRect(t);
    String rel(Finder f) => _r(t.getRect(f).shift(-d.topLeft));
    return {
      'dialog': '${d.width.toStringAsFixed(1)}×${d.height.toStringAsFixed(1)}',
      'title': rel(find.text(_done)),
      'subtitle': rel(find.text('Great job staying consistent this week!')),
      'notified': rel(find.text(_notified)),
      'button': rel(exit()),
      'label': rel(label()),
    };
  }

  final themes = <String, ThemeData Function()>{
    'default theme · Roboto': () => ThemeData(fontFamily: _family),
    'TwelveCircleTheme · Roboto': () => TwelveCircleTheme.theme,
  };
  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final (w, h) in _phones.skip(1)) {
      testWidgets(
          'control: at 1x on ${w.toInt()} dp ($themeName) the dialog is laid '
          'out exactly as before', (t) async {
        final handle = t.ensureSemantics();
        final seen = recordOverflows();
        await openDone(t,
            w: w,
            h: h,
            scaler: TextScaler.noScaling,
            seen: seen,
            theme: theme());
        final got = geometry(t);
        final families = {
          for (final e in find
              .descendant(of: dialog(), matching: find.byType(RichText))
              .evaluate())
            (e.renderObject! as RenderParagraph).text.style?.fontFamily
        };
        final over = overflowsIn(t, seen, dialog());
        // ignore: avoid_print
        print('M24-I4-GEOM checkin ${w.toInt()} $themeName: $got '
            'families=$families overflows=${over.length}');
        expect(
            families.difference({null, 'MaterialIcons', ..._families}), isEmpty,
            reason: 'premise: measured in Roboto, not the test font');
        expect(got, _base['${w.toInt()} $themeName'],
            reason: 'the 1x layout must not change');
        expect(over, isEmpty);
        handle.dispose();
        await close(t);
      });
    }
  }
}

/// The base geometry at 1x (logs/EA-I4-02_before.log, M24-I4-GEOM).
const _base = <String, Map<String, String>>{
  '375 default theme · Roboto': {
    'dialog': '295.0×395.0',
    'title': '(28.0,128.0 239.0×58.0)',
    'subtitle': '(31.5,194.0 231.9×19.0)',
    'notified': '(65.0,242.0 189.0×32.0)',
    'button': '(28.0,311.0 239.0×56.0)',
    'label': '(109.6,327.5 103.8×23.0)',
  },
  '390 default theme · Roboto': {
    'dialog': '310.0×395.0',
    'title': '(28.0,128.0 254.0×58.0)',
    'subtitle': '(39.0,194.0 231.9×19.0)',
    'notified': '(65.0,242.0 204.0×32.0)',
    'button': '(28.0,311.0 254.0×56.0)',
    'label': '(117.1,327.5 103.8×23.0)',
  },
  '375 TwelveCircleTheme · Roboto': {
    'dialog': '295.0×395.0',
    'title': '(28.0,128.0 239.0×58.0)',
    'subtitle': '(31.5,194.0 231.9×19.0)',
    'notified': '(65.0,242.0 189.0×32.0)',
    'button': '(28.0,311.0 239.0×56.0)',
    'label': '(109.6,327.5 103.8×23.0)',
  },
  '390 TwelveCircleTheme · Roboto': {
    'dialog': '310.0×395.0',
    'title': '(28.0,128.0 254.0×58.0)',
    'subtitle': '(39.0,194.0 231.9×19.0)',
    'notified': '(65.0,242.0 204.0×32.0)',
    'button': '(28.0,311.0 254.0×56.0)',
    'label': '(117.1,327.5 103.8×23.0)',
  },
};
