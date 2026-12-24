import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_people_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_tokens.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

// Mission 24 · batch C2 · C-1 (REVIEW_I3_C): the shared AdminSearchBox is
// exactly 44 px at 1x, on Ecosystem and on People, under the default
// MaterialApp theme AND the app's own TwelveCircleTheme.theme (main.dart).
//
// M17-ENG5 (batch I3_C) replaced the base `SizedBox(height: 44)` with a
// `ConstrainedBox(minHeight: 44)` so the box can grow at large text. But the
// field's prefix icon gets a 48×48 minimum (input_decorator.dart, Flutter
// 3.44.4) and the Helix theme pads 16 px top and bottom, so its NATURAL 1x
// height is over 44: at normal text size the box grew. That broke the
// UX-49/50 condition that made the change decision-free ("at 1x nothing
// changes size"). These pins fail on that, and print the geometry
// (`M24-C2-PROBE`) so before/after can be compared line by line.
//
// Harness: the real screens, every provider they read overridden with an
// answer that needs no network. MOCKED.
//
// Mission 24 · batch C3 (REVIEW_I3_C2):
// - C2-R3: the 1x pins also hold the text's top and the icon's rect, so a
//   change that moves the field's content at 1x (as the rejected variant A
//   did, by 2 px in the app theme) fails. The 12 px input-box height in the
//   app theme is NOT pinned: that is M24-NF-C2-1, still open.
// - C2-R4: at 2x and 3x the controls check that the input box is at least
//   one line tall. "The text is inside the box" could not fail: the decorator
//   places its input inside itself under any constraint.
// - C2-R1: the same checks under a NON-LINEAR text scaler (Android 14+), see
//   [_NonLinearScaler].

final _ecosystem = <Override>[
  currentUserProvider.overrideWithValue(null),
  adminCommunityOverviewProvider.overrideWith((_) async => null),
  adminEventsOverviewProvider.overrideWith((_) async => null),
  adminTrainingOverviewProvider.overrideWith((_) async => null),
  adminRevenueOverviewProvider.overrideWith((_) async => null),
  adminWearableConnectionsProvider.overrideWith((_) async => null),
  adminOpenReportsProvider.overrideWith((_) async => null),
  adminCanModerateProvider.overrideWith((_) async => false),
  adminCanCreateEventsProvider.overrideWith((_) async => false),
  adminEventDirectoryProvider.overrideWith((_) async => null),
  adminCanUpdateEventsProvider.overrideWith((_) async => false),
];

final _people = <Override>[
  currentUserProvider.overrideWithValue(null),
  adminUserOverviewProvider.overrideWith((_) async => null),
  adminUserDirectoryProvider.overrideWith((_) async => null),
  adminCanUpdateUsersProvider.overrideWith((_) async => false),
];

/// C2-R1 · a model of Android 14+'s NON-LINEAR font scaling.
///
/// In production the app's scaler is `SystemTextScaler`, whose `scale(f)` is
/// `PlatformDispatcher.scaleFontSize(f)` (flutter/lib/src/widgets/
/// media_query.dart:2414). Once the platform has sent a configuration id
/// (Android 14+), `scaleFontSize` no longer multiplies: it looks each integer
/// size up in the platform's own table and interpolates between integers
/// (`_scaleAndMemoize` → `_getScaledFontSize`, bin/cache/pkg/sky_engine/lib/
/// ui/platform_dispatcher.dart:1526-1575, Flutter SDK at ~/development/
/// flutter). Android's tables scale small sizes by about the full factor and
/// large sizes by much less: by the reviewer's reading of AOSP's 200% table,
/// 13.5 → about 25.5 but 44 → only about 50. The test dispatcher is linear
/// (flutter_test/lib/src/window.dart:355), so tests that set
/// `textScaleFactorTestValue` cannot see this.
///
/// THE MODEL (a model, not AOSP's table, which is not in the SDK): sizes up to
/// 14 scale by the full [factor]; each unit above 14 adds only 0.5. So at 2x
/// the field's 13.5 → 27 while 44 → 43, and at 3x 13.5 → 40.5 while 44 → 57.
/// What matters is the shape the platform has — a 44 "font size" grows far
/// less than the field's own text. 3x is not an Android setting; it is here to
/// show the box follows its text at any factor.
class _NonLinearScaler extends TextScaler {
  const _NonLinearScaler(this.factor);
  final double factor;

  @override
  double scale(double fontSize) =>
      fontSize <= 14 ? fontSize * factor : 14 * factor + (fontSize - 14) * 0.5;

  @override
  double get textScaleFactor => factor;

