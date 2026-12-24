import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/account_app.dart';

// Mission 24 · Item 3 · batch FIKD · M18-L3 / PL-4: the top of the coach
// bar's centre button (the animated 12 Circle logo, to the Coach Directory)
// answered no tap.
//
// The FAB is drawn 14 dp above its place in the bar's row (a paint
// transform). The row hit-tests only inside its own bounds, and it began at
// the bar's 10 dp top padding, so a tap on the top 14 dp of the drawn button
// reached nothing: the bar's padding answers nothing (10 dp), and the 4 dp
// above the bar belong to the screen above it. The padding is now inside the
// row (each item padded down by it) instead of around it, so the row reaches
// the bar's top edge and a tap on the drawn button there reaches it. Nothing
// drawn moves: the last test compares every painted box of the bar with the
// layout before the change.
//
// M24 · I3_JR · REVIEW_I3_FIKD N-5: that test now ASSERTS the painted boxes
// (the 18 printed in logs/M18-L3_before.log and every after log) instead of
// printing them for a comparison by hand, so a later edit that moves a nav
// item fails here.
//
// M24 · I3_JR2 · REVIEW_I3_JR JR-1: it no longer asserts a hash of the bar's
// pixels. That hash was measured on macOS arm64 only, and CI runs on ubuntu
// x86_64, where anti-aliased circles, the decoded logo and glyphs are not
// byte-stable. What a repaint could change is now read from the render tree
// instead (each box's BoxDecoration: colour, border colour and alpha, border
// width, radius, shape), which is the same on every platform. Every entry
// below is a layout figure or a decoration value, none a pixel.
// JR-8: the two pulse rings and the spinning arc are animated (a scale and a
// rotation about their centre), so their drawn boxes depend on the frame the
// test stops at (settleApp's schedule) and on the pulse and spin timing. For
// those three the pin is their centre and their own layout size, which no
// frame changes; their (animated) alpha is not pinned either.
//
// Not fixed (needs the bar or the screen above it to change, a visible layout
// change, recorded for the owner): the 4 dp of the button drawn above the
// bar's top edge (pulse rings and the outer arc only; the logo's circle
// starts inside the bar).
//
// Harness: the real app root, router and screens on the fake server
// (support/account_app.dart), as m18_a11y_names_and_roles_test.dart. MOCKED.
// HOW TO SEE IT FAIL: app_shell.dart from
// cplus-run/mission24/impl/I3_FIKD/before/.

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

/// JR-8: the FAB's animated layers (two pulse rings, the spinning arc): the
/// render objects its AnimatedBuilders build.
Set<RenderObject> _animated(WidgetTester t) {
  final out = t
      .renderObjectList(
          find.descendant(of: _fabBox, matching: find.byType(AnimatedBuilder)))
      .toSet();
  expect(out, hasLength(3), reason: 'premise: two pulse rings and the arc');
  return out;
}

/// Every box of the bar that paints something, in tree order: where it is
/// painted (paint transforms included). An animated one (JR-8) is given by
/// its centre and its own layout size, which no frame of its scale or
/// rotation changes.
List<String> _painted(WidgetTester t) {
  final animated = _animated(t);
  final out = <String>[];
  String f(double v) => v.toStringAsFixed(2);
  void visit(RenderObject o, bool moving) {
    moving = moving || animated.contains(o);
    if (o is RenderBox &&
        (o is RenderDecoratedBox ||
            o is RenderCustomPaint ||
            o is RenderParagraph ||
            o is RenderImage)) {
      if (moving) {
        final c = MatrixUtils.transformPoint(
            o.getTransformTo(null), o.size.center(Offset.zero));
        out.add('${o.runtimeType} centre ${f(c.dx)},${f(c.dy)} '
            'layout ${f(o.size.width)}x${f(o.size.height)} (animated)');
      } else {
        final r = MatrixUtils.transformRect(
            o.getTransformTo(null), Offset.zero & o.size);
        out.add('${o.runtimeType} '
            '${f(r.left)},${f(r.top)} ${f(r.width)}x${f(r.height)}');
      }
    }
    o.visitChildren((c) => visit(c, moving));
  }

  visit(t.renderObject(_bar), false);
  return out;
}

