import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 25 · W8 · T3 · REVIEW_I3_JR2 F-3 (Mission Item 4.1; M24
// _backlog_add #33): the bottom bar's look, read from the widget and render
// trees instead of pixels.
//
// M24 I3_JR2 dropped the bar's pixel hash (measured on macOS arm64 only; CI
// runs on ubuntu x86_64, where anti-aliasing, the decoded logo and glyphs are
// not byte-stable) and pinned layout and the static decorations instead
// (m24_i3_m18l3_coach_fab_top_taps_test.dart). What the hash had covered and
// nothing pinned since: each item's icon and label colour, the FAB's logo
// image, the arc painter, the pulse rings' decoration, and the animation
// timing. Mission 24 logged a pulse/spin timing mutant that survived
// (mut_JR8_pulse_spin_timing). This file pins those again, platform-neutrally:
// NO pixels, NO golden, NO hash. Every value below is read from a widget, a
// render object, an AnimationController, or the canvas calls the painter
// makes (flutter_test's `paints` matcher records calls; it rasterises
// nothing).
//
// One thing the canvas calls cannot show: the arc's SweepGradient colours.
// They live in a dart:ui Shader, which has no getters on any platform. They
// are pinned by reading `_FabArcPainter`'s source (the last test), and that
// pin is labelled as a source pin.
//
// Alpha: no alpha here is theme-derived. The items' inactive alpha is a
// constant (0.5); the rings' border alpha is animated (an opacity tween), so
// it is pinned against the tween at the controller's own value, and its RGB
// exactly.
//
// Harness: the real app root, router and screens on the fake server
// (support/account_app.dart), as m24_i3_m18l3_coach_fab_top_taps_test.dart and
// m18_a11y_names_and_roles_test.dart. MOCKED. lib/core/router/app_shell.dart
// is not changed by this file.

final _server = AccountServer();
final _realtime = FakeRealtime();

/// The shell's bottom bar (a private widget: found by its type's name).
final _bar = find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_PersistentNav',
    description: 'the bottom bar');

/// The FAB's 72 x 72 drawn box (inside the 14 dp lift).
final _fabBox = find.descendant(
    of: _bar,
    matching: find.byWidgetPredicate(
        (w) => w is SizedBox && w.width == 72 && w.height == 72,
        description: 'the FAB box'));

/// app_shell.dart's palette (`_primary`, `_onSurfV`), as it declares them.
const _primary = Color(0xFFDDB7FF);
const _onSurfV = Color(0xFFCFC2D6);
final _inactive = _onSurfV.withValues(alpha: 0.5);

/// One nav item (a private widget: found by its type's name) by its label.
Finder _item(String label) => find.ancestor(
    of: find.descendant(of: _bar, matching: find.text(label)),
    matching: find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_NavItem',
        description: 'a nav item'));

/// The FAB's three AnimatedBuilders, in paint order: pulse ring 1, pulse
/// ring 2, the spinning arc.
List<AnimatedBuilder> _layers(WidgetTester t) {
  final out = t
      .widgetList<AnimatedBuilder>(
          find.descendant(of: _fabBox, matching: find.byType(AnimatedBuilder)))
      .toList();
  expect(out, hasLength(3), reason: 'premise: two pulse rings and the arc');
  return out;
}

AnimationController _controller(AnimatedBuilder b) =>
    b.animation as AnimationController;

/// The Transform an AnimatedBuilder builds (its direct child).
Transform _transformOf(WidgetTester t, AnimatedBuilder b) => t
    .widgetList<Transform>(
        find.descendant(of: find.byWidget(b), matching: find.byType(Transform)))
    .first;

/// The decoration of the ring an AnimatedBuilder builds.
BoxDecoration _ringOf(WidgetTester t, AnimatedBuilder b) {
  final boxes = t
      .renderObjectList<RenderDecoratedBox>(find.descendant(
          of: find.byWidget(b), matching: find.byType(DecoratedBox)))
      .toList();
  expect(boxes, hasLength(1), reason: 'premise: one ring per layer');
  return boxes.single.decoration as BoxDecoration;
}

/// The angle (0 to 2 pi) of a rotation-about-z matrix.
double _angleOf(Matrix4 m) {
  final a = math.atan2(m.entry(1, 0), m.entry(0, 0));
  return a < 0 ? a + 2 * math.pi : a;
}

/// How far apart two controller values (fractions of a period) are, the short
/// way round the period.
double _turn(double a, double b) {
  final d = (a - b).abs() % 1.0;
  return math.min(d, 1.0 - d);
}

