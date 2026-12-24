import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 17 · UX-41 · an `IconButton` has an accessible name.
//
// A-G8 (icon_control_naming_guard_test.dart) counts icon-only GestureDetector /
// InkWell tappables. It does not see `IconButton`, and 12 of those shipped
// with no tooltip and no Semantics: a screen reader announced "button" and
// nothing else — Booking's refresh, the exercise video's close, a post's
// comment send, the vendor and admin sign-out, four admin/content refreshes,
// and the three listed below.
//
// Nine are now named with words the app already uses for the same action —
// "Refresh" and "Close" (the design's own vocabulary, see A-G8), "Send" (UX-40)
// and "Sign out" (Settings' row and dialog). A tooltip is the name: Flutter
// gives it to the button's semantics.
//
// Left unnamed ON PURPOSE (OD-8: naming is product copy, and there is no word
// for these in the app's vocabulary) and listed exactly, so the next unnamed
// one fails here and a named one must be taken off the list:
//  * program_builder_screen.dart — the Duration "−" and "+" (2);
//  * dashboard_screen.dart — a notifications bell whose onPressed is empty
//    (a dead control; recorded, not named).
// ai_coach_screen.dart's memory delete is named by a Semantics around it and is
// recognised as named.
//
// HOW TO SEE IT FAIL: the nine files from cplus-run/mission17/before_copies/
// ux41/ (failfirst/m17_ux41_prefix.log).

/// Unnamed IconButtons per file: no `tooltip:` in the call, and no
/// `Semantics(` with a `label:` in the 300 characters before it.
Map<String, int> unnamedIconButtons() {
  final files = <File>[
    ...Directory('lib/features')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) =>
            f.path.endsWith('.dart') && f.path.contains('/presentation/')),
    ...Directory('lib/core/widgets')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart')),
  ];
  final start = RegExp(r'\bIconButton(\.\w+)?\(');
  final out = <String, int>{};
  for (final f in files) {
    final s = f.readAsStringSync();
    for (final m in start.allMatches(s)) {
      var i = m.end, depth = 1;
      while (i < s.length && depth > 0) {
        final c = s[i];
        if (c == '(') depth++;
        if (c == ')') depth--;
        i++;
      }
      final call = s.substring(m.start, i);
      if (call.contains('tooltip:')) continue;
      final before = s.substring((m.start - 300).clamp(0, s.length), m.start);
      if (before.contains('Semantics(') && before.contains('label:')) continue;
      out[f.path] = (out[f.path] ?? 0) + 1;
    }
  }
  return out;
}

void main() {
  test('UX-41 the unnamed IconButtons are exactly the recorded ones', () {
    expect(unnamedIconButtons(), {
      'lib/features/coach/presentation/program_builder_screen.dart': 2,
      'lib/features/dashboard/presentation/dashboard_screen.dart': 1,
    });
  });

  test('UX-41 the nine keep the names they were given', () {
    const named = <String, List<String>>{
      'lib/features/booking/presentation/booking_screen.dart': [
        "tooltip: 'Refresh'"
      ],
      'lib/features/admin/presentation/observability_screen.dart': [
        "tooltip: 'Refresh'"
      ],
      'lib/features/exercise_database/presentation/exercise_content_center_screen.dart':
          ["tooltip: 'Refresh'"],
      'lib/features/exercise_database/presentation/intelligence_review_screen.dart':
          ["tooltip: 'Refresh'"],
      'lib/features/exercise_database/presentation/content_review_queue_screen.dart':
          ["tooltip: 'Refresh'"],
      'lib/features/exercise_database/presentation/exercise_detail_screen.dart':
          ["tooltip: 'Close'"],
      'lib/features/community/presentation/widgets/post_card.dart': [
        "tooltip: 'Send'"
      ],
      'lib/features/vendor/presentation/vendor_portal_screen.dart': [
        "tooltip: 'Sign out'"
      ],
      'lib/features/admin/presentation/admin_dashboard_screen.dart': [
        "tooltip: 'Sign out'"
      ],
    };
    named.forEach((path, needles) {
      final src = File(path).readAsStringSync();
      for (final n in needles) {
        expect(src, contains(n), reason: '$path lost its name ($n)');
      }
    });
  });

  test(
      'UX-41 detector floor: it still sees an unnamed IconButton, and not a '
      'named one', () {
    final found = unnamedIconButtons();
    expect(found['lib/features/coach/presentation/program_builder_screen.dart'],
        isNotNull,
        reason: 'the scanner no longer sees a recorded unnamed site');
    expect(found['lib/features/ai_coach/presentation/ai_coach_screen.dart'],
        isNull,
        reason:
            'a Semantics-named IconButton is counted: it would over-report');
  });
}
