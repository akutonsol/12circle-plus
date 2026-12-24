import 'package:flutter/foundation.dart' show describeIdentity;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

/// Screen-fit helpers (P0-FL-58): overflow, text size, target size, labels.

/// The phones a fit matrix covers, each with a phone-like height.
const fitPhones = {320: 568.0, 360: 640.0, 390: 844.0, 430: 932.0};

/// Text scales a fit matrix covers. 3.0 is included because all the surfaces
/// tested with this list are primary member / coach flows.
const fitScales = [1.0, 1.3, 2.0, 3.0];

/// Sets the window and the text scale for one test.
///
/// [height] is usually far taller than a phone: everything in a scroll view
/// is then laid out AND painted (a RenderFlex reports its overflow when it
/// paints), and no tap target is skipped for touching the screen edge.
///
/// Overflows are recorded from here on ([recordOverflows]): only the fit tests
/// assert on them, so a target or behaviour test fails for its own reason and
/// a control passes on a base that overflows.
void fitWindow(WidgetTester tester, num width, double height, double scale) {
  recordOverflows();
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = Size(width.toDouble(), height);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

/// Collects RenderFlex overflow reports — and ONLY those.
///
/// Everything else (a failed `expect` among them, whose message may quote an
/// overflow report) is forwarded to the test binding: swallowing it would
/// hang the test until its timeout.
///
/// Asking again in the same test returns the same list.
List<String> recordOverflows() {
  final current = _recording;
  if (current != null) return current;
  final seen = _recording = <String>[];
  final previous = FlutterError.onError;
  FlutterError.onError = (d) {
    final text = d.toString();
    if (d.exception is FlutterError &&
        d.library == 'rendering library' &&
        text.contains('A RenderFlex overflowed by')) {
      // Whole: [overflowsIn] needs the name of the overflowing Flex, and a
      // varying number of lines comes before it.
      seen.add(text);
    } else {
      previous?.call(d);
    }
  };
  addTearDown(() {
    FlutterError.onError = previous;
    _recording = null;
  });
  return seen;
}

List<String>? _recording;

/// The overflow reports in [seen] about a Row/Column inside [surface] —
/// [surface] itself included.
///
/// It cannot pass vacuously (P0-FL-61): [surface] must be on screen and hold a
/// Row/Column, and a report that cannot be placed — it names no Flex, or one
/// that is no longer in the tree — is returned as well. Only a report about a
/// Flex that is in the tree, outside [surface], is left out.
List<String> overflowsIn(WidgetTester tester, List<String> seen, Finder surface) {
  // (`bySubtype`: `byType(Flex)` never matches a Row or a Column.)
  final flexes = find.bySubtype<Flex>(skipOffstage: false);
  Set<String> ids(Finder f) => tester.renderObjectList(f).map(describeIdentity).toSet();
  expect(surface, findsWidgets, reason: 'premise: the surface is on screen');
  final inside = ids(find.descendant(
      of: surface, matching: flexes, matchRoot: true, skipOffstage: false));
  expect(inside, isNotEmpty, reason: 'premise: the surface holds a Row or Column');
  final everywhere = ids(flexes);
  bool counts(String report) {
    final flex = RegExp(r'The specific RenderFlex in question is:\s*(RenderFlex#[0-9a-f]+)')
        .firstMatch(report)
        ?.group(1);
    return inside.contains(flex) || !everywhere.contains(flex);
  }

  return seen.where(counts).toList();
}

/// Every `Wrap(alignment: WrapAlignment.spaceBetween)` inside [surface] that
/// holds its items on ONE line takes the full width it was offered, so the
/// items are spread to the two ends — as the Row it replaced (M17 · UX-21: a
/// Wrap is only as wide as its items unless its parent forces a width, and
/// "+ Add", "Log Meal", the Gender chips… sat right after the first item).
void expectSpreadsReachTheEdge(WidgetTester tester, Finder surface) {
  final wraps = find.descendant(
      of: surface, matching: find.byType(Wrap), skipOffstage: false);
  var checked = 0;
  for (final e in wraps.evaluate()) {
    if ((e.widget as Wrap).alignment != WrapAlignment.spaceBetween) continue;
    final r = e.renderObject! as RenderBox;
    final tops = <double>[];
    r.visitChildren((c) => tops.add((c.parentData! as BoxParentData).offset.dy +
        (c as RenderBox).size.height / 2));
    if (tops.length < 2) continue;
    final oneLine = tops.every((y) => (y - tops.first).abs() < 1);
    if (!oneLine) continue;
    checked++;
    expect(r.size.width, greaterThanOrEqualTo(r.constraints.maxWidth - 0.5),
        reason: 'THE defect (UX-21): a spaceBetween Wrap only as wide as its '
            'items — its last item is not at the right edge');
  }
  expect(checked, greaterThan(0),
      reason: 'premise: a spread line is on this surface');
}

/// No text inside [surface] is rendered smaller than its own font size times
/// [scale], and nothing scales a subtree down.
///
/// Not checked: icon glyphs (never text-scaled), the AppBar's toolbar and tab
/// bar (Flutter caps the title at 1.34×; [inAppBarToolbar]) and a CircleAvatar's initial (Flutter never
/// scales it).
///
/// UX-59: [alsoExempt] names further widget types whose text is not checked
/// (a test that passes one says so, and why). Empty by default.
void expectTextNotShrunk(WidgetTester tester, Finder surface, double scale,
    {Set<Type> alsoExempt = const {}}) {
  expect(find.descendant(of: surface, matching: find.byType(FittedBox)), findsNothing,
      reason: 'text must wrap or grow, never be scaled down');
  var checked = 0;
  for (final e in find.descendant(of: surface, matching: find.byType(RichText)).evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    final family = p.text.style?.fontFamily ?? '';
    if (family.contains('Icons')) continue;
    var exempt = false;
    e.visitAncestorElements((a) {
      if (a.widget is CircleAvatar ||
          alsoExempt.contains(a.widget.runtimeType)) {
        exempt = true;
      }
      return !exempt;
    });
    if (exempt || inAppBarToolbar(e)) continue;
    expect(p.textScaler.scale(10), closeTo(10 * scale, 0.01),
        reason: '"${p.text.toPlainText()}" was shrunk');
    checked++;
  }
  expect(checked, greaterThan(0), reason: 'premise: some text was measured');
}

/// Whether [text] is in an AppBar's toolbar (its leading, title or actions:
/// a [NavigationToolbar]) or its `bottom` tab bar: the parts whose height
/// Flutter fixes, and the AppBar title Flutter caps at 1.34×.
///
/// Mission 18 · R4-F4: every AppBar descendant was exempt, so a SliverAppBar's
/// `flexibleSpace` (a detail screen's whole header: title, subtitle, badges)
/// was never checked. That is app layout the app sizes itself; it is checked
/// now. The exemption is kept for the toolbar and the tab bar only.
bool inAppBarToolbar(Element text) {
  var inBar = false;
  var inAppBar = false;
  text.visitAncestorElements((a) {
    if (a.widget is NavigationToolbar || a.widget is TabBar) inBar = true;
    if (a.widget is AppBar) {
      inAppBar = true;
      return false;
    }
    return true;
  });
  return inAppBar && inBar;
}

/// The font size [text] is rendered at (its own size times the text scale).
double renderedFontSize(WidgetTester tester, Finder text) {
  final p = tester.renderObject<RenderParagraph>(
      find.descendant(of: text, matching: find.byType(RichText)).first);
  double? size;
  p.text.visitChildren((s) {
    size ??= s.style?.fontSize;
    return size == null;
  });
  return p.textScaler.scale(size ?? p.text.style!.fontSize!);
}

/// Every node a person can tap (or adjust) in the semantics tree under
/// [surface]: its label and its size. A node merged into its parent is not one
/// of them: what a person meets is the parent, which has its action and label.
List<({String label, Size size})> tapNodes(WidgetTester tester, Finder surface) {
  final out = <({String label, Size size})>[];
  void visit(SemanticsNode n, Matrix4 to) {
    final d = n.getSemanticsData();
    final t = n.transform == null ? to : to.multiplied(n.transform!);
    final act = d.hasAction(SemanticsAction.tap) ||
        d.hasAction(SemanticsAction.increase) ||
        d.hasAction(SemanticsAction.decrease) ||
        d.hasAction(SemanticsAction.longPress);
    if (act && !n.isMergedIntoParent && !d.flagsCollection.isHidden) {
      out.add((
        label: [d.label, d.tooltip].where((s) => s.isNotEmpty).join('\n'),
        size: MatrixUtils.transformRect(t, n.rect).size,
      ));
    }
    n.visitChildren((c) {
      visit(c, t);
      return true;
    });
  }

  final root = tester.getSemantics(surface);
  visit(root, Matrix4.identity());
  return out;
}

/// [text] is painted whole, on one line: laid out again with its own font,
/// size and scale, its one line fits the box it was given. The text is
/// compared with itself, so this holds in any font.
void expectWholeOnOneLine(WidgetTester tester, Finder text) {
  final p = tester.renderObject<RenderParagraph>(
      find.descendant(of: text, matching: find.byType(RichText)).first);
  final name = p.text.toPlainText();
  final line = TextPainter(text: p.text, textDirection: p.textDirection,
      textScaler: p.textScaler, maxLines: 1)..layout();
  addTearDown(line.dispose);
  expect(p.didExceedMaxLines, isFalse, reason: '"$name" is cut off');
  expect(p.size.width, greaterThanOrEqualTo(line.width - 0.5),
      reason: '"$name" is wrapped or cut off');
  expect(p.size.height, closeTo(line.height, 0.5),
      reason: '"$name" is not one whole line');
}

/// The text field [field] is announced as [name] with text in it, when its
/// hint is gone. Leaves [text] in it.
Future<void> expectFieldNamed(WidgetTester tester, Finder field, String name,
    {String text = 'Typed'}) async {
  await tester.enterText(field, text);
  await tester.pumpAndSettle();
  final d = tester.getSemantics(
      find.descendant(of: field, matching: find.byType(EditableText))).getSemanticsData();
  expect(d.flagsCollection.isTextField, isTrue, reason: 'premise: "$name" is a field');
  expect(d.value, text, reason: 'premise: "$name" holds the text');
  expect(d.label, name, reason: 'the field has no name once its hint is gone');
}

/// Every tap node under [surface] is at least 44×44 and has a label.
void expectTargets(WidgetTester tester, Finder surface, {int atLeast = 1}) {
  final nodes = tapNodes(tester, surface);
  expect(nodes.length, greaterThanOrEqualTo(atLeast), reason: 'premise: tap nodes found');
  final bad = [
    for (final n in nodes)
      if (n.size.width < 43.99 || n.size.height < 43.99 || n.label.trim().isEmpty)
        '"${n.label.replaceAll('\n', ' / ')}" ${n.size.width.toStringAsFixed(1)}×'
            '${n.size.height.toStringAsFixed(1)}'
  ];
  expect(bad, isEmpty, reason: 'targets under 44×44 or with no label:\n${bad.join('\n')}');
}

/// The single semantics button labelled exactly [label]: it has the tap
/// action (a screen reader can press it) and is at least 44×44.
void expectNamedButton(WidgetTester tester, String label) {
  final f = find.bySemanticsLabel(label);
  expect(f, findsOneWidget, reason: 'no node labelled "$label"');
  final n = tester.getSemantics(f);
  final d = n.getSemanticsData();
  expect(d.flagsCollection.isButton, isTrue, reason: '"$label": no button role');
  expect(d.hasAction(SemanticsAction.tap), isTrue,
      reason: '"$label": a screen reader cannot press it');
  expect(n.rect.width, greaterThanOrEqualTo(44), reason: '"$label" width');
  expect(n.rect.height, greaterThanOrEqualTo(44), reason: '"$label" height');
}

/// Mission 17 · UX-48 · no text in a strip of chips (a horizontal list under
/// [surface]) is laid out shorter than its own lines need. A strip has a fixed
/// height; a chip held to it has its words cut off at the bottom, and Flutter
/// reports no overflow for that, so [overflowsIn] cannot see it.
///
/// Mission 18 · R4-F3: it must measure something. With no horizontal list (or
/// none with laid-out text) under [surface] it used to pass having checked
/// nothing. A caller whose screen legitimately has no strip in some state
/// passes [noStripReason], saying why; then nothing measured is accepted.
void expectStripTextNotClipped(WidgetTester tester, Finder surface,
    {String? noStripReason}) {
  final strips = find.descendant(
      of: surface,
      matching: find.byWidgetPredicate(
          (w) => w is ListView && w.scrollDirection == Axis.horizontal));
  final cut = <String>[];
  var measured = 0;
  for (final e in find.descendant(of: strips, matching: find.byType(RichText)).evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    if (!p.hasSize || p.size.isEmpty) continue;
    // M18 · T-9 (test review): an icon glyph is a RichText too; counting it
    // let an icon-only strip meet the premise with no chip text measured.
    if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
    measured++;
    final need = p.getMaxIntrinsicHeight(p.size.width + 0.5);
    if (need - p.size.height > 0.5) {
      cut.add('"${p.text.toPlainText()}" ${p.size.height.toStringAsFixed(1)} '
          'of ${need.toStringAsFixed(1)}');
    }
  }
  expect(cut, isEmpty, reason: 'text cut off by a strip\'s fixed height');
  if (noStripReason == null) {
    expect(measured, greaterThan(0),
        reason: 'premise: a strip\'s text was measured (pass noStripReason '
            'if this screen has none here)');
  }
}

/// Mission 17 · UX-49 · every [text] found is laid out as tall as its lines
/// need: not cut off by a fixed-height box (a button, a bar). As with
/// [expectStripTextNotClipped], Flutter reports no overflow for that.
void expectTextNotClipped(WidgetTester tester, Finder text) {
  final found = find.descendant(of: text, matching: find.byType(RichText));
  expect(found, findsWidgets, reason: 'premise: the text is shown');
  for (final e in found.evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    final need = p.getMaxIntrinsicHeight(p.size.width + 0.5);
    expect(p.size.height, greaterThanOrEqualTo(need - 0.5),
        reason: '"${p.text.toPlainText()}" is cut off by its box');
  }
}

/// Mission 17 · UX-50 · no text anywhere under [surface] is laid out shorter
/// than its lines need — cut off by a fixed-size box (a strip, a button, a
/// badge, a field). Flutter reports no overflow for that.
///
/// Not checked, as in [expectTextNotShrunk]: icon glyphs, and anything in an
/// AppBar's toolbar or tab bar (Flutter fixes their height; Mission 18 ·
/// R4-F4: an AppBar's flexibleSpace IS checked, see [inAppBarToolbar]).
///
/// UX-52: [alsoExempt] names further widget types whose text is not checked
/// (a test that passes TabBar says so, and why). Empty by default.
///
/// Mission 18 · R4-F5: an exemption must name a widget that IS on the
/// surface (passed for a screen without one it proves nothing and hides the
/// next screen that gains one), and the exempt text that IS cut off is
/// printed (`M18-EXEMPT-CUT`), so the known limitation stays visible
/// instead of silent.
void expectNoTextClipped(WidgetTester tester, Finder surface,
    {Set<Type> alsoExempt = const {}}) {
  for (final type in alsoExempt) {
    expect(find.descendant(of: surface, matching: find.byType(type)),
        findsWidgets,
        reason: 'alsoExempt names $type, which is not on this surface: '
            'exempt it only where it is');
  }
  final cut = <String>[];
  final exemptCut = <String>[];
  var measured = 0;
  for (final e in find.descendant(of: surface, matching: find.byType(RichText)).evaluate()) {
    final p = e.renderObject! as RenderParagraph;
    if (!p.hasSize || p.size.isEmpty) continue;
    if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
    var exempt = false;
    e.visitAncestorElements((a) {
      if (alsoExempt.contains(a.widget.runtimeType)) exempt = true;
      return !exempt;
    });
    if (inAppBarToolbar(e)) continue;
    if (exempt) {
      if (p.getMaxIntrinsicHeight(p.size.width + 0.5) - p.size.height > 0.5) {
        exemptCut.add('"${p.text.toPlainText()}"');
      }
      continue;
    }
    measured++;
    final need = p.getMaxIntrinsicHeight(p.size.width + 0.5);
    if (need - p.size.height > 0.5) {
      cut.add('"${p.text.toPlainText()}" ${p.size.height.toStringAsFixed(1)} '
          'of ${need.toStringAsFixed(1)}');
    }
  }
  if (exemptCut.isNotEmpty) {
    // ignore: avoid_print
    print('M18-EXEMPT-CUT ${alsoExempt.join(',')}: ${exemptCut.join(', ')}');
  }
  // Final review R4-F3: a check that measured nothing proves nothing.
  expect(measured, greaterThan(0), reason: 'premise: some text was measured');
  expect(cut, isEmpty, reason: 'text cut off by a fixed-size box');
}
