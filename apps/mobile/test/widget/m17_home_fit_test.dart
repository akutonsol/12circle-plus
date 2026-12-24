import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/home/presentation/home_screen.dart';
import 'package:circle_fitness/features/workout/data/models/workout_model.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-1 · Home at the fit matrix (P0-FL-58: 320–430 dp wide, text
// 1.0 / 1.3 / 2.0 / 3.0), in all three coaching modes.
//
// Home was laid out for one phone at normal text: a fixed 64 header, a body
// that "fills the space below header, no scrolling", a 48×48 points circle,
// side-by-side rows that never stack. Measured before the change
// (ux1/ux1_probe_prefix.log): 2 to 7 overflows in EVERY one of the 48 cases,
// 320×568 at normal text included — the hero's Start button pushed off the
// card, the body cut off at the bottom, the Wellness Pulse title row 60 px
// over at 430 dp.
//
// Now: the header grows with the text (as AppScaffold's, P0-FL-61); the body
// scrolls only when it does not fit; with large text (> 1.3×) side-by-side
// pieces stack, as Activity's and Directory's do. On a phone where it all
// fits at normal text nothing moves (the controls).
//
// Widths are measured with the test font, wider than any real one: this is
// the strict case, as for every P0-FL-58 surface.
//
// MOCKED: fake PostgREST, overridden providers. HOW TO SEE IT FAIL:
// home_screen.dart from cplus-run/mission17/before_copies/ux1/
// (failfirst/m17_ux1_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000017c1';

