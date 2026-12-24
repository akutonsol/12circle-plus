import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 27 · B6 · D-14 (M26 ledger §3, REVIEW_W4 F11): the intake's
// `_GlassCard` (intake_flow_screen.dart) said every tapped card was one of a
// group (`inMutuallyExclusiveGroup: true`, written into the card itself), and
// had no way to say otherwise, unlike `_SelectionCard` (`oneOf`). All three
// tapped uses ARE one of a group (Activity Level, Nutrition Goal, Protein
// Confidence), so what is said today is right; a later card that allows
// several would have been announced as one of a group with no test noticing.
//
// The card now takes `oneOf` (false unless given, as a card allows nothing
// else to be said about it), and the three tapped uses pass `oneOf: true`:
// nothing said changes. What is said by the three is pinned by
// test/widget/m26_w4_ea08_intake_selected_test.dart (pages 13, 17, 19:
// button, selected, one of a group) and its plain-card control.
//
// This file pins the shape (source text), as m27_b5_d16 does for D-16.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission27/implementations/B6_a11y_d10/before/
// (logs/FF_intake_before.log).

const _file = 'lib/features/onboarding/presentation/intake_flow_screen.dart';

void main() {
  final src = File(_file).readAsStringSync();

  /// The `_GlassCard` class, up to the next top-level class.
  String glassCard() {
    final start = src.indexOf('class _GlassCard ');
    expect(start, isNot(-1), reason: 'premise: _GlassCard is in $_file');
    final end = src.indexOf('\nclass ', start + 1);
    return src.substring(start, end == -1 ? src.length : end);
  }

  /// Every `_GlassCard(...)` use: its arguments before `child:` (every use
  /// gives `child:` last).
  List<String> uses() {
    final out = <String>[];
    for (final m in RegExp(r'(?<!const )_GlassCard\(').allMatches(src)) {
      final child = src.indexOf('child:', m.end);
      expect(child, isNot(-1), reason: 'premise: every use has a child');
      out.add(src.substring(m.end, child));
    }
    return out;
  }

  test('the card says "one of a group" only when it is told to', () {
    final card = glassCard();
    expect(card, contains('final bool oneOf;'));
    expect(card, contains('this.oneOf = false'),
        reason: 'not one of a group unless a use says so');
    expect(card, contains('inMutuallyExclusiveGroup: oneOf'));
    expect(card, isNot(contains('inMutuallyExclusiveGroup: true')),
        reason: 'THE defect (D-14): every tapped card said it was one of a '
            'group');
  });

  test('the three tapped uses are one of a group, and say so', () {
    final all = uses();
    expect(all, hasLength(12), reason: 'premise: the uses in $_file');
    final tapped = all.where((a) => a.contains('onTap:')).toList();
    expect(tapped, hasLength(3),
        reason: 'premise: Activity Level, Nutrition Goal, Protein Confidence');
    for (final a in tapped) {
      expect(a, contains('oneOf: true'), reason: a);
    }
    for (final a in all.where((a) => !a.contains('onTap:'))) {
      expect(a, isNot(contains('oneOf:')),
          reason: 'a card with no tap is no choice: $a');
    }
  });
}
