import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/action_items/data/action_item_service.dart';
import 'package:circle_fitness/features/ai_coach/data/ai_coach_service.dart';
import 'package:circle_fitness/features/coach/data/coach_relationship_service.dart'
    show AccountChangedError;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_member_postgrest.dart';

// RM-2 · C15-63d-03 and C14-62a1-02: two service calls that ended in
// `catch (_) { return false / null; }` — the failure vanished unrecorded, and
// `assignActionItem` never asked its row back, so an insert RLS filtered to
// nothing answered `true` ("assigned") for a row that does not exist.
//
//  * assignActionItem: true ONLY when the inserted row came back; 0 rows and a
//    refusal are `false` and recorded once; the request is the coach's own,
//    one write, with `select=id`.
//  * generate (the member-facing `ai-coaching-engine` function — not
//    predictClient / evaluateWeek / regenerateProgram / Copilot / a workout
//    build): recorded once, without the body. R-RM2-02 (F-J-16): a failure now
//    THROWS AiGenerationFailed ('failed' or 'malformed') instead of answering
//    null, and an empty result `{}` is an answer, returned and not recorded.
//
// Through the real Supabase client against a fake that answers a POST with
// 204/empty unless `select=` is asked (so a dropped `.select('id')` shows).
//
// HOW TO SEE IT FAIL: `git checkout 6d1611d -- apps/mobile/lib/features/
// action_items/data apps/mobile/lib/features/ai_coach/data`; the 0-row test
// gets `true`, and every failure test finds nothing recorded.

class _Server extends TwoMemberPostgrest {
  /// What a POST to action_items answers with `select=`: null = one row.
  List<Object?>? insertedRows;
  int? insertStatus;

  /// The ai-coaching-engine answer.
  int functionStatus = 200;
  Object? functionBody;

  /// When set, sent as-is (application/json) instead of [functionBody].
  String? functionRaw;

  final requests = <String>[];
  final bodies = <String>[];

  @override
  void reset() {
    super.reset();
    insertedRows = null;
    insertStatus = null;
    functionStatus = 200;
    functionBody = null;
    functionRaw = null;
    requests.clear();
    bodies.clear();
  }

  http.StreamedResponse _out(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (u.path.startsWith('/auth/')) return super.send(request);
    final name = u.path.split('/').last;
    requests.add('${request.method} $name:${TwoMemberPostgrest.who(request)}'
        '${u.query.isEmpty ? '' : '?${u.query}'}');
    if (request is http.Request) bodies.add(request.body);
    if (name == 'ai-coaching-engine') {
      if (functionRaw != null) {
        return http.StreamedResponse(
            Stream.value(utf8.encode(functionRaw!)), functionStatus,
            request: request, headers: {'content-type': 'application/json'});
      }
      return _out(functionBody, functionStatus, request);
    }
    if (name == 'action_items' && request.method == 'POST') {
      if (insertStatus != null) {
        return _out({'message': 'refused SECRET_DETAIL', 'code': '42501'},
            insertStatus!, request);
      }
      if (!u.queryParameters.containsKey('select')) {
        return http.StreamedResponse(const Stream.empty(), 201,
            request: request);
      }
      return _out(insertedRows ?? [
        {'id': 'ai-1'}
      ], 201, request);
    }
    return super.send(request);
  }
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

  Iterable<AppFailure> from(String origin) =>
      reported.where((f) => f.origin == origin);

  group('ActionItemService.assignActionItem', () {
    Future<bool> assign() => ActionItemService().assignActionItem(
        clientId: 'client-1', title: 'Log all meals today');

    test('an insert that changed 0 rows is a failure, recorded once',
        () async {
      server.insertedRows = [];
      expect(await assign(), isFalse,
          reason: 'THE defect: a row RLS filtered away was "assigned"');
      expect(from('ActionItemService.assignActionItem'), hasLength(1));
      expect('${reported.single.error}', contains('0 rows'));
    });

    test('a refused insert is false and recorded once (it was dropped)',
        () async {
      server.insertStatus = 403;
      expect(await assign(), isFalse);
      expect(from('ActionItemService.assignActionItem'), hasLength(1),
          reason: 'THE defect: catch (_) recorded nothing');
      expect(reported, hasLength(1));
    });

    test('control: a saved row is true, nothing recorded, one write as the '
        'signed-in coach, the row asked back', () async {
      expect(await assign(), isTrue);
      expect(reported, isEmpty);
      final posts = server.requests.where((r) => r.startsWith('POST')).toList();
      expect(posts, hasLength(1));
      expect(posts.single, startsWith('POST action_items:$memberA?'));
      expect(posts.single, contains('select=id'));
      final body = jsonDecode(server.bodies.single) as Map;
      expect(body['coach_id'], memberA);
      expect(body['client_id'], 'client-1');
    });

    test('control: signed out sends nothing and records nothing', () async {
      await signOut();
      expect(await assign(), isFalse);
      expect(server.requests, isEmpty);
      expect(reported, isEmpty);
    });
  });