/// Pumps until [c] (a repeating controller) is about to wrap, so the next
/// pump starts from 0: the remaining part of its period, in microseconds.
Future<void> _toWrap(WidgetTester t, AnimationController c) async {
  final rest = (1.0 - c.value) * c.duration!.inMicroseconds;
  await t.pump(Duration(microseconds: rest.round()));
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) => Completer<Object?>().future);
    await initAccountSupabase(_server, _realtime, MemoryStore());
  });

  setUp(() {
    _server.reset();
    setFailureSink((_) {});
    addTearDown(resetFailureSink);
    Map<String, Object?> profile(String id, String name, String role) => {
          'id': id,
          'role': role,
          'onboarding_complete': true,
          'first_name': name,
          'last_name': 'L',
          'coaching_mode': 'coach_guided',
          'created_at': '2026-01-02T10:00:00Z',
        };
    _server.rows['user_profiles:$acctA'] = [profile(acctA, 'Alba', 'client')];
    _server.rows['user_profiles:$acctB'] = [profile(acctB, 'Bruno', 'coach')];
  });

  Future<void> open(WidgetTester t, String who, String at) async {
    await mountApp(t, as: who);
    t.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    appRouter(t).go(at);
    await settleApp(t, 20);
    expect(appPath(t), at, reason: 'premise: on $at');
  }

  /// [label]'s icon and its label: the icon, colour and size, and the
  /// label's colour, size and weight.
  void expectItem(WidgetTester t, String label, IconData icon, bool active) {
    final item = _item(label);
    expect(item, findsOneWidget, reason: 'premise: one item "$label"');
    final icons = t.widgetList<Icon>(
        find.descendant(of: item, matching: find.byType(Icon)));
    expect(icons, hasLength(1), reason: 'premise: one icon in "$label"');
    final want = active ? _primary : _inactive;
    final state = active ? 'active: _primary' : 'inactive: _onSurfV at 0.5';
    expect(icons.single.icon, icon, reason: '"$label": its icon');
    expect(icons.single.size, 22, reason: '"$label": its icon size');
    expect(icons.single.color, want, reason: '"$label" icon colour ($state)');
    final text =
        t.widget<Text>(find.descendant(of: item, matching: find.text(label)));
    expect(text.style?.color, want, reason: '"$label" label colour ($state)');
    expect(text.style?.color?.a, closeTo(active ? 1.0 : 0.5, 1e-9),
        reason: '"$label" label alpha');
    expect(text.style?.fontSize, 10, reason: '"$label" label size');
    expect(text.style?.fontWeight, FontWeight.w600,
        reason: '"$label" label weight');
  }

  testWidgets(
      'the coach bar: each item\'s icon and label colour (Clients active)',
      (t) async {
    await open(t, acctB, '/coach-dashboard');
    expectItem(t, 'Clients', Icons.people_alt_outlined, true);
    expectItem(t, 'Compliance', Icons.fact_check_outlined, false);
    expectItem(t, 'Programs', Icons.library_books_outlined, false);
    expectItem(t, 'Check-ins', Icons.rate_review_outlined, false);
    await unmountApp(t, _server);
  });

  testWidgets(
      'the client bar: each item\'s icon and label colour (Home active)',
      (t) async {
    await open(t, acctA, '/home');
    expectItem(t, 'Home', Icons.home_outlined, true);
    expectItem(t, 'Workouts', Icons.fitness_center_outlined, false);
    expectItem(t, 'Nutrition', Icons.restaurant_menu_outlined, false);
    expectItem(t, 'Check-In', Icons.check_circle_outline, false);
    expectItem(t, 'Connect', Icons.chat_bubble_outline, false);
    await unmountApp(t, _server);
  });

  testWidgets(
      'the pulse rings: circles, border width 2 and 1.5, border colour '
      '(RGB exact; alpha = the opacity tween at the controller\'s value)',
      (t) async {
    await open(t, acctB, '/coach-dashboard');
    final layers = _layers(t);
    for (final (i, rgb, width, from) in [
      (0, const Color(0xFFA855F7), 2.0, 0.75),
      (1, const Color(0xFFD164E2), 1.5, 0.45),
    ]) {
      final ring = _ringOf(t, layers[i]);
      final v = _controller(layers[i]).value;
      expect(ring.shape, BoxShape.circle, reason: 'ring ${i + 1}: a circle');
      expect(ring.color, isNull, reason: 'ring ${i + 1}: no fill');
      expect(ring.gradient, isNull, reason: 'ring ${i + 1}: no gradient');
      expect(ring.boxShadow, isNull, reason: 'ring ${i + 1}: no shadow');
      final border = ring.border! as Border;
      expect(border.isUniform, isTrue, reason: 'ring ${i + 1}: Border.all');
      expect(border.top.width, width, reason: 'ring ${i + 1}: border width');
      final c = border.top.color;
      expect((c.r, c.g, c.b), (rgb.r, rgb.g, rgb.b),
          reason: 'ring ${i + 1}: border colour (RGB)');
      final alpha = Tween<double>(begin: from, end: 0.0)
          .transform(Curves.easeOut.transform(v));
      expect(c.a, closeTo(alpha, 1e-6),
          reason: 'ring ${i + 1}: border alpha = the opacity tween '
              '($from to 0, easeOut) at the controller\'s value $v');
    }
    await unmountApp(t, _server);
  });

  testWidgets('the logo: the bundled 12 Circle image, 40 x 40, contained',
      (t) async {
    await open(t, acctB, '/coach-dashboard');
    final images = t.widgetList<Image>(
        find.descendant(of: _fabBox, matching: find.byType(Image)));
    expect(images, hasLength(1), reason: 'premise: one image in the FAB');
    final logo = images.single;
    expect(logo.image, isA<AssetImage>(),
        reason: 'an asset, not a network image');
    const path = 'assets/images/12circle-fab.png';
    expect((logo.image as AssetImage).assetName, path,
        reason: 'the logo asset');
    expect(File(path).existsSync(), isTrue,
        reason: 'premise: the asset is in the app');
    expect((logo.width, logo.height, logo.fit), (40.0, 40.0, BoxFit.contain));
    expect(
        find.descendant(of: _fabBox, matching: find.byType(Icon)), findsNothing,
        // M25 · FIX4 · REVIEW_W8 F9 (wording only): a widget test does not
        // decode the image, so this shows only that no load error surfaced.
        reason: 'no load error surfaced: the fallback icon is not shown');
    await unmountApp(t, _server);
  });

  testWidgets(
      'the spinning arc: its painter draws the track circle and the arc '
      '(the canvas calls, not pixels)', (t) async {
    await open(t, acctB, '/coach-dashboard');
    final paint = t.renderObject<RenderCustomPaint>(find.descendant(
        of: find.byWidget(_layers(t)[2]), matching: find.byType(CustomPaint)));
    expect(paint.size, const Size(68, 68), reason: 'premise: 68 x 68');
    // Centre (34, 34); radius = width / 2 - 2.
    const center = Offset(34, 34);
    const radius = 32.0;
    expect(
        paint,
        paints
          ..circle(
              x: center.dx,
              y: center.dy,
              radius: radius,
              color: const Color(0xFFA855F7).withValues(alpha: 0.12),
              style: PaintingStyle.stroke,
              strokeWidth: 2)
          ..arc(
              rect: Rect.fromCircle(center: center, radius: radius),
              startAngle: -math.pi / 2,
              sweepAngle: 1.55 * math.pi,
              useCenter: false,
              style: PaintingStyle.stroke,
              strokeWidth: 2.5,
              strokeCap: StrokeCap.round),
        reason: 'the track: brand violet at 12%, stroke 2; the arc: from '
            '12 o\'clock, 1.55 pi, stroke 2.5, round caps');
    expect(paint, paintsExactlyCountTimes(#drawCircle, 1));
    expect(paint, paintsExactlyCountTimes(#drawArc, 1));
    expect(
        paint,
        paints
          ..something(
              (m, args) => m == #drawArc && (args[4] as Paint).shader != null),
        reason: 'the arc is painted with its gradient (a shader)');
    await unmountApp(t, _server);
  });

  testWidgets(
      'timing: the pulses repeat every 1100 ms (pulse ring 1 at its half '
      'period: scale and alpha) and the spin every 4 s (a quarter turn at 1 s)',
      (t) async {
    await open(t, acctB, '/coach-dashboard');
    final layers = _layers(t);
    final p1 = _controller(layers[0]);
    final p2 = _controller(layers[1]);
    final spin = _controller(layers[2]);
    expect(
        [p1.isAnimating, p2.isAnimating, spin.isAnimating], [true, true, true],
        reason: 'premise: all three run');

    // Through pump first: the clock, not the declared duration (that is
    // checked last). Half a pulse period moves each pulse half a turn; a
    // whole one brings it back.
    final v1 = p1.value, v2 = p2.value;
    await t.pump(const Duration(milliseconds: 550));
    expect(_turn(p1.value, v1 + 0.5), lessThan(1e-6),
        reason: 'pulse 1: half a period after 550 ms');
    expect(_turn(p2.value, v2 + 0.5), lessThan(1e-6),
        reason: 'pulse 2: half a period after 550 ms');
    await t.pump(const Duration(milliseconds: 550));
    expect(_turn(p1.value, v1), lessThan(1e-6),
        reason: 'pulse 1: back where it was after 1100 ms');

    // Pulse ring 1 from the start of a period: at the half period (550 ms)
    // the Transform.scale is the scale tween (1 to 2.1, easeOut) at 0.5.
    await _toWrap(t, p1);
    expect(_turn(p1.value, 0), lessThan(1e-6),
        reason: 'premise: at the start of a period');
    await t.pump(const Duration(milliseconds: 550));
    final half = Curves.easeOut.transform(0.5);
    final scale = _transformOf(t, layers[0]).transform;
    expect(scale.entry(0, 0), closeTo(1.0 + 1.1 * half, 1e-5),
        reason: 'pulse ring 1: its scale at the half period');
    expect(scale.entry(1, 1), closeTo(1.0 + 1.1 * half, 1e-5));
    final ring = _ringOf(t, layers[0]);
    expect(
        (ring.border! as Border).top.color.a, closeTo(0.75 * (1 - half), 1e-5),
        reason: 'pulse ring 1: its alpha at the half period');

    // The spin from the start of a turn: a quarter turn (pi / 2) at 1 s.
    await _toWrap(t, spin);
    expect(_turn(spin.value, 0), lessThan(1e-6),
        reason: 'premise: at the start of a turn');
    await t.pump(const Duration(seconds: 1));
    expect(_angleOf(_transformOf(t, layers[2]).transform),
        closeTo(math.pi / 2, 1e-4),
        reason: 'the arc: a quarter turn at 1 s (one turn in 4 s)');
    await t.pump(const Duration(seconds: 3));
    expect(_turn(spin.value, 0), lessThan(1e-6),
        reason: 'the arc: a whole turn at 4 s');

    // And the durations the controllers declare.
    expect(p1.duration, const Duration(milliseconds: 1100), reason: 'pulse 1');
    expect(p2.duration, const Duration(milliseconds: 1100), reason: 'pulse 2');
    expect(spin.duration, const Duration(seconds: 4), reason: 'spin');
    await unmountApp(t, _server);
  });

  testWidgets(
      'the FAB: one button named "Coach Directory" (the existing label), a '
      '72 x 72 target, and a tap on it opens the Coach Directory', (t) async {
    final semantics = t.ensureSemantics();
    await open(t, acctB, '/coach-dashboard');
    final node = find.descendant(
        of: _bar, matching: find.bySemanticsLabel('Coach Directory'));
    expect(node, findsOneWidget, reason: 'one node named "Coach Directory"');
    final data = t.getSemantics(node);
    expect(
        data,
        isSemantics(
            label: 'Coach Directory', isButton: true, hasTapAction: true),
        reason: 'a named button with a tap');
    expect(data.rect.size, const Size(72, 72), reason: 'its target: 72 x 72');
    expect(t.getRect(_fabBox).size, const Size(72, 72));
    await t.tap(node);
    await settleApp(t);
    expect(appPath(t), '/coach-directory', reason: 'where it goes');
    semantics.dispose();
    await unmountApp(t, _server);
  });

  test(
      'SOURCE PIN (not a widget check): the arc\'s gradient colours, which a '
      'Shader does not expose', () {
    final src = File('lib/core/router/app_shell.dart').readAsStringSync();
    final start = src.indexOf('class _FabArcPainter');
    expect(start, greaterThanOrEqualTo(0), reason: 'premise: the painter');
    final end = src.indexOf('\n}\n', start);
    final body = src.substring(start, end).replaceAll(RegExp(r'\s'), '');
    expect(
        body,
        contains('SweepGradient(startAngle:0,endAngle:2*math.pi,'
            'colors:const[Color(0xFFA855F7),Color(0xFFD164E2),'
            'Color(0xFFA855F7),Colors.transparent],'
            'stops:const[0.0,0.4,0.75,0.76],'),
        reason: 'the arc gradient: violet, pink, violet, then clear');
  });
}