/// JR-1: the decoration of every box of the bar that is not animated, in
/// tree order (values from the render tree, not pixels).
List<BoxDecoration> _decorations(WidgetTester t) {
  final animated = _animated(t);
  final out = <BoxDecoration>[];
  void visit(RenderObject o, bool moving) {
    moving = moving || animated.contains(o);
    if (!moving && o is RenderDecoratedBox) {
      out.add(o.decoration as BoxDecoration);
    }
    o.visitChildren((c) => visit(c, moving));
  }

  visit(t.renderObject(_bar), false);
  return out;
}

/// N-5: [_painted] as logged before M18-L3 and after it
/// (impl/I3_FIKD/logs/M18-L3_before.log and M18-L3_after_*.log). JR-8: the
/// three animated entries were logged there as the boxes drawn at the frame
/// the test stopped at (114.37 and 112.77 square at 137.81,728.81 and
/// 138.62,729.62, 77.80 square at 156.10,747.10); their centres, 195,786
/// to the logged precision, are what is pinned now, with their layout size.
const _paintedBefore = [
  'RenderDecoratedBox 0.00,753.00 390.00x91.00',
  'RenderDecoratedBox 27.60,776.00 46.00x30.00',
  'RenderParagraph 39.60,780.00 22.00x22.00',
  'RenderParagraph 20.60,808.00 60.00x28.00',
  'RenderDecoratedBox 96.80,776.00 46.00x30.00',
  'RenderParagraph 108.80,780.00 22.00x22.00',
  'RenderParagraph 89.80,808.00 60.00x28.00',
  'RenderDecoratedBox centre 195.00,786.00 layout 56.00x56.00 (animated)',
  'RenderDecoratedBox centre 195.00,786.00 layout 56.00x56.00 (animated)',
  'RenderCustomPaint centre 195.00,786.00 layout 68.00x68.00 (animated)',
  'RenderDecoratedBox 167.00,758.00 56.00x56.00',
  'RenderImage 175.00,766.00 40.00x40.00',
  'RenderDecoratedBox 247.20,776.00 46.00x30.00',
  'RenderParagraph 259.20,780.00 22.00x22.00',
  'RenderParagraph 240.20,808.00 60.00x28.00',
  'RenderDecoratedBox 316.40,776.00 46.00x30.00',
  'RenderParagraph 328.40,780.00 22.00x22.00',
  'RenderParagraph 309.40,808.00 60.00x28.00',
];

