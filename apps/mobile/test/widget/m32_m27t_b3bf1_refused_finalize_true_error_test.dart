import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/intelligence_review_screen.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/section_load_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · M27T · REVIEW_B3b F1 (test only; no lib change).
//
// The Knowledge Review screen's `_finalize` computes a refused Finalize's
// error BEFORE `_readHeldBack()`. That call can read the queue again (a
// Finalize made by another copy landed while this one was out), and
// `intelligenceReviewQueue` clears `lastError` synchronously as it starts. In
// B3 the error was read after it: a refused Finalize was recorded and said as
// the generic "finalize_intelligence answered nothing", losing the true error
// and with it the connection hint. This pins the order B3b restored: the
// record carries the real error and the SnackBar says the connection hint.
//
// MOCKED: support/landed_screens.dart (real auth, AccountScope); the member is
// an admin. One Finalize is held and then refused as the connection dropping
// (http.ClientException, as postgrest-dart lets it through).
// HOW TO SEE IT FAIL (lead, on the isolated copy): in _finalize, move the
// `final error = …; if (error != null) reportError(…);` lines to just after
// `_readHeldBack();`.

const _queueFn = 'intelligence_review_queue';

/// [LandedServer] that can hold one Finalize and then answer it with the
/// connection dropping.
class _Server extends LandedServer {
  Completer<void>? dropNextFinalize;
  int dropped = 0;

  @override
  void reset() {
    super.reset();
    dropNextFinalize = null;
    dropped = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final gate = dropNextFinalize;
    if (gate != null &&
        request.url.path.endsWith('/rpc/finalize_intelligence')) {
      dropNextFinalize = null;
      dropped++;
      await super.send(request); // logged, as any request
      await gate.future;
      throw http.ClientException('Connection closed', request.url);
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

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      for (final u in [memberA, memberB]) {'id': u, 'role': 'admin'},
    ];
    server.answers[_queueFn] = [
      {
        'exercise_id': 'ex-1',
        'name': 'Goblet Squat',
        'confidence': 70,
        'low_conf_count': 1,
        'status': 'ai_generated',
      },
      {
        'exercise_id': 'ex-2',
        'name': 'Pallof Press',
        'confidence': 80,
        'low_conf_count': 0,
        'status': 'ai_generated',
      },
    ];
    server.answers['attribute_review_state'] = {
      'fatigue_cost': {'confidence': 60, 'review_status': 'pending'},
    };
    server.answers['finalize_intelligence'] = 'approved';
  });
  tearDown(resetFailureSink);

  final pages = {'review': () => const IntelligenceReviewScreen()};

  int calls(String fn) =>
      server.log.where((s) => s.who == memberA && s.table == fn).length;

  Future<void> shows(WidgetTester t, String text) =>
      pumpUntil(t, () => find.text(text).evaluate().isNotEmpty,
          what: '"$text" on screen');

  HeldWrite holdFirst(bool Function(Sent) match) {
    final mark = server.log.length;
    Sent? first;
    return HeldWrite(server, (s) {
      if (first == null && match(s) && server.log.indexOf(s) >= mark) first = s;
      return identical(s, first);
    });
  }

  final dropped = http.ClientException('Connection closed');
  final trueSentence = couldntMessage('finalize this profile', dropped);

  testWidgets(
      "REVIEW_B3b F1: another copy's Finalize lands while this copy's own "
      'Finalize is out; this one is refused as the connection dropping: it is '
      'recorded and said with the true error, not a generic one', (t) async {
    expect(trueSentence, isNot(couldntMessage('finalize this profile',
            StateError('finalize_intelligence answered nothing'))),
        reason: 'premise: the connection hint differs from the generic one');
    await mountLanded(t, pages);
    await openPage(t, 'review');
    await shows(t, 'Goblet Squat');
    // Copy X: its Finalize is held (it will land).
    final x = holdFirst((s) => s.table == 'finalize_intelligence');
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => x.out, what: "X's Finalize is out");
    // Copy Y, on top: its Finalize is held, then refused (no connection).
    await pushAgain(t, 'review');
    await shows(t, 'Goblet Squat');
    final yGate = server.dropNextFinalize = Completer<void>();
    await t.tap(find.text('Finalize profile'));
    await pumpUntil(t, () => server.dropped == 1, what: "Y's Finalize is out");
    // X lands while Y is out: Y holds back its queue read.
    final before = calls(_queueFn);
    await releaseLanded(t, x);
    expect(calls(_queueFn), before,
        reason: "premise: nothing read under Y's own Finalize");
    reported.clear();
    // Y is refused.
    yGate.complete();
    await pumpUntil(t, () => find.text(trueSentence).evaluate().isNotEmpty ||
            find.byType(SnackBar).evaluate().isNotEmpty,
        what: "Y's refusal said");
    await pumpUntil(t, () => calls(_queueFn) > before,
        what: "Y's held-back queue read");
    expect(calls(_queueFn), before + 1,
        reason: 'premise: Y read the queue it held back (`_readHeldBack`), '
            'which clears the service error as it starts');
    final finalize =
        reported.where((f) => f.origin == 'IntelligenceReview.finalize');
    expect(finalize, hasLength(1), reason: 'the refusal is recorded, once');
    expect(finalize.single.error, isA<http.ClientException>(),
        reason: 'THE B3 regression: the record carried the generic '
            'StateError, not the real error');
    expect(find.text(trueSentence), findsOneWidget,
        reason: 'THE B3 regression: it said the generic sentence, without '
            'the connection hint');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });
}
