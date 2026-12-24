import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/data/vendor_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6 · PS-I4-10 (REVIEW_I4_PAGINATION_STORAGE §1 I4-10): the
// host's attendee list (and the portal's Registered / Checked in / Pending
// figures counted from it) came from ONE read of `event_registrations`, which
// PostgREST cuts at 1000 rows (`max_rows`) without a sign. Newest first, so an
// event with 1,200 registrations lost its 200 EARLIEST registrants. The
// profiles were then asked for in one `in.(...)` of up to 1000 ids.
//
// Now the registrations are read a page at a time (readAllRows: same columns,
// same newest-first order, `id` last as its unique tie-break), and the
// profiles 100 ids per request (W6b · REVIEW_W6 F5: 200 was ~9.1 kB of
// request target; m25_w6b_f5_vendor_profile_url_length_test measures it).
// The owner check (P0-FL-59a) is made before
// every later page and every profile request, as it was before the profiles.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A and B)
// with `event_registrations` paged by `offset` / `limit` and capped at 1000 as
// PostgREST does, and `event_attendee_profiles` answering the ids asked for.
// HOW TO SEE IT FAIL: vendor_service.dart from
// cplus-run/mission25/impl/W6/before/ (logs/PS-I4-10_before.log).

class _Server extends CoachToolsServer {
  List<Map<String, Object?>> registrations = [];
  final profileAsks = <int>[];

  /// Runs once, before the first registrations page is answered.
  Future<void> Function()? onFirstPage;

  @override
  void reset() {
    super.reset();
    registrations = [];
    profileAsks.clear();
    onFirstPage = null;
  }

  http.StreamedResponse _rows(http.BaseRequest r, Object body) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    final table = u.path.split('/').last;
    if (!u.path.startsWith('/rest/') || request.method != 'GET') {
      return super.send(request);
    }
    if (table == 'event_registrations') {
      log.add(Sent('GET', u.path, Uri.decodeFull(u.query), '',
          TwoMemberPostgrest.who(request)));
      final first = onFirstPage;
      onFirstPage = null;
      if (first != null) await first();
      final offset = int.parse(u.queryParameters['offset'] ?? '0');
      final limit = int.parse(u.queryParameters['limit'] ?? '1000');
      return _rows(
          request,
          registrations
              .skip(offset)
              .take(limit < 1000 ? limit : 1000)
              .toList());
    }
    if (table == 'event_attendee_profiles') {
      log.add(Sent('GET', u.path, Uri.decodeFull(u.query), '',
          TwoMemberPostgrest.who(request)));
      final f = u.queryParameters['id']!;
      // postgrest-dart sends each id in double quotes: in.("a","b").
      final ids = [
        for (final s in f.substring(4, f.length - 1).split(','))
          s.replaceAll('"', '')
      ];
      profileAsks.add(ids.length);
      return _rows(request, [
        for (final id in ids) {'id': id, 'first_name': 'P$id'}
      ]);
    }
    return super.send(request);
  }
}

String _uid(int i) =>
    '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}';

/// [n] registrations, newest first (the order the read asks for).
List<Map<String, Object?>> _regs(int n) => [
      for (var i = n - 1; i >= 0; i--)
        {
          'id': 'r$i',
          'status': 'confirmed',
          'checked_in_at': i.isEven ? '2026-12-01T10:00:00Z' : null,
          'registered_at': DateTime.utc(2026, 11, 1)
              .add(Duration(minutes: i))
              .toIso8601String(),
          'user_id': _uid(i),
          'paid': true,
        }
    ];

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await signInAs(memberA);
  });
  tearDown(resetFailureSink);

  Iterable<Sent> to(String table) => server.log.where((s) => s.table == table);

  test(
      'THE defect: 1,200 registrations — all 1,200 are listed, each with its '
      'profile, the earliest included', () async {
    server.registrations = _regs(1200);
    final list = await VendorService().getRegistrations('e1', owner: memberA);
    expect(list, hasLength(1200),
        reason: 'PS-I4-10: cut at 1000; the 200 earliest were missing');
    expect(list.map((r) => r['id']).toSet(), hasLength(1200));
    expect(list.last['id'], 'r0', reason: 'newest first, as before');
    expect(list.where((r) => r['checked_in_at'] != null), hasLength(600));
    expect(
        list.every((r) =>
            (r['user_profiles'] as Map)['first_name'] == 'P${r['user_id']}'),
        isTrue);
    expect(to('event_registrations').map((s) => s.who), [memberA, memberA]);
    expect(reported, isEmpty);
  });

  // W6b: lead-directed (REVIEW_W6 F5): the chunk is now 100 ids.
  test('no profile request asks for more than 100 ids', () async {
    server.registrations = _regs(1200);
    await VendorService().getRegistrations('e1', owner: memberA);
    expect(server.profileAsks, List.filled(12, 100),
        reason: 'PS-I4-10: one in.(...) of up to 1000 ids');
  });

  test('the same order and columns as before, with id as the tie-break',
      () async {
    server.registrations = _regs(3);
    await VendorService().getRegistrations('e1', owner: memberA);
    final q = to('event_registrations').single.query;
    expect(q,
        contains('select=id,status,checked_in_at,registered_at,user_id,paid'));
    expect(q, contains('order=registered_at.desc'));
    expect(q, contains('event_id=eq.e1'));
    // M25 · FIX6 · TIA-07: the tie-break itself. Without a unique key last,
    // rows that tie on registered_at can be skipped across pages (FIX4's
    // de-duplication covers only an overlap). The checks above passed with
    // no `id` order at all.
    final order = RegExp(r'(?:^|&)order=([^&]*)').firstMatch(q)?.group(1);
    expect(order, isNotNull, reason: 'premise: the read is ordered');
    final keys = order!.split(',');
    expect(keys.first, startsWith('registered_at.desc'),
        reason: 'registered_at first, newest first, as before');
    expect(keys.last, startsWith('id.'), reason: 'and id last, the tie-break');
  });

  test('control: a small event is one read of each, as before', () async {
    server.registrations = _regs(5);
    final list = await VendorService().getRegistrations('e1', owner: memberA);
    expect(list.map((r) => r['id']), ['r4', 'r3', 'r2', 'r1', 'r0']);
    expect(to('event_registrations'), hasLength(1));
    expect(server.profileAsks, [5]);
  });

  test('control: no registrations, no profile request', () async {
    final list = await VendorService().getRegistrations('e1', owner: memberA);
    expect(list, isEmpty);
    expect(server.profileAsks, isEmpty);
  });

  test(
      'B signs in while the first page is out: no later page and no profile '
      "is asked for on B's token; the read fails", () async {
    server
      ..registrations = _regs(1200)
      ..onFirstPage = () => signInAs(memberB);
    await expectLater(VendorService().getRegistrations('e1', owner: memberA),
        throwsA(isA<StateError>()));
    expect(server.log.where((s) => s.who == memberB), isEmpty,
        reason: "A's attendees would be asked about on B's token");
  });
}
