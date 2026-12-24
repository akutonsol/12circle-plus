// Mission 24 · Item 3 · batch FIKD · REVIEW_I3_DE DE-3 · Weekly Review: a
// "Generate review" tap in the frame before the rebuild used a stale pick.
//
// M23-CO-S5 (I3_DE) clears the picked client in build once the roster on
// screen no longer lists it. Between the roster read completing (without
// the client) and the next frame's build, `_clientId` still held the old
// pick, and a tap delivered in that frame sent create_weekly_review for a
// client the roster had just dropped. `_generate` now asks the same
// question of the roster as it stands when tapped.
//
// Harness: m24_i3_co_s5_weekly_review_stale_client_test.dart's (the real
// screen, signed in as a coach over the row-checking PostgREST, the roster
// overridden per read). The second roster read waits on the test, and the
// tap is the button's own callback, fired with no frame in between. MOCKED.
// HOW TO SEE IT FAIL: weekly_review_screen.dart from
// cplus-run/mission24/impl/I3_FIKD/before/ — the RPC is sent for "c1".
import 'dart:async';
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

  /// Lets every pending microtask run (the roster's future completing and
  /// Riverpod taking its value), with no frame.
  Future<void> noFrame() async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.value();
    }
  }

  /// Opens Weekly Review: the roster's first read is [_sam], each later one
  /// waits for [later]. Picks the program and Sam.
  Future<ProviderContainer> openAndPickSam(
      WidgetTester t, Completer<List<Map<String, dynamic>>> later) async {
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
          if (read++ == 0) return [_sam];
          return later.future;
        }),
      ],
      child: const MaterialApp(home: WeeklyReviewScreen()),
    ));
    await settle(t);
    await t.tap(find.text('Strength block'));
    await settle(t);
    await t.tap(find.text('Sam'));
    await settle(t);
    return ProviderScope.containerOf(
        t.element(find.byType(WeeklyReviewScreen)));
  }

  /// The roster reads again: one frame starts the read (the pick is kept
  /// while it loads), then it completes with [rows] and NO frame follows.
  Future<void> rosterReadsAgainNoFrame(
      WidgetTester t,
      ProviderContainer c,
      Completer<List<Map<String, dynamic>>> later,
      List<Map<String, dynamic>> rows) async {
    c.read(_rosterTick.notifier).state++;
    await t.pump();
    expect(c.read(coachClientsProvider).isLoading, isTrue,
        reason: 'premise: the re-read is in flight');
    later.complete(rows);
    await noFrame();
    expect(c.read(coachClientsProvider).valueOrNull, rows,
        reason: 'premise: the roster has its new answer');
    // While it read, the screen showed its loading arm (no CLIENT chips);
    // the new roster is not drawn until a frame is built.
    expect(find.text('Alex'), findsNothing,
        reason: 'premise: no frame has been built since');
  }

  /// "Generate review"'s own callback: a tap delivered before the frame.
  void tapGenerateNow(WidgetTester t) => t
      .widget<GestureDetector>(find
          .ancestor(
              of: find.text('Generate review'),
              matching: find.byType(GestureDetector))
          .first)
      .onTap!();

  testWidgets(
      'THE defect: the roster drops Sam and Generate is tapped before the '
      'next frame: nothing is generated for him', (t) async {
    final later = Completer<List<Map<String, dynamic>>>();
    final c = await openAndPickSam(t, later);
    await rosterReadsAgainNoFrame(t, c, later, [_alex]);
    tapGenerateNow(t);
    await settle(t);
    expect(server.reviewsFor, isEmpty,
        reason: 'THE defect: the review was built for the client the roster '
            'had just dropped');
    expect(find.text(_prompt), findsOneWidget,
        reason: 'the existing prompt answers, as when nothing is picked');
    expect(find.text('Sam'), findsNothing);
  });

  testWidgets(
      'THE defect: the roster read fails and Generate is tapped before the '
      'next frame: nothing is generated', (t) async {
    final later = Completer<List<Map<String, dynamic>>>();
    final c = await openAndPickSam(t, later);
    c.read(_rosterTick.notifier).state++;
    await t.pump();
    later.completeError(Exception('offline'));
    await noFrame();
    expect(c.read(coachClientsProvider).hasError, isTrue, reason: 'premise');
    expect(find.text("Couldn't load your clients"), findsNothing,
        reason: 'premise: no frame has been built since');
    tapGenerateNow(t);
    await settle(t);
    expect(server.reviewsFor, isEmpty, reason: 'THE defect');
    expect(find.text(_prompt), findsOneWidget);
  });

  testWidgets(
      'control: the roster reads again WITH Sam and Generate is tapped '
      'before the next frame: generated for him', (t) async {
    final later = Completer<List<Map<String, dynamic>>>();
    final c = await openAndPickSam(t, later);
    await rosterReadsAgainNoFrame(t, c, later, [_sam, _alex]);
    tapGenerateNow(t);
    await settle(t);
    expect(server.reviewsFor, ['c1']);
    expect(find.text(_prompt), findsNothing);
  });

  testWidgets('control: Generate while the re-read is in flight keeps Sam',
      (t) async {
    final later = Completer<List<Map<String, dynamic>>>();
    final c = await openAndPickSam(t, later);
    c.read(_rosterTick.notifier).state++;
    await t.pump();
    expect(c.read(coachClientsProvider).isLoading, isTrue, reason: 'premise');
    tapGenerateNow(t);
    await settle(t);
    expect(server.reviewsFor, ['c1'],
        reason: 'a roster still loading keeps the pick, as build does');
    later.complete([_sam]);
    await settle(t);
  });
}
