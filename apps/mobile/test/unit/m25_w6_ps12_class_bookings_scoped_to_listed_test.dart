import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · PS-I4-12 (REVIEW_I4_PAGINATION_STORAGE §1 I4-12): the
// class list's Booked / Waitlisted flags came from EVERY confirmed or
// waitlisted booking the member ever made, in one unordered, unpaged read.
// PostgREST cuts it at 1000 rows (`max_rows`): past that, an upcoming class
// the member HAD booked could show "Book". The read now asks only about the
// classes just listed (at most 40), so it cannot reach the cap.
//
// MOCKED: support/coach_tools_server.dart (the real auth client, A signed in)
// with `class_bookings` answered as PostgREST would: the `class_id=in.(...)`
// filter applied when sent, and at most 1000 rows.
// HOW TO SEE IT FAIL: live_class_service.dart from
// cplus-run/mission25/impl/W6/before/ (logs/PS-I4-12_before.log).

class _Server extends CoachToolsServer {
  List<Map<String, Object?>> bookings = [];

  @override
  void reset() {
    super.reset();
    bookings = [];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (!u.path.endsWith('/class_bookings') || request.method != 'GET') {
      return super.send(request);
    }
    log.add(Sent('GET', u.path, Uri.decodeFull(u.query), '',
        TwoMemberPostgrest.who(request)));
    final f = u.queryParameters['class_id'];
    final Set<String>? only = switch (f) {
      null => null,
      final f => f
          .substring(4, f.length - 1)
          .split(',')
          .map((s) => s.replaceAll('"', ''))
          .toSet(),
    };
    final rows = [
      for (final b in bookings)
        if (only == null || only.contains(b['class_id'])) b
    ].take(1000).toList();
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(rows))), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

Map<String, Object?> _class(String id) => {
      'id': id,
      'title': 'Class $id',
      'type': 'hiit',
      'scheduled_at':
          DateTime.now().toUtc().add(const Duration(days: 1)).toIso8601String(),
      'duration_minutes': 45,
      'max_capacity': 20,
      'current_enrolled': 3,
      'status': 'scheduled',
    };

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    await signInAs(memberA);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// 1,200 old bookings of past classes, then the member's bookings of the
  /// listed classes: rows 1,201 onwards, which a capped read never returns.
  void arrange() {
    server.tables['classes'] = [_class('up-1'), _class('up-2'), _class('up-3')];
    server.bookings = [
      for (var i = 0; i < 1200; i++)
        {'class_id': 'past-$i', 'status': 'confirmed'},
      {'class_id': 'up-1', 'status': 'confirmed'},
      {'class_id': 'up-2', 'status': 'waitlisted'},
    ];
  }

  test(
      'THE defect: past 1,000 bookings, an upcoming class the member booked '
      'is Booked, and one she is waitlisted for is Waitlisted', () async {
    arrange();
    final list = await LiveClassService().getUpcomingClasses();
    expect({
      for (final c in list) c.id: (c.isBooked, c.isWaitlisted)
    }, {
      'up-1': (true, false),
      'up-2': (false, true),
      'up-3': (false, false),
    }, reason: 'PS-I4-12: read from the first 1000 of every booking ever');
    expect(reported, isEmpty);
  });

  test('the bookings read asks only about the classes listed, as A', () async {
    arrange();
    await LiveClassService().getUpcomingClasses();
    final read = server.log.where((s) => s.table == 'class_bookings').single;
    expect(read.who, memberA);
    expect(read.query, contains('class_id=in.'));
    for (final id in ['up-1', 'up-2', 'up-3']) {
      expect(read.query, contains(id));
    }
    expect(read.query, contains('user_id=eq.$memberA'));
    expect(read.query, contains('status=in.'));
  });

  test('control: no class listed, no bookings read', () async {
    server.tables['classes'] = [];
    expect(await LiveClassService().getUpcomingClasses(), isEmpty);
    expect(server.log.where((s) => s.table == 'class_bookings'), isEmpty);
  });
}