  group('AICoachService.generate (ai-coaching-engine)', () {
    // RM-2 r2 (S-1): a distinctive marker stands for the model text / member
    // data a function body can carry. No record may contain it.
    const marker = 'SECRET_MEMBER_DATA_7f3a';
    void noBody() {
      for (final f in reported) {
        expect('$f', isNot(contains(marker)),
            reason: 'THE S-1 defect: the function body reached the record');
        expect('${f.error}', isNot(contains(marker)),
            reason: 'THE S-1 defect: the function body reached the record');
      }
    }

    Matcher fails(String reason) => throwsA(isA<AiGenerationFailed>()
        .having((e) => e.reason, 'reason', reason)
        .having((e) => '$e', 'text', isNot(contains(marker))));

    test('a failed invoke throws (failed) and is recorded once, without the body',
        () async {
      server
        ..functionStatus = 500
        ..functionBody = {'error': 'Could not read AI result', 'raw': marker};
      await expectLater(
          AICoachService(owner: memberA).generate('meal_suggestion'),
          fails('failed'));
      expect(from('AICoachService.generate'), hasLength(1),
          reason: 'THE defect: catch (_) { return null; } recorded nothing');
      expect(reported, hasLength(1));
      noBody();
      expect('${reported.single.error}',
          contains('ai-coaching-engine meal_suggestion answered 500'));
      expect(server.requests, ['POST ai-coaching-engine:$memberA']);
    });

    test('a 2xx answer that is not 200 throws (failed), recorded once, status only',
        () async {
      server
        ..functionStatus = 202
        ..functionBody = {
          'result': {'title': marker}
        };
      await expectLater(
          AICoachService(owner: memberA).generate('progress_insight'),
          fails('failed'));
      expect(from('AICoachService.generate'), hasLength(1),
          reason: 'a non-200 answer must be recorded, not dropped');
      expect('${reported.single.error}',
          contains('ai-coaching-engine progress_insight answered 202'));
      noBody();
    });

    test('an answer whose result is not an object throws (malformed), '
        'recorded once', () async {
      server.functionBody = {'oops': marker, 'result': marker};
      await expectLater(
          AICoachService().generate('progress_insight'), fails('malformed'));
      expect(from('AICoachService.generate'), hasLength(1));
      expect('${reported.single.error}', contains('no result object'));
      noBody();
    });

    // R-RM2-04: the record of a 200 with NO result was unpinned (a mutant
    // deleting it survived).
    test('a 200 with no result at all throws (malformed) and IS recorded',
        () async {
      server.functionBody = {'type': 'progress_insight', 'note': marker};
      await expectLater(
          AICoachService().generate('progress_insight'), fails('malformed'));
      expect(from('AICoachService.generate'), hasLength(1),
          reason: 'R-RM2-04: the "no result" record must not be dropped');
      expect('${reported.single.error}',
          contains('ai-coaching-engine progress_insight answered no result object'));
      noBody();
    });

    test('a 200 whose result is null throws (malformed), recorded once',
        () async {
      server.functionBody = {'result': null};
      await expectLater(
          AICoachService().generate('daily_insight'), fails('malformed'));
      expect(from('AICoachService.generate'), hasLength(1));
    });

    test('an unreadable answer throws (malformed) and is recorded once', () async {
      server.functionBody = 'not json object $marker';
      await expectLater(
          AICoachService().generate('risk_assessment'), fails('malformed'));
      expect(from('AICoachService.generate'), hasLength(1));
      noBody();
    });

    test('malformed JSON throws (failed) and is recorded once, the text never '
        'quoted', () async {
      server.functionRaw = '{"raw": "$marker" ';
      await expectLater(
          AICoachService().generate('risk_assessment'), fails('failed'));
      expect(from('AICoachService.generate'), hasLength(1));
      expect('${reported.single.error}',
          contains('ai-coaching-engine risk_assessment failed'));
      noBody();
    });

    test('control: a result comes back with its confidence, nothing recorded',
        () async {
      server.functionBody = {
        'result': {'title': 'Push day', 'body': 'Go'},
        'confidence': 80,
        'confidence_reasons': ['steady'],
      };
      final r = await AICoachService(owner: memberA).generate('daily_insight');
      expect(r['title'], 'Push day');
      expect(r['confidence'], 80);
      expect(reported, isEmpty);
      final body = jsonDecode(server.bodies.single) as Map;
      expect(body, {'type': 'daily_insight'});
    });

    test('a valid EMPTY result is an answer: {} comes back, nothing recorded',
        () async {
      server.functionBody = {'result': <String, Object?>{}, 'type': 'daily_insight'};
      final r = await AICoachService(owner: memberA).generate('daily_insight');
      expect(r, isEmpty, reason: 'F-J-16: "nothing to say" is not a failure');
      expect(reported, isEmpty);
    });

    test("control: the owner gone sends nothing (one record, the stop)",
        () async {
      await signInAs(memberB);
      await expectLater(
          AICoachService(owner: memberA).generate('daily_insight'),
          throwsA(isA<AccountChangedError>()));
      expect(server.requests, isEmpty);
      expect(reported, hasLength(1));
      expect('${reported.single.error}', contains('account'));
    });
  });
}
