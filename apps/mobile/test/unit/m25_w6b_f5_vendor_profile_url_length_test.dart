import 'dart:convert';
import 'dart:math';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/data/vendor_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 25 · W6b · F5 (REVIEW_W6 F5): the size of each attendee-profile
// request, measured.
//
// W6 (PS-I4-10) asks for the attendees' profiles 200 ids per request, with the
// note "one in.(...) of up to 1000 uuids is a ~37 kB URL". postgrest-dart
// builds the filter as `in.("<uuid>","<uuid>",...)` and `Uri.replace`
// percent-encodes it, so each id costs 45 bytes on the request line (`%22` +
// 36 + `%22` + `%2C`), and 200 ids make a request target of about 9.1 kB:
// over 8 KiB, the request-line buffer that is a common default for HTTP
// servers and gateways (nginx's `large_client_header_buffers 4 8k`). Not
// measured against the hosted gateway (no network access from this batch).
//
// Now 100 ids per request: about 4.6 kB, under three quarters of 8 KiB.
//
// MOCKED: support/coach_tools_server.dart (the real auth client for A); the
// request URLs are the real Supabase client's (postgrest-dart 2.7.1), as they
// reach its http client. `event_registrations` is paged by `offset` / `limit`
// and capped at 1000 as PostgREST does; ids are random v4-format uuids.
// HOW TO SEE IT FAIL: vendor_service.dart from
// cplus-run/mission25/impl/W6b/before/ (logs/F5_before.log).

/// Three quarters of 8 KiB: "comfortably under" the common 8 KiB limit.
/// M26 · W5 · M25-TIA-16 (d): SELF-CHOSEN, not a measured limit of the hosted
/// gateway (never measured; see the header).
const _budget = 6144;

class _Server extends CoachToolsServer {
  List<Map<String, Object?>> registrations = [];

  /// Each profile request: (ids asked for, request-target length, full URL
  /// length), as the Supabase client sent it.
  final profileAsks = <(int ids, int target, int url)>[];

  @override
  void reset() {
    super.reset();
    registrations = [];
    profileAsks.clear();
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
      final f = u.queryParameters['id']!;
      final ids = [
        for (final s in f.substring(4, f.length - 1).split(','))
          s.replaceAll('"', '')
      ];
      // The request line carries the path and the encoded query.
      final target = '${u.path}?${u.query}'.length;
      profileAsks.add((ids.length, target, u.toString().length));
      return _rows(request, [
        for (final id in ids) {'id': id, 'first_name': 'P$id'}
      ]);
    }
    return super.send(request);
  }
}

/// [n] random version-4 uuids, in the 8-4-4-4-12 lower-case form Postgres
/// returns.
List<String> _uuids(int n) {
  final r = Random(25);
  String hex(int len) =>
      [for (var i = 0; i < len; i++) r.nextInt(16).toRadixString(16)].join();
  return [
    for (var i = 0; i < n; i++)
      '${hex(8)}-${hex(4)}-4${hex(3)}-'
          '${'89ab'[r.nextInt(4)]}${hex(3)}-${hex(12)}'
  ];
}

/// [n] registrations, newest first, one attendee each.
List<Map<String, Object?>> _regs(int n) {
  final users = _uuids(n);
  return [
    for (var i = n - 1; i >= 0; i--)
      {
        'id': 'r$i',
        'status': 'confirmed',
        'checked_in_at': null,
        'registered_at': DateTime.utc(2026, 11, 1)
            .add(Duration(minutes: i))
            .toIso8601String(),
        'user_id': users[i],
        'paid': true,
      }
  ];
}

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

  void show(String what) {
    // ignore: avoid_print
    print('$what: (ids, request-target bytes, full URL bytes) = '
        '${server.profileAsks}');
  }

  test(
      'THE defect: 1,200 attendees with real-format ids: every profile '
      'request target stays under $_budget bytes', () async {
    server.registrations = _regs(1200);
    final list = await VendorService().getRegistrations('e1', owner: memberA);
    show('1,200 attendees');
    expect(list, hasLength(1200));
    expect(
        list.every((r) =>
            (r['user_profiles'] as Map)['first_name'] == 'P${r['user_id']}'),
        isTrue,
        reason: 'every attendee still has their profile');
    final over = [
      for (final a in server.profileAsks)
        if (a.$2 >= _budget) a
    ];
    expect(over, isEmpty,
        reason: 'REVIEW_W6 F5: 200 quoted, percent-encoded uuids are a '
            '~9.1 kB request target, over the common 8 KiB limit');
    expect(reported, isEmpty);
  });

  test('the chunk is 100 ids: 1,200 attendees are 12 requests of 100',
      () async {
    server.registrations = _regs(1200);
    await VendorService().getRegistrations('e1', owner: memberA);
    expect(server.profileAsks.map((a) => a.$1), List.filled(12, 100));
  });

  test('a partial last chunk: 250 attendees are 100, 100 and 50', () async {
    server.registrations = _regs(250);
    await VendorService().getRegistrations('e1', owner: memberA);
    expect(server.profileAsks.map((a) => a.$1), [100, 100, 50]);
  });

  test(
      'measurement: each id costs 45 bytes of request target, so 200 ids '
      'would pass 8 KiB and 100 do not', () async {
    // TIDY2 (REVIEW_W6b N3): the per-id cost comes from two requests of
    // known sizes (1 and 100 ids), built directly with the real client as
    // the service builds its own, not from the service's first and last
    // chunks (equal for 250 ids under a chunk of 125, 250 or 1000: 0 / 0).
    final ids = _uuids(100);
    Future<void> ask(List<String> some) async => await Supabase.instance.client
        .from('event_attendee_profiles')
        .select('id, first_name, last_name, email, avatar_url')
        .inFilter('id', some);
    await ask(ids.sublist(0, 1));
    await ask(ids);
    show('1 and 100 ids, built directly');
    final [(oneIds, oneTarget, _), (manyIds, manyTarget, _)] =
        server.profileAsks;
    expect((oneIds, manyIds), (1, 100), reason: 'premise: the two requests');
    final perId = (manyTarget - oneTarget) / (manyIds - oneIds);
    expect(perId, 45, reason: '%22 + 36 + %22 + %2C');
    // The fixed part as the service sends it: its own first request.
    server.profileAsks.clear();
    server.registrations = _regs(250);
    await VendorService().getRegistrations('e1', owner: memberA);
    show('250 attendees');
    final (svcIds, svcTarget, _) = server.profileAsks.first;
    final fixed = svcTarget - 45 * svcIds;
    expect(fixed, oneTarget - 45 * oneIds,
        reason: 'premise: the service sends the request built above');
    expect(fixed + 45 * 200, greaterThan(8192),
        reason: 'the W6 chunk, 200 ids');
    expect(fixed + 45 * 100, lessThan(_budget), reason: 'this chunk');
  });
}
