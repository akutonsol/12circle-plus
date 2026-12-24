// Mission 24 · Item 3 · E · M23-CO-S5 · Weekly Review: a client picked
// before a failed or changed roster read still drove "Generate review".
//
// weekly_review_screen.dart keeps the picked client in `_clientId`. When the
// roster (coachClientsProvider) read again and failed, the CLIENT picker gave
// way to "Couldn't load your clients" (M23 C-14), and when it read again
// without that client, no chip showed the pick — but `_clientId` survived
// both, and "Generate review" sent create_weekly_review for it. The pick now
// counts only while the roster on screen lists it; otherwise it is cleared
// and the screen's existing "Pick a program and client." answers.
//
// Harness: m23_p3_c14_weekly_review_roster_failure_test.dart's (the real
// screen, signed in as a coach over the row-checking PostgREST) with the
// roster overridden per read; a test provider the roster watches makes it
// read again the way a watched dependency does. The PostgREST also answers
// the create_weekly_review RPC and keeps what it was sent. MOCKED.
// HOW TO SEE IT FAIL: weekly_review_screen.dart from
// cplus-run/mission24/impl/I3_DE/before/ — the RPC is sent for "c1".
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/presentation/weekly_review_screen.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart'
    show coachClientsProvider;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000cc245';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// The p_subject of every create_weekly_review sent.
  final reviewsFor = <Object?>[];

  @override
  void reset() {
    super.reset();
    reviewsFor.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rest/v1/rpc/create_weekly_review')) {
      final body = jsonDecode((request as http.Request).body) as Map;
      reviewsFor.add(body['p_subject']);
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'status': 'no_feedback'}))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

/// Bumped to make the roster read again, as a watched dependency would.
final _rosterTick = StateProvider<int>((ref) => 0);

const _sam = {'id': 'c1', 'first_name': 'Sam'};
const _alex = {'id': 'c2', 'first_name': 'Alex'};
const _prompt = 'Pick a program and client.';

void main() {
  final server = _Server();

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

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
    }
  }

  /// Opens Weekly Review; each roster read takes the next answer (an
  /// exception is thrown, anything else is the roster). Picks the program
  /// and Sam.
  Future<void> openAndPickSam(WidgetTester t, List<Object> answers) async {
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
          ref.watch(_rosterTick);
          final a = answers[read++];
          if (a is Exception) throw a;
          return a as List<Map<String, dynamic>>;
        }),
      ],
      child: const MaterialApp(home: WeeklyReviewScreen()),
    ));
    await settle(t);
    expect(find.text('Strength block'), findsOneWidget, reason: 'premise');
    expect(find.text('Sam'), findsOneWidget, reason: 'premise');
    await t.tap(find.text('Strength block'));
    await settle(t);
    await t.tap(find.text('Sam'));
    await settle(t);
  }

  Future<void> readRosterAgain(WidgetTester t) async {
    ProviderScope.containerOf(t.element(find.byType(WeeklyReviewScreen)))
        .read(_rosterTick.notifier)
        .state++;
    await settle(t);
  }

  Future<void> generate(WidgetTester t) async {
    await t.tap(find.text('Generate review'));
    await settle(t);
  }

  testWidgets(
      'the roster read fails after Sam was picked: nothing is generated for '
      'him', (t) async {
    await openAndPickSam(t, [
      [_sam],
      Exception('offline'),
    ]);
    await readRosterAgain(t);
    expect(find.text("Couldn't load your clients"), findsOneWidget,
        reason: 'premise: the picker gave way to the failure card');
    await generate(t);
    expect(server.reviewsFor, isEmpty,
        reason: 'THE defect: the review was built for a client the screen '
            'no longer shows');
    expect(find.text(_prompt), findsOneWidget);
  });

  testWidgets(
      'the roster reads again without Sam: nothing is generated for him',
      (t) async {
    await openAndPickSam(t, [
      [_sam],
      [_alex],
    ]);
    await readRosterAgain(t);
    expect(find.text('Alex'), findsOneWidget, reason: 'premise');
    expect(find.text('Sam'), findsNothing, reason: 'premise');
    await generate(t);
    expect(server.reviewsFor, isEmpty,
        reason: 'THE defect: the review was built for a client no longer on '
            'the roster');
    expect(find.text(_prompt), findsOneWidget);
  });

  testWidgets(
      'the pick is cleared, not hidden: when the roster loads again with Sam, '
      'he is not picked', (t) async {
    await openAndPickSam(t, [
      [_sam],
      Exception('offline'),
      [_sam, _alex],
    ]);
    await readRosterAgain(t);
    expect(find.text("Couldn't load your clients"), findsOneWidget,
        reason: 'premise');
    await readRosterAgain(t);
    expect(find.text('Sam'), findsOneWidget, reason: 'premise');
    await generate(t);
    expect(server.reviewsFor, isEmpty,
        reason: 'a pick made before the failure is not reused unseen');
    expect(find.text(_prompt), findsOneWidget);
  });

  testWidgets('control: the roster reads again with Sam — generated for him',
      (t) async {
    await openAndPickSam(t, [
      [_sam],
      [_sam, _alex],
    ]);
    await readRosterAgain(t);
    await generate(t);
    expect(server.reviewsFor, ['c1']);
    expect(find.text(_prompt), findsNothing);
  });

  testWidgets('control: the roster unchanged — generated for Sam', (t) async {
    await openAndPickSam(t, [
      [_sam],
    ]);
    await generate(t);
    expect(server.reviewsFor, ['c1']);
    expect(find.text(_prompt), findsNothing);
  });
}