  @override
  bool operator ==(Object other) =>
      other is _NonLinearScaler && other.factor == factor;

  @override
  int get hashCode => Object.hash(_NonLinearScaler, factor);
}

Future<void> _open(WidgetTester t, Widget screen, List<Override> o,
    ThemeData? theme, double scale,
    {TextScaler? scaler}) async {
  // 390 dp wide; tall (as the fit tests), so the lazily built list builds the
  // search box even at 3x.
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(390, 40000);
  t.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
  await t.pumpWidget(ProviderScope(
      overrides: o,
      child: MaterialApp(
          theme: theme,
          // C2-R1: [scaler] replaces the view's linear one for the whole app.
          builder: scaler == null
              ? null
              : (ctx, child) => MediaQuery(
                  data: MediaQuery.of(ctx).copyWith(textScaler: scaler),
                  child: child!),
          home: screen)));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
}

String _rel(Rect r, Offset o) => '(${(r.left - o.dx).toStringAsFixed(2)}, '
    '${(r.top - o.dy).toStringAsFixed(2)}, '
    '${r.width.toStringAsFixed(2)}×${r.height.toStringAsFixed(2)})';

/// The search field's size, plus where its icon and its text sit inside it.
String _geometry(WidgetTester t, Finder field) {
  final f = t.getRect(field);
  final icon = t
      .getRect(find.descendant(of: field, matching: find.byIcon(Icons.search)));
  final text = t
      .getRect(find.descendant(of: field, matching: find.byType(EditableText)));
  return 'field=${f.width.toStringAsFixed(2)}×${f.height.toStringAsFixed(2)} '
      'icon=${_rel(icon, f.topLeft)} text=${_rel(text, f.topLeft)} '
      'line=${_editable(t, field).preferredLineHeight.toStringAsFixed(2)}';
}

RenderEditable _editable(WidgetTester t, Finder field) => t
    .state<EditableTextState>(
        find.descendant(of: field, matching: find.byType(EditableText)))
    .renderEditable;

/// C2-R4: the input box is at least one line of its own text tall (1 px
/// tolerance). A box held below that cuts the line once the query is wider
/// than the field (`RenderEditable` then clips to itself).
void _expectWholeLine(WidgetTester t, Finder field, String where) {
  final e = _editable(t, field);
  expect(e.size.height, greaterThanOrEqualTo(e.preferredLineHeight - 1),
      reason: '$where: the input box must be at least one line '
          '(${e.preferredLineHeight.toStringAsFixed(2)} px) tall; a shorter '
          'box cuts the query (the M17-ENG5 clip)');
}

