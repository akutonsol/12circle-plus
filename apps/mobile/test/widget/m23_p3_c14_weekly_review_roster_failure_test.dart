// Mission 23 · P3 · C-14 · Weekly Review hid a failed roster read.
//
// weekly_review_screen.dart drew `coachClientsProvider`'s error arm as
// `SizedBox.shrink()`: when the roster did not load, the CLIENT picker was
// simply missing, with nothing said and no way to ask again, and "Generate
// review" could not be used. It now says so with the app's SectionLoadFailure
// ("Couldn't load your clients" and Try again), as the programs picker of the
// same screen does, and keeps the card, busy, while the retry is in flight.
//
// Harness: m17_coach_review_failures_test.dart's (the real screen, signed in
// as a coach over the row-checking PostgREST), with `coachClientsProvider`
// overridden to fail and then answer. MOCKED.
// HOW TO SEE IT FAIL: the worktree's weekly_review_screen.dart
// (logs/C-14_before.log).
import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000cc014';

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.reads['workout_programs'] = [
      {'id': 'p1', 'name': 'Strength block', 'coach_id': _uid},
    ];
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  /// Each roster read takes the next answer: an exception is thrown, a
  /// Completer is waited on, anything else is the roster.
  Future<void> pump(WidgetTester t, List<Object> answers) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    var read = 0;
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
          id: _uid,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-11-01T00:00:00Z',
        )),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        coachClientsProvider.overrideWith((ref) async {
          final a = answers[read++];
          if (a is Exception) throw a;
          if (a is Completer<List<Map<String, dynamic>>>) return a.future;
          return a as List<Map<String, dynamic>>;
        }),
      ],
      child: const MaterialApp(home: WeeklyReviewScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Strength block'), findsOneWidget, reason: 'premise');
  }

  const roster = [
    {'id': 'c1', 'first_name': 'Sam'},
  ];

  testWidgets('a failed roster read is said, with Try again', (t) async {
    await pump(t, [Exception('offline')]);
    expect(find.text("Couldn't load your clients"), findsOneWidget,
        reason: 'THE defect: the CLIENT picker was simply missing');
    expect(find.text(_otherwiseHint), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Try again'), findsOneWidget);
    expect(find.text('CLIENT'), findsNothing);
  });

  testWidgets('Try again reads the roster again; it shows when it loads',
      (t) async {
    final held = Completer<List<Map<String, dynamic>>>();
    await pump(t, [Exception('offline'), held]);
    await t.tap(find.widgetWithText(TextButton, 'Try again'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 50));
    // In flight: the card stays, busy (no second tap), not a blank.
    expect(find.text("Couldn't load your clients"), findsOneWidget,
        reason: 'the card stays while the retry is in flight');
    expect(t.widget<TextButton>(find.byType(TextButton)).onPressed, isNull,
        reason: 'busy: the retry cannot double fire');
    held.complete(roster);
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text("Couldn't load your clients"), findsNothing);
    expect(find.text('CLIENT'), findsOneWidget);
    expect(find.text('Sam'), findsOneWidget);
  });

  testWidgets('control: a roster that loads shows the CLIENT picker',
      (t) async {
    await pump(t, [roster]);
    expect(find.text('CLIENT'), findsOneWidget);
    expect(find.text('Sam'), findsOneWidget);
    expect(find.textContaining("Couldn't load"), findsNothing);
  });
}

// SectionLoadFailure.otherwiseHint, spelled here so this file asserts the
// words a coach sees, not only the constant.
const _otherwiseHint =
    'Try again in a moment. If it keeps happening, contact support.';
