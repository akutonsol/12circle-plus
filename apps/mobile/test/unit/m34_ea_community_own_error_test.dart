import 'dart:async';
import 'dart:convert';
import 'dart:io' show SocketException;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/data/live_community_service.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/domain/community_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M34 · EA (security review findings 4/5, QA finding 4).
//
// A failed group join or leave re-reads the groups only when ITS answer was
// lost (M33 · PK-2 D2); an answered refusal reads nothing. The failure used
// to be read from one field on the service (lastJoinError / lastLeaveError)
// shared by every join or leave of the account. `_inFlight` is per group, so
// joins (or leaves) on two different groups can be on the wire at once, and
// group X's caller read group Y's error: a lost answer judged as a refusal
// (no re-read — the list kept a stale Join/Leave), or a refusal judged as
// lost (a needless re-read).
//
// The interleaving is made deterministic: each group's request is held at
// the server (so the test picks which failure is recorded LAST), and each
// call's answer is held between the service and the notifier (`_Held`) — the
// window in which the other group's failure landed.

const _uid = '00000000-0000-4000-8000-0000000034ea';
const _lost = '11111111-1111-4111-8111-1111111134e1';
const _refused = '11111111-1111-4111-8111-1111111134e2';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp = DateTime.now()
          .add(const Duration(days: 3650))
          .millisecondsSinceEpoch ~/
      1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'expires_at': DateTime.now()
                .add(const Duration(days: 3650))
                .millisecondsSinceEpoch ~/
            1000,
        'refresh_token': 'refresh-token',
        'user': {
          'id': _uid,
          'aud': 'authenticated',
          'role': 'authenticated',
          'email': 'ea@example.com',
          'app_metadata': <String, Object?>{},
          'user_metadata': <String, Object?>{},
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<void> removePersistedSession() async {}
  @override
  Future<void> persistSession(String persistSessionString) async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final _m = <String, String>{};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
}

/// Membership writes: group [_lost] fails with a SocketException (an answer
/// lost on the way), group [_refused] with an answered 500. Each waits on its
/// gate in [gates] when one is set.
class _Server extends http.BaseClient {
  final gates = <String, Completer<void>>{};
  final arrived = <String>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/community_group_members') &&
        (request.method == 'POST' || request.method == 'DELETE')) {
      final String gid;
      if (request.method == 'POST') {
        final body = jsonDecode((request as http.Request).body);
        final row = body is List ? body.single : body;
        gid = (row as Map)['group_id'] as String;
      } else {
        gid = request.url.queryParameters['group_id']!.substring(3);
      }
      arrived.add(gid);
      final gate = gates[gid];
      if (gate != null) await gate.future;
      if (gid == _lost) {
        throw const SocketException('connection reset by peer');
      }
      return _json({'code': 'XX000', 'message': 'upstream refused'}, 500,
          request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

/// The real join/leave (it records the failure), whose answer is then held
/// per group before it reaches the notifier.
class _Held extends LiveCommunityService {
  final holds = <String, Completer<void>>{};

  @override
  Future<bool> joinGroup(String groupId) async {
    final ok = await super.joinGroup(groupId);
    await holds[groupId]!.future;
    return ok;
  }

  @override
  Future<GroupLeave> leaveGroupOutcome(String groupId) async {
    final outcome = await super.leaveGroupOutcome(groupId);
    await holds[groupId]!.future;
    return outcome;
  }
}

CommunityGroup _group(String id, {required bool joined}) => CommunityGroup(
    id: id,
    name: 'Group $id',
    description: '',
    emoji: '💪',
    memberCount: 3,
    isJoined: joined);

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    server
      ..gates.clear()
      ..arrived.clear();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// Starts a join (or leave) on both groups at once, lets the server answer
  /// [recordedFirst] then the other, and hands each answer to the notifier
  /// in [deliveredFirst]-first order. Answers the re-read count after each
  /// delivery, and both results.
  Future<({int afterFirst, int afterSecond, bool? lost, bool? refused})>
      interleave({
    required bool leave,
    required String recordedFirst,
    required String deliveredFirst,
  }) async {
    var rereads = 0;
    final svc = _Held()
      ..holds[_lost] = Completer<void>()
      ..holds[_refused] = Completer<void>();
    final n = GroupNotifier(svc, reread: () => rereads++, owner: (uid: _uid));
    addTearDown(n.dispose);
    server.gates[_lost] = Completer<void>();
    server.gates[_refused] = Completer<void>();

    final lostCall = n.toggleJoin(_group(_lost, joined: leave));
    final refusedCall = n.toggleJoin(_group(_refused, joined: leave));
    await pumpEventQueue();
    expect(server.arrived, unorderedEquals([_lost, _refused]),
        reason: 'guard: both writes are on the wire at once');

    final recordedLast = recordedFirst == _lost ? _refused : _lost;
    server.gates[recordedFirst]!.complete();
    await pumpEventQueue();
    server.gates[recordedLast]!.complete();
    await pumpEventQueue();
    expect(reported, hasLength(2),
        reason: 'guard: both failures recorded, ${recordedLast == _lost ? 'the lost one' : 'the refusal'} last');
    expect(rereads, 0, reason: 'guard: nothing delivered yet');

    final deliveredLast = deliveredFirst == _lost ? _refused : _lost;
    svc.holds[deliveredFirst]!.complete();
    await pumpEventQueue();
    final afterFirst = rereads;
    svc.holds[deliveredLast]!.complete();
    await pumpEventQueue();
    return (
      afterFirst: afterFirst,
      afterSecond: rereads,
      lost: await lostCall,
      refused: await refusedCall,
    );
  }

  // Every ordering in which both failures are recorded before either answer
  // reaches the notifier. The shared field held whichever was recorded LAST,
  // so the old code misjudged one group in each of the four.
  for (final leave in [false, true]) {
    final what = leave ? 'leave' : 'join';
    group('$what on two groups at once: each judges its OWN failure', () {
      for (final recordedFirst in [_lost, _refused]) {
        for (final deliveredFirst in [_lost, _refused]) {
          String name(String g) => g == _lost ? 'lost' : 'refused';
          test(
              'recorded ${name(recordedFirst)} first, delivered '
              '${name(deliveredFirst)} first: only the lost $what re-reads',
              () async {
            final r = await interleave(
                leave: leave,
                recordedFirst: recordedFirst,
                deliveredFirst: deliveredFirst);
            expect(r.lost, isFalse, reason: 'still told it failed');
            expect(r.refused, isFalse, reason: 'still told it failed');
            if (deliveredFirst == _lost) {
              expect(r.afterFirst, 1,
                  reason: 'THE defect: a lost $what that read the other '
                      'group\'s refusal re-read nothing — the list kept a '
                      'stale ${leave ? 'Leave' : 'Join'}');
              expect(r.afterSecond, 1,
                  reason: 'THE defect: a refused $what that read the other '
                      'group\'s lost answer re-read the groups');
            } else {
              expect(r.afterFirst, 0,
                  reason: 'THE defect: a refused $what that read the other '
                      'group\'s lost answer re-read the groups');
              expect(r.afterSecond, 1,
                  reason: 'THE defect: a lost $what that read the other '
                      'group\'s refusal re-read nothing');
            }
          });
        }
      }
    });
  }
}