/// The bar's colours, as app_shell.dart declares them (unchanged by M18-L3).
const _surfC = Color(0xFF171F33);
const _brand = Color(0xFFA855F7);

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
    _server.rows['user_profiles:$acctB'] = [
      {
        'id': acctB,
        'role': 'coach',
        'onboarding_complete': true,
        'first_name': 'Bruno',
        'last_name': 'L',
        'coaching_mode': 'coach_guided',
        'created_at': '2026-01-02T10:00:00Z',
      },
    ];
  });

  Future<void> openCoachBar(WidgetTester t) async {
    await mountApp(t, as: acctB);
    t.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    appRouter(t).go('/coach-dashboard');
    await settleApp(t, 20);
    expect(appPath(t), '/coach-dashboard', reason: 'premise');
    expect(_fabBox, findsOneWidget, reason: 'premise: the coach bar');
  }

  Future<void> tapAt(WidgetTester t, Offset at) async {
    await t.tapAt(at);
    await settleApp(t);
  }

  for (final dy in [7.0, 11.0]) {
    testWidgets(
        'a tap $dy dp below the top of the drawn button opens the Coach '
        'Directory', (t) async {
      await openCoachBar(t);
      final box = t.getRect(_fabBox);
      final bar = t.getRect(_bar);
      final at = Offset(box.center.dx, box.top + dy);
      expect(at.dy, greaterThanOrEqualTo(bar.top),
          reason: 'premise: on the bar, in what was its top padding');
      expect(at.dy, lessThan(bar.top + 10), reason: 'premise');
      await tapAt(t, at);
      expect(appPath(t), '/coach-directory',
          reason: 'THE defect: the top of the drawn button answered no tap');
      await unmountApp(t, _server);
    });
  }

  testWidgets('control: a tap at its centre still opens it', (t) async {
    await openCoachBar(t);
    await tapAt(t, t.getRect(_fabBox).center);
    expect(appPath(t), '/coach-directory');
    await unmountApp(t, _server);
  });

  testWidgets('control: a tap on the bar beside the button opens nothing',
      (t) async {
    await openCoachBar(t);
    final box = t.getRect(_fabBox);
    // In the bar's top strip, between the button and the next item.
    await tapAt(t, Offset(box.right + 6, t.getRect(_bar).top + 5));
    expect(appPath(t), '/coach-dashboard');
    await unmountApp(t, _server);
  });

  testWidgets('nothing drawn moves: the bar and the button where they were',
      (t) async {
    await openCoachBar(t);
    final bar = t.getRect(_bar);
    final box = t.getRect(_fabBox);
    // Measured on the layout before this change (logs/M18-L3_before.log).
    expect(bar, const Rect.fromLTWH(0, 753, 390, 91));
    expect(box, const Rect.fromLTWH(159, 750, 72, 72),
        reason: 'drawn 14 dp above its place, 4 dp above the bar');
    final painted = _painted(t);
    // ignore: avoid_print
    print('M18-L3 painted boxes (${painted.length}):\n${painted.join('\n')}');
    // N-5: as printed in logs/M18-L3_before.log (the layout before M18-L3)
    // and in each after log.
    expect(painted, _paintedBefore,
        reason: 'a painted box of the bar moved or changed size');
    // JR-1: what a repaint of the bar could change, read from its
    // decorations instead of its pixels: the bar, the four items (Clients is
    // the active one here) and the logo's circle.
    final decos = _decorations(t);
    expect(decos, hasLength(6),
        reason: 'premise: the bar, 4 items and the logo circle');
    final barDeco = decos[0];
    expect(barDeco.color, _surfC, reason: "the bar's colour");
    expect(barDeco.shape, BoxShape.rectangle);
    expect(barDeco.borderRadius, isNull, reason: 'the bar has square corners');
    expect(barDeco.gradient, isNull);
    expect(barDeco.boxShadow, isNull);
    final border = barDeco.border! as Border;
    expect(border.top.color, Colors.white.withValues(alpha: 0.07),
        reason: "the bar's top border: white at 7%");
    expect(border.top.color.a, closeTo(0.07, 1e-9),
        reason: "the bar's top border's alpha");
    expect(border.top.width, 1.0, reason: "the bar's top border's width");
    expect(border.top.style, BorderStyle.solid);
    expect([
      border.left,
      border.right,
      border.bottom
    ], everyElement(BorderSide.none), reason: 'a top border only');
    final items = [decos[1], decos[2], decos[4], decos[5]];
    expect([
      for (final d in items) d.color
    ], [
      _brand.withValues(alpha: 0.18),
      Colors.transparent,
      Colors.transparent,
      Colors.transparent,
    ], reason: "each item's colour: the active one (Clients) tinted");
    expect([
      for (final d in items) d.borderRadius
    ], everyElement(BorderRadius.circular(12)), reason: "each item's radius");
    final logo = decos[3];
    expect(logo.shape, BoxShape.circle);
    expect(
        logo.border,
        Border.all(
            color: const Color(0xFFA855F7).withValues(alpha: 0.5), width: 1.5),
        reason: "the logo circle's border: colour, alpha, width");
    expect(
        logo.gradient,
        const RadialGradient(
            colors: [Color(0xFF1A0D2E), Color(0xFF0D0B1A)],
            center: Alignment.topLeft,
            radius: 1.2));
    expect(logo.boxShadow, [
      BoxShadow(
          color: const Color(0xFFA855F7).withValues(alpha: 0.45),
          blurRadius: 20,
          spreadRadius: 2),
    ]);
    await unmountApp(t, _server);
  });
}
