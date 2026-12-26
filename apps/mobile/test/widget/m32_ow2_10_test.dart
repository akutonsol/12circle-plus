import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/challenges/data/live_challenge_service.dart';
import 'package:circle_fitness/features/challenges/data/models/challenge_model.dart';
import 'package:circle_fitness/features/challenges/domain/challenge_provider.dart';
import 'package:circle_fitness/features/challenges/presentation/widgets/challenge_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · OW-2 · sweep_sec finding #10 (cosmetic): the challenge card's
// Join had no owner check after the join's await (its sibling,
// challenge_detail_screen.dart's Join Challenge, has one, P0-FL-57a). When B
// signed in while A's join was out and it answered before the next frame, the
// card played the success haptic on the device B now holds, or showed
// "Unable to join" into A's tree, which is never drawn again. Now it asks
// `stoppedFor(joiner, …)` after the await, as M27R B1-F9 does: nothing is
// said for an account that is no longer signed in, and that is recorded.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// the card's notifier over a fake service whose join is held. The platform
// channel is listened to for the haptic. No frame between the switch and the
// answer.
// HOW TO SEE IT FAIL: challenge_card.dart at 58e9fac
// (logs eng_ow2_10_before.*).

// OW-2 fix round 1 (QA finding 1): "Unable to join" said into the old tree
// cannot be seen in anything drawn later (the next frame replaces the tree),
// so [_SaidSpy] records every showSnackBar call when it is made, and the
// failed-join test asserts on it BEFORE any frame. HOW TO SEE IT FAIL:
// comment out the card's stop.

/// Every SnackBar the card says through it, recorded when it is said.
final _said = <String>[];

class _SaidSpy extends ScaffoldMessenger {
  const _SaidSpy({required super.child});
  @override
  ScaffoldMessengerState createState() => _SaidSpyState();
}

class _SaidSpyState extends ScaffoldMessengerState {
  @override
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason> showSnackBar(
      SnackBar snackBar,
      {AnimationStyle? snackBarAnimationStyle}) {
    final c = snackBar.content;
    _said.add(c is Text ? (c.data ?? '') : c.toString());
    return super.showSnackBar(snackBar,
        snackBarAnimationStyle: snackBarAnimationStyle);
  }
}

class _HeldJoin extends LiveChallengeService {
  Completer<void> release = Completer<void>();
  Object? fails;
  int joins = 0;
  bool answered = false;
  @override
  Future<void> joinChallenge(String challengeId) async {
    joins++;
    await release.future;
    answered = true;
    if (fails != null) throw fails!;
  }
}

final _challenge = Challenge(
    id: 'ch-1',
    title: 'Ten K Steps',
    description: 'Walk',
    type: ChallengeType.steps,
    status: ChallengeStatus.active,
    startDate: DateTime(2026, 11, 1),
    endDate: DateTime(2027, 2, 1),
    targetValue: 10000,
    unit: 'steps',
    myProgress: 0,
    participantCount: 3,
    leaderboard: const [],
    rewards: const [],
    badges: const [],
    isJoined: false,
    coachName: 'Coach',
    emoji: '👟');

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];
  final platform = <String>[];
  late _HeldJoin svc;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    platform.clear();
    _said.clear();
    svc = _HeldJoin();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final pages = {
    'card': () => _SaidSpy(
        child: Scaffold(
            body: ListView(
                children: [ChallengeCard(challenge: _challenge, index: 0)]))),
  };

  Future<void> startJoin(WidgetTester t) async {
    t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platform.add(call.method);
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await mountLanded(t, pages, overrides: [
      challengeNotifierProvider
          .overrideWith((ref) => ChallengeNotifier([_challenge], svc)),
    ]);
    await openPage(t, 'card');
    expect(find.text('Join'), findsOneWidget, reason: 'premise');
    platform.clear();
    await t.tap(find.text('Join'));
    await pumpUntil(t, () => svc.joins == 1, what: 'the join is out');
  }

  Future<void> releaseNoFrame(WidgetTester t) async {
    svc.release.complete();
    for (var i = 0; i < 400 && !svc.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(svc.answered, isTrue, reason: 'premise: the join answered');
    await settleNoFrame(t, rounds: 12);
  }

  bool haptic() => platform.contains('HapticFeedback.vibrate');

  bool stoppedRecorded() => reported.any((f) =>
      f.origin == 'ChallengeCard.join' &&
      '${f.error}'.contains('the signed-in account changed'));

  Future<void> switchToBNoFrame(WidgetTester t) async {
    await switchNoFrame(t, memberB);
    expect(find.text('Ten K Steps'), findsOneWidget,
        reason: "premise: A's card is still mounted (no frame)");
    expect(Supabase.instance.client.auth.currentUser?.id, memberB,
        reason: 'premise: B is signed in');
  }

  testWidgets(
      'THE defect (joined): B signs in while the join is out, it answers '
      'before the next frame: no success haptic on B\'s device, and the stop '
      'is recorded', (t) async {
    await startJoin(t);
    await switchToBNoFrame(t);
    await releaseNoFrame(t);
    expect(haptic(), isFalse,
        reason: "THE defect (#10): A's join played the success haptic for B");
    expect(stoppedRecorded(), isTrue);
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'THE defect (failed): the join fails after B signed in: nothing is said '
      'into the dead tree, and the stop is recorded', (t) async {
    svc.fails = StateError('refused');
    await startJoin(t);
    await switchToBNoFrame(t);
    await releaseNoFrame(t);
    // Before ANY frame: the next one replaces the old tree (QA finding 1).
    expect(_said, isEmpty,
        reason: "THE defect (#10): A's failure was said into A's dead tree "
            'after B signed in');
    expect(stoppedRecorded(), isTrue,
        reason: "THE defect (#10): A's failure was said with no owner check");
    expect(reported.map((f) => f.origin),
        contains('ChallengeNotifier.joinChallenge'),
        reason: 'the failure itself is still recorded by the notifier');
    await settleReal(t);
    expect(find.text('Unable to join — please try again.'), findsNothing);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, no frame: the success haptic plays for the member '
      'who joined', (t) async {
    await startJoin(t);
    await releaseNoFrame(t);
    expect(haptic(), isTrue);
    expect(stoppedRecorded(), isFalse);
    await settleReal(t);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, the join fails: "Unable to join" is said as before',
      (t) async {
    svc.fails = StateError('refused');
    await startJoin(t);
    await releaseNoFrame(t);
    expect(_said, ['Unable to join — please try again.'],
        reason: 'said when it fails, before any frame (the spy sees it)');
    await settleReal(t);
    expect(find.text('Unable to join — please try again.'), findsOneWidget);
    expect(stoppedRecorded(), isFalse);
    await unmountLanded(t);
  });
}