/// Today's session: a long title and both badges, the widest the card gets.
/// Mission 18 · R4-F10: dated when the screen asks for it, not when the file
/// loaded (a run that crossed midnight gave the Home screen yesterday's
/// session). The screen reads the wall clock itself (no clock seam in lib),
/// so a test that crosses midnight between this read and the screen's can
/// still differ: the window is now that read, not the whole file.
Workout _session() {
  final today = DateTime.now();
  return Workout(
    id: 'w-1',
    title: 'Upper Body Strength and Conditioning',
    description: '',
    estimatedDuration: 45,
    difficulty: 'Intermediate',
    category: 'Strength',
    exercises: const [],
    scheduledDate: DateTime(today.year, today.month, today.day, 9),
  );
}

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> pumpHome(WidgetTester t, CoachingMode mode,
      {bool session = true}) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async =>
            {'id': _uid, 'role': 'client', 'first_name': 'Jordan'}),
        coachingModeProvider.overrideWith((ref) => mode),
        // M18 · AW-5: Home chooses its bottom card from the KNOWN mode; both
        // derive from the same notifier, so the mode is overridden in both.
        knownCoachingModeProvider.overrideWith((ref) => mode),
        tableTickerProvider.overrideWith((ref, table) => Stream<int>.value(0)),
        assignedWorkoutsProvider
            .overrideWith((ref) async => session ? [_session()] : const []),
        assignedCoachProvider.overrideWith((ref) async =>
            {'id': 'coach-1', 'first_name': 'Sam', 'last_name': 'Rivera'}),
        currentStreakProvider.overrideWith((ref) async => 12),
      ],
      child: const MaterialApp(home: HomeScreen()),
    ));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The body's scroll view (Home's own; the panel has the other one).
  ScrollableState bodyScroll(WidgetTester t) =>
      t.state<ScrollableState>(find.ancestor(
          of: find.text('Weekly Check-In'), matching: find.byType(Scrollable)));

  group('no overflow anywhere on Home, at every size and text scale', () {
    for (final mode in CoachingMode.values) {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('${mode.name} · $w×${h.toInt()} · text $s×', (t) async {
            fitWindow(t, w, h, s);
            final seen = recordOverflows();
            await pumpHome(t, mode);
            // Premises: what makes the card widest is on screen.
            expect(find.text('Upper Body Strength and Conditioning'),
                findsOneWidget);
            expect(find.text('STREAK: 12 DAYS'), findsOneWidget);
            if (mode == CoachingMode.coachGuided) {
              expect(find.text('Coach Sam Rivera'), findsOneWidget);
            }
            expect(overflowsIn(t, seen, find.byType(HomeScreen)), isEmpty,
                reason: 'THE defect: Home overflowed at $w×${h.toInt()}, '
                    'text $s×');
            expectTextNotShrunk(t, find.byType(HomeScreen), s);
            // M17 · UX-52: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(HomeScreen));
          });
        }
      }
    }
  });

  // M17 · final review R2-F2: "This Week's Progress" is pressed on its words
  // and arrow (44 dp tall), not across the empty row up to the week's figure.
  // 860 dp in the test font is about a 430 dp phone in a real one: there the
  // words fit on one line, with room to their right.
  testWidgets("860 dp at 1x: This Week's Progress is pressed only on itself",
      (t) async {
    fitWindow(t, 860, 844, 1.0);
    await pumpHome(t, CoachingMode.selfGuided);
    final words = find.text("This Week's Progress");
    expect(words, findsOneWidget, reason: 'premise');
    final target = t.getRect(
        find.ancestor(of: words, matching: find.byType(GestureDetector)).first);
    final arrow = t.getRect(find.descendant(
        of: find.ancestor(of: words, matching: find.byType(Row)).first,
        matching: find.byIcon(Icons.chevron_right)));
    expect(target.right, lessThanOrEqualTo(arrow.right + 0.5),
        reason: 'THE defect: the target ran ${target.right - arrow.right} dp '
            'past its arrow');
    expect(target.height, greaterThanOrEqualTo(44), reason: 'still 44 dp');
  });

  group('what scrolling must not cost', () {
    testWidgets(
        'control: a 390×844 phone at normal text does not scroll, and '
        'the hero fills the space as before', (t) async {
      fitWindow(t, 390, 844, 1.0);
      await pumpHome(t, CoachingMode.selfGuided);
      expect(bodyScroll(t).position.maxScrollExtent, 0,
          reason: 'it all fits: Home is one screen, as designed');
      final hero = t.getSize(find.byType(Image).first);
      expect(hero.height, greaterThan(200),
          reason: 'the hero takes the room the rest leaves');
    });

    testWidgets(
        'control: at 430×932, normal text, the Begin button still sits '
        'beside the title', (t) async {
      // 430, not 390: the test font draws "Begin session" about twice as wide
      // as a real one, so at 390 it rightly goes under the title here.
      fitWindow(t, 430, 932, 1.0);
      await pumpHome(t, CoachingMode.selfGuided);
      final title =
          t.getRect(find.text('Upper Body Strength and Conditioning'));
      final start = t.getRect(find.text('Begin session'));
      expect(start.left, greaterThan(title.right - 1));
      expect((start.center.dy - title.center.dy).abs(), lessThan(30),
          reason: 'one line, as designed');
    });

    testWidgets('control: 430×932 at 1.3× still does not scroll', (t) async {
      fitWindow(t, 430, 932, 1.3);
      await pumpHome(t, CoachingMode.coachGuided);
      expect(bodyScroll(t).position.maxScrollExtent, 0);
    });

    testWidgets(
        '320×568 at 3×: the body scrolls to its last card, and the '
        'hero keeps a usable photo', (t) async {
      fitWindow(t, 320, 568, 3.0);
      await pumpHome(t, CoachingMode.selfGuided);
      final scroll = bodyScroll(t);
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      expect(t.getSize(find.byType(Image).first).height,
          greaterThanOrEqualTo(140));
      scroll.position.jumpTo(scroll.position.maxScrollExtent);
      await t.pump();
      final plan = t.getRect(find.text('My Plan'));
      expect(plan.bottom, lessThanOrEqualTo(568),
          reason: 'the last card can be reached');
    });

    testWidgets('with no session today the card still fits (Go to your plan)',
        (t) async {
      fitWindow(t, 320, 568, 1.0);
      final seen = recordOverflows();
      await pumpHome(t, CoachingMode.aiGuided, session: false);
      expect(find.text('Go to your plan'), findsOneWidget);
      expect(overflowsIn(t, seen, find.byType(HomeScreen)), isEmpty);
    });
  });
}
