import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_coach_postgrest.dart';

// Mission 16 · CK-1 — the client timeline's "First Check-In Submitted",
// "First Weight Logged" and "First Progress Photo".
//
// The coach's client page reads the NEWEST 4 check-ins, 10 weights and 6
// photos, and the timeline called the oldest row of each window the client's
// FIRST. For a client with a longer history that is false: a coach was told
// a check-in from last month was the client's first, and their starting
// weight was a recent one.
//
// The true first event, beyond the window, needs a read the page does not
// make today (a server field, or a second read that SEC7 does not allow —
// see cplus-run/mission16/ck1/). What the page CAN know, in the same single
// request per table, is whether its window holds the whole history: it asks
// for one row more than it shows. Only then does it name a first; otherwise
// it names none rather than a false one.
//
// Real `clientDetailProvider` over a fake PostgREST that applies `order` and
// `limit` as PostgREST does; the screen's other reads are overridden.
//
// HOW TO SEE IT FAIL: swap in the pre-mission-16 coach_ecosystem_provider.dart
// and client_detail_screen.dart (cplus-run/mission16/before_copies/ck1).

const _client = 'cl-ck1';

class _Server extends TwoCoachPostgrest {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await super.send(request);
    final q = request.url.queryParameters;
    if (request.method != 'GET' || request.url.path.startsWith('/auth/')) {
      return res;
    }
    final body = jsonDecode(await res.stream.bytesToString());
    Object? out = body;
    if (body is List) {
      final rows = [for (final r in body) Map<String, Object?>.from(r as Map)];
      final order = q['order'];
      if (order != null) {
        final keys = [
          for (final k in order.split(','))
            (k.split('.').first, k.contains('.desc'))
        ];
        rows.sort((a, b) {
          for (final (col, desc) in keys) {
            final c = '${a[col]}'.compareTo('${b[col]}');
            if (c != 0) return desc ? -c : c;
          }
          return 0;
        });
      }
      final offset = int.tryParse(q['offset'] ?? '') ?? 0;
      final limit = int.tryParse(q['limit'] ?? '') ?? rows.length;
      out = rows.skip(offset).take(limit).toList();
    }
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(out))), res.statusCode,
        request: request, headers: {'content-type': 'application/json'});
  }
}

/// Noon UTC: the page shows a log's LOCAL day, the same date at noon UTC in
/// every timezone within twelve hours of it.
String _day(int d) =>
    DateTime.utc(2026, 9, 1, 12).add(Duration(days: d)).toIso8601String();
String _date(int d) => _day(d).substring(0, 10);

