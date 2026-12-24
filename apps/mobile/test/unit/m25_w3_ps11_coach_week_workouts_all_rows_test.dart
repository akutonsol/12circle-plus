import 'dart:convert';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/coach_dashboard_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';
import '../support/two_member_postgrest.dart' show signInAs;

// Mission 25 · W3 · PS-I4-11 (REVIEW_I4_PAGINATION_STORAGE I4-11): the coach
// Overview's "workouts this week" (and each client card's count, and the
// Workouts tab) came from ONE unpaged read of every client's completed
// sessions this week.
//
// PostgREST answers at most `max_rows` (1000) rows to one request, without an
// error. A coach whose clients completed 1,001 or more sessions this week
// (about 145 clients x 7) read 1000, and the rows dropped were whichever came
// last in `completed_at` order, so per-client counts lost some clients'
// sessions entirely. The read is now paged with `readAllRows`, `id` selected
// and ordered last, as at the other call sites.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart) whose
// `workout_sessions` answer is the hosted one's shape: at most 1000 rows per
// request, honouring the user_id / status / completed_at filters, order,
// offset and limit, and only the selected columns.
// HOW TO SEE IT FAIL: coach_dashboard_screen.dart from
// cplus-run/mission25/impl/W3/before/ (logs/PS-I4-11_before.log).
//
// REVIEW_W3 F4 (added): the pages after the first are asked only while the
// coach who started the read is still signed in, as the other paged coach
// reads do (coach_triage_provider `_stillMine`, compliance_service; M24 ·
// M22-C08-F6). Page 1 is held while coach B signs in, or the coach signs
// out: no page 2 goes out, as B or as nobody. HOW TO SEE F4 FAIL:
// coach_dashboard_screen.dart from cplus-run/mission25/impl/W3/after_v1/
// (logs/PS-I4-11_F4_before.log).

const _uid = '00000000-0000-4000-8000-0000000c3511';
const _uidB = '00000000-0000-4000-8000-0000000c35b1';
const _maxRows = 1000;

/// Whose token a request carried: the JWT's `sub`, or 'anon'.
String _who(http.BaseRequest r) {
  final auth = r.headers['Authorization'] ?? r.headers['authorization'] ?? '';
  final parts = auth.replaceFirst('Bearer ', '').split('.');
  if (parts.length != 3) return 'anon';
  try {
    final claims =
        jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))))
            as Map;
    return '${claims['sub'] ?? 'anon'}';
  } on FormatException {
    return 'anon';
  }
}

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  final sessions = <Map<String, Object?>>[];

  /// Each `workout_sessions` read: its query, and `who` asked.
  final queries = <Map<String, String>>[];

  /// Runs before a `workout_sessions` page at [offset] is answered.
  Future<void> Function(int offset)? onPage;

  @override
  void reset() {
    super.reset();
    sessions.clear();
    queries.clear();
    onPage = null;
    reads['coach_client_relationships'] = [
      {'client_id': 'client-a'},
      {'client_id': 'client-b'},
    ];
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (!u.path.endsWith('/rest/v1/workout_sessions') ||
        request.method != 'GET') {
      return super.send(request);
    }
    final q = u.queryParameters;
    queries.add({...q, 'who': _who(request)});
    await onPage?.call(int.tryParse(q['offset'] ?? '') ?? 0);
    final inUsers = q['user_id']!;
    final users = inUsers
        .substring('in.('.length, inUsers.length - 1)
        .split(',')
        .map((s) => s.replaceAll('"', ''))
        .toSet();
    final from = DateTime.parse(q['completed_at']!.substring('gte.'.length));
    var rows = [
      for (final s in sessions)
        if (users.contains(s['user_id']) &&
            'eq.${s['status']}' == q['status'] &&
            !DateTime.parse(s['completed_at'] as String).isBefore(from))
          s
    ];
    final order = q['order'];
    if (order != null) {
      final keys = order.split(',').map((k) => k.split('.')).toList();
      rows.sort((a, b) {
        for (final k in keys) {
          final c = '${a[k[0]]}'.compareTo('${b[k[0]]}');
          if (c != 0) return k.contains('desc') ? -c : c;
        }
        return 0;
      });
    }
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    final limit = int.tryParse(q['limit'] ?? '') ?? _maxRows;
    rows = rows.skip(offset).take(limit < _maxRows ? limit : _maxRows).toList();
    final cols = (q['select'] ?? '*').split(',').map((c) => c.trim()).toSet();
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode([
          for (final r in rows)
            {
              for (final e in r.entries)
                if (cols.contains('*') || cols.contains(e.key)) e.key: e.value
            }
        ]))),
        200,
        request: request,
        headers: {'content-type': 'application/json'});
  }
}