void main() {
  setUpAll(() => GoogleFonts.config.allowRuntimeFetching = false);

  final themes = <String, ThemeData? Function()>{
    'default MaterialApp theme': () => null,
    'TwelveCircleTheme.theme': () => TwelveCircleTheme.theme,
  };
  // C2-R3: where the text sits in the field at 1x, per theme (base, measured
  // on the I3_C before chrome: logs/C-1_probe_with_I3C_before_chrome.log).
  const textTopAt1x = <String, double>{
    'default MaterialApp theme': 4.0,
    'TwelveCircleTheme.theme': 10.0,
  };
  final screens = <String, (Widget, List<Override>, String)>{
    'Ecosystem': (const AdminEcosystemScreen(), _ecosystem, 'Search events'),
    'People': (const AdminPeopleScreen(), _people, 'Search name or email'),
  };

  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final MapEntry(key: name, value: (screen, o, hint))
        in screens.entries) {
      testWidgets(
          '$name · $themeName: the search box is exactly 44 px at 1x '
          '(its base height)', (t) async {
        await _open(t, screen, o, theme(), 1.0);
        final field = find.byType(TextField);
        expect(field, findsOneWidget, reason: 'premise: one search box');
        expect(t.widget<TextField>(field).decoration?.hintText, hint,
            reason: 'premise: the $name search box');
        // ignore: avoid_print
        print('M24-C2-PROBE $name · $themeName · 1.0x · '
            '${_geometry(t, field)}');
        expect(t.getSize(field).height, AdminDims.sizeControl,
            reason: 'THE defect (C-1): at normal text size the box must stay '
                'the 44 px it was (RESPONSIVE.md); the min-height may only '
                'let it GROW at large text');
        // C2-R3: nothing inside the field moves at 1x either (UX-49/50).
        final f = t.getRect(field);
        final icon = t.getRect(
            find.descendant(of: field, matching: find.byIcon(Icons.search)));
        final text = t.getRect(
            find.descendant(of: field, matching: find.byType(EditableText)));
        expect(text.top - f.top, moreOrLessEquals(textTopAt1x[themeName]!),
            reason: 'C2-R3: the text sits where it did at 1x (base)');
        expect([
          icon.left - f.left,
          icon.top - f.top,
          icon.width,
          icon.height
        ], [
          moreOrLessEquals(0.0),
          moreOrLessEquals(0.0),
          moreOrLessEquals(48.0),
          moreOrLessEquals(AdminDims.sizeControl),
        ],
            reason: 'C2-R3: the icon box is where, and the size, it was at 1x '
                '(base: 0, 0, 48×44)');
      });
    }
  }

  // M24 · C3: below 1x (Android's 85% "Small") the box stays the base 44 in
  // both themes — the cap never drops under the 44 px minimum. A cap that did
  // would ask for min 44 > max, which is not a valid layout.
  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final MapEntry(key: name, value: (screen, o, _)) in screens.entries) {
      testWidgets('$name · $themeName: at 0.85x the box is still 44 px',
          (t) async {
        await _open(t, screen, o, theme(), 0.85);
        final field = find.byType(TextField);
        expect(field, findsOneWidget, reason: 'premise: one search box');
        expect(t.takeException(), isNull,
            reason: 'the box lays out at small text');
        expect(t.getSize(field).height, AdminDims.sizeControl,
            reason: 'at small text the box is the base 44 px');
      });
    }
  }

  // Control: the reason the box became a min-height at all still holds — at
  // large text it grows rather than cutting its text off (M17-ENG5; the fit
  // harness checks for clipping at 1.3–3x on Ecosystem).
  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final MapEntry(key: name, value: (screen, o, _)) in screens.entries) {
      for (final scale in const [1.3, 2.0, 3.0]) {
        testWidgets('$name · $themeName: at ${scale}x the box grows past 44 px',
            (t) async {
          await _open(t, screen, o, theme(), scale);
          final field = find.byType(TextField);
          expect(field, findsOneWidget, reason: 'premise: one search box');
          // ignore: avoid_print
          print('M24-C2-PROBE $name · $themeName · ${scale}x · '
              '${_geometry(t, field)}');
          expect(t.getSize(field).height, greaterThan(AdminDims.sizeControl),
              reason: 'control: the text needs more than 44 px at ${scale}x');
          if (scale >= 2.0) {
            // C2-R4: replaces "the text is inside the box", which could not
            // fail.
            _expectWholeLine(t, field, '${scale}x (linear)');
          } else {
            // 1.3x: the app theme is 0.8 px short of a line here (25.2 for
            // 26). The 1 px-tolerant line check would pass, by only 0.2 px,
            // inside M24-NF-C2-1's open range (1.0x to about 1.33x); so it is
            // not asserted here (it would bless that shortfall), and only the
            // old check stays.
            final text = t.getRect(find.descendant(
                of: field, matching: find.byType(EditableText)));
            final box = t.getRect(field);
            expect(text.top, greaterThanOrEqualTo(box.top),
                reason: 'control: the text is inside the box');
            expect(text.bottom, lessThanOrEqualTo(box.bottom),
                reason: 'control: the text is inside the box');
          }
        });
      }
    }
  }

  // C2-R1: the same at 2x and 3x under a NON-LINEAR scaler (Android 14+). The
  // cap was `scale(44)`, which there grows far less than the text (43 at 2x,
  // 57 at 3x in the model), so the input box was squeezed below one line.
  for (final MapEntry(key: themeName, value: theme) in themes.entries) {
    for (final MapEntry(key: name, value: (screen, o, _)) in screens.entries) {
      for (final factor in const [2.0, 3.0]) {
        testWidgets(
            '$name · $themeName: at ${factor}x NON-LINEAR (Android 14+) the '
            'input box is still one whole line', (t) async {
          await _open(t, screen, o, theme(), 1.0,
              scaler: _NonLinearScaler(factor));
          final field = find.byType(TextField);
          expect(field, findsOneWidget, reason: 'premise: one search box');
          final scaler = MediaQuery.textScalerOf(t.element(field));
          expect(scaler.scale(AdminDims.typeSmallSize),
              AdminDims.typeSmallSize * factor,
              reason:
                  'premise: the text of the field gets the full ${factor}x');
          expect(scaler.scale(AdminDims.sizeControl),
              lessThan(AdminDims.sizeControl * factor * 0.75),
              reason: 'premise: 44 as a "font size" grows far less');
          // ignore: avoid_print
          print('M24-C3-PROBE $name · $themeName · ${factor}x non-linear · '
              '${_geometry(t, field)}');
          _expectWholeLine(t, field, '${factor}x (non-linear)');
        });
      }
    }
  }
}