void main() {
  late _Server server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    setFailureSink((_) {});
    await signInAs(memberA);
    server.seed('user_profiles', memberA, [
      {'id': _client, 'first_name': 'Alma', 'created_at': _day(0)}
    ]);
  });

  tearDown(resetFailureSink);

  /// [n] weekly check-ins, a week apart from day 7; the oldest is week 1.
  void checkins(int n) => server.seed('weekly_checkins', memberA, [
        for (var i = 1; i <= n; i++)
          {
            'id': 'wc-$i',
            'user_id': _client,
            'status': 'submitted',
            'week_start_date': _date(7 * i)
          }
      ]);

  /// [n] weights, a day apart from day 100; the oldest weighs 90.0 kg.
  void weights(int n) => server.seed('weight_logs', memberA, [
        for (var i = 0; i < n; i++)
          {
            'id': 'wl-$i',
            'user_id': _client,
            'logged_at': _day(100 + i),
            'weight_kg': 90.0 - i
          }
      ]);

  /// [n] progress photos (no stored file), a day apart from day 50.
  void photos(int n) => server.seed('progress_photo_logs', memberA, [
        for (var i = 0; i < n; i++)
          {'id': 'pp-$i', 'user_id': _client, 'logged_at': _day(50 + i)}
      ]);

  late ProviderContainer shown;

  Future<void> show(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    final c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      clientAssessmentProvider(_client).overrideWith((ref) async =>
          const ClientAssessment(ClientAssessmentStatus.loaded, {})),
      clientHasPaidPlanProvider(_client).overrideWith((ref) async => false),
      clientScheduleProvider(_client).overrideWith((ref) async => null),
      clientScoreProvider(_client).overrideWith((ref) async => null),
      myProgramsProvider
          .overrideWith((ref) async => const <Map<String, dynamic>>[]),
    ]);
    addTearDown(c.dispose);
    shown = c;
    c.listen(currentUserProvider, (_, __) {});
    await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
            home: ClientDetailScreen(
                clientId: _client, clientName: 'Alma', owner: memberA))));
    for (var i = 0;
        i < 40 && find.text('CLIENT TIMELINE').evaluate().isEmpty;
        i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('CLIENT TIMELINE'), findsOneWidget,
        reason: 'premise: the page loaded');
  }

  /// The date shown under the timeline event called [label].
  String? dateOf(WidgetTester t, String label) {
    final row = find
        .ancestor(of: find.text(label), matching: find.byType(Column))
        .first;
    final texts = t.widgetList<Text>(
        find.descendant(of: row, matching: find.byType(Text)));
    return texts.map((x) => x.data).whereType<String>().firstWhere(
        (s) => RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s),
        orElse: () => '');
  }

  group('a history longer than the page shows', () {
    testWidgets('no false "First Check-In Submitted"', (t) async {
      checkins(6); // the page shows 4
      await show(t);
      expect(find.text('First Check-In Submitted'), findsNothing,
          reason:
              'THE defect: the oldest of the newest 4 (week 3) was called the first');
      expect(find.text('Latest Check-In'), findsOneWidget,
          reason: 'the latest is still true');
      expect(dateOf(t, 'Latest Check-In'), _date(42));
    });

    testWidgets('no false "First Weight Logged"', (t) async {
      weights(12); // the page shows 10
      await show(t);
      expect(find.textContaining('First Weight Logged'), findsNothing,
          reason:
              'THE defect: a recent weight (80 kg) was called the starting weight');
      expect(find.text('Latest Weight: 79.0kg'), findsOneWidget);
    });

    testWidgets('no false "First Progress Photo"', (t) async {
      photos(8); // the page shows 6
      await show(t);
      expect(find.text('First Progress Photo'), findsNothing,
          reason:
              'THE defect: the oldest of the newest 6 was called the first photo');
    });
  });

  group('a history the page shows whole', () {
    testWidgets('the oldest check-in is the first', (t) async {
      checkins(3);
      await show(t);
      expect(find.text('First Check-In Submitted'), findsOneWidget);
      expect(dateOf(t, 'First Check-In Submitted'), _date(7));
    });

    testWidgets('exactly as many as the page shows: still the whole history',
        (t) async {
      checkins(4);
      weights(10);
      photos(6);
      await show(t);
      expect(dateOf(t, 'First Check-In Submitted'), _date(7));
      expect(find.text('First Weight Logged: 90.0kg'), findsOneWidget);
      expect(dateOf(t, 'First Progress Photo'), _date(50));
    });

    testWidgets('the oldest weight and photo are the first', (t) async {
      weights(3);
      photos(2);
      await show(t);
      expect(find.text('First Weight Logged: 90.0kg'), findsOneWidget);
      expect(dateOf(t, 'First Progress Photo'), _date(50));
    });

    testWidgets('no history: no first events', (t) async {
      await show(t);
      expect(find.text('First Check-In Submitted'), findsNothing);
      expect(find.textContaining('First Weight Logged'), findsNothing);
      expect(find.text('First Progress Photo'), findsNothing);
    });
  });

  group('the page reads as before', () {
    testWidgets('one request per history, and the same windows', (t) async {
      checkins(6);
      weights(12);
      photos(8);
      await show(t);
      for (final table in [
        'weekly_checkins',
        'weight_logs',
        'progress_photo_logs'
      ]) {
        expect(server.count('GET $table:$memberA'), 1,
            reason: '$table: SEC7 is unchanged');
      }
      expect(find.text('Latest Weight: 79.0kg'), findsOneWidget,
          reason: 'the newest weight is still the latest');
    });

    // Review of CK-1 (P3): the row read beyond the window only says whether
    // there is more; the page's lists — photos signed and counted, weights
    // for Total Change, check-ins averaged — hold the window, never more.
    testWidgets('the lists the page uses hold the window, not the extra row',
        (t) async {
      checkins(6);
      weights(12);
      photos(8);
      await show(t);
      final detail = shown.read(clientDetailProvider(_client)).requireValue;
      expect(detail['weekly_checkins'], hasLength(kClientPageCheckins));
      expect(detail['weight_logs'], hasLength(kClientPageWeights));
      expect(detail['progress_photos'], hasLength(kClientPagePhotos));
      expect(kClientPageCheckins, 4, reason: 'the windows the page always had');
      expect(kClientPageWeights, 10);
      expect(kClientPagePhotos, 6);
    });
  });

  // M18 · NP-8 (sweep NUTRITION_PROGRESS_DEEP): the timeline and the weigh-in
  // list printed `weight_kg` raw — "72kg" for a whole number, "80.09 kg" for a
  // drag-logged one — while the same page's header and stats use one decimal.
  // HOW TO SEE IT FAIL: restore client_detail_screen.dart from
  // cplus-run/mission18/before_copies/np8/.
  testWidgets('NP-8: weights read to one decimal on the timeline and list',
      (t) async {
    server.seed('weight_logs', memberA, [
      {
        'id': 'wl-0',
        'user_id': _client,
        'logged_at': _day(101),
        'weight_kg': 80.09
      },
      {
        'id': 'wl-1',
        'user_id': _client,
        'logged_at': _day(100),
        'weight_kg': 72
      },
    ]);
    await show(t);
    expect(find.text('First Weight Logged: 72.0kg'), findsOneWidget,
        reason: 'THE defect: "72kg"');
    expect(find.text('Latest Weight: 80.1kg'), findsOneWidget,
        reason: 'THE defect: "80.09kg"');
    await t.tap(find.text('Progress'));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('80.1 kg'), findsOneWidget,
        reason: 'THE defect: the weigh-in list printed "80.09 kg"');
    expect(find.text('72.0 kg'), findsOneWidget,
        reason: 'THE defect: the weigh-in list printed "72 kg"');
  });
}