/// M25 · FIX6 · M25-FIN-07 / TIA-12(b): the fixtures here and the code under
/// test each take their own `DateTime.now()` (the coach's week read has no clock
/// seam), so a local midnight between the two moves "today" (and, on a
/// Monday, "this week") under one of them: a false failure, never a false
/// pass. A test does not start within [_margin] of a local midnight: it waits
/// until just after it. Nothing is skipped.
const _margin = Duration(seconds: 15);
Future<void> _clearOfMidnight() async {
  final now = DateTime.now();
  final left = DateTime(now.year, now.month, now.day + 1).difference(now);
  if (left < _margin) {
    await Future<void>.delayed(left + const Duration(seconds: 1));
  }
}

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() async {
    // The F4 cases sign coach B in or sign out; each starts as the coach.
    if (Supabase.instance.client.auth.currentUser?.id != _uid) {
      await restoreSeededSession(server);
    }
    server.reset();
    await _clearOfMidnight();
  });

  String pad(int i) => i.toString().padLeft(5, '0');

  /// A session [user] completed at [at].
  Map<String, Object?> session(int i, String user, DateTime at) => {
        'id': 'ses-${pad(i)}',
        'user_id': user,
        'workout_title': 'W$i',
        'status': 'completed',
        'duration_seconds': 1800,
        'completed_at': at.toUtc().toIso8601String(),
      };

  /// Now, or, in the first seconds of a week, a little after its start: the
  /// sessions below are a few seconds before this, and all in this week.
  DateTime base() {
    final now = DateTime.now();
    final start = localWeekStart(now).add(const Duration(seconds: 10));
    return now.isBefore(start) ? start : now;
  }

  Future<List<Map<String, dynamic>>> read() async {
    final c = ProviderContainer(overrides: [
      // The provider follows workout_sessions live; no realtime socket here.
      tableTickerProvider.overrideWith((ref, table) => Stream.value(0)),
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(clientWorkoutLogsProvider, (_, __) {});
    return c.read(clientWorkoutLogsProvider.future);
  }

  /// Within this week whatever day it is: the last few seconds. Client A's
  /// 1,000 newest; client B's 100 a little earlier, so a single read
  /// (newest first, cut at 1000) never returns any of B's.
  void fill1100() {
    final now = base();
    for (var i = 0; i < 1000; i++) {
      server.sessions.add(session(
          i, 'client-a', now.subtract(Duration(milliseconds: 1000 - i))));
    }
    for (var i = 1000; i < 1100; i++) {
      server.sessions.add(session(
          i, 'client-b', now.subtract(Duration(milliseconds: 3000 - i))));
    }
  }

  test(
      '1,100 sessions this week, client B\'s 100 the oldest: every one is '
      'read', () async {
    fill1100();
    final now = base();
    // Not this coach's client, or not completed: never read.
    server.sessions
      ..add(session(5000, 'someone-else', now))
      ..add({...session(5001, 'client-a', now), 'status': 'abandoned'});

    final rows = await read();
    expect(rows, hasLength(1100),
        reason: 'THE defect: the week stopped at the first 1000 rows');
    expect(rows.where((r) => r['user_id'] == 'client-b'), hasLength(100),
        reason: 'THE defect: client B\'s sessions were the rows dropped, so '
            'its card read 0 workouts this week');
    expect(rows.map((r) => r['user_id']).toSet(), {'client-a', 'client-b'});
    expect(server.queries, hasLength(2),
        reason: 'a full page, then a short one');
    for (final q in server.queries) {
      expect(q['order']!.split(',').first, startsWith('completed_at.desc'),
          reason: 'newest first, as before');
      expect(q['order']!.split(',').last, startsWith('id.'),
          reason: 'pages are ordered by a unique key last, or they overlap '
              'or skip');
      expect(q['select']!.split(',').map((c) => c.trim()), contains('id'),
          reason: 'the id is read, so a repeated page is seen');
    }
  });

  test('control: a few sessions read as before, newest first, in one request',
      () async {
    final now = base();
    server.sessions
      ..add(session(1, 'client-a', now.subtract(const Duration(seconds: 3))))
      ..add(session(2, 'client-b', now.subtract(const Duration(seconds: 1))));
    final rows = await read();
    expect(rows.map((r) => r['workout_title']), ['W2', 'W1']);
    expect(rows.first['duration_minutes'], 30,
        reason: 'still mapped through sessionAsWorkoutLog');
    expect(server.queries, hasLength(1));
  });

  for (final (what, change) in [
    ('coach B signs in', () => signInAs(_uidB)),
    (
      'the coach signs out',
      () => Supabase.instance.client.auth.signOut(scope: SignOutScope.local)
    ),
  ]) {
    test('REVIEW_W3 F4 · $what while page 1 is answered: no page 2 goes out',
        () async {
      fill1100();
      var once = false;
      server.onPage = (offset) async {
        if (offset == 0 && !once) {
          once = true;
          await change();
        }
      };
      Object? thrown;
      try {
        await read();
      } catch (e) {
        thrown = e;
      }
      expect(once, isTrue, reason: 'premise: page 1 was asked');
      expect(server.queries.first['who'], _uid,
          reason: 'premise: page 1 was asked as the coach');
      expect(server.queries.map((q) => q['offset']), ['0'],
          reason: 'THE defect (F4): page 2 went out after the account had '
              'changed, with the last coach\'s client ids');
      expect(server.queries.where((q) => q['who'] != _uid), isEmpty,
          reason: 'nothing is asked as the next account, or as nobody');
      expect('$thrown', contains('signed-in account changed'),
          reason: 'the read stops, as the other paged coach reads do');
    });
  }

  test('control (F4): no change, every page is asked as the coach', () async {
    fill1100();
    final rows = await read();
    expect(rows, hasLength(1100));
    expect(server.queries.map((q) => q['offset']), ['0', '1000']);
    expect(server.queries.map((q) => q['who']).toSet(), {_uid});
  });
}
