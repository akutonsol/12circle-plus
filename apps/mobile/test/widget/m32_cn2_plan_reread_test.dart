import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/presentation/payment_result_screen.dart';
import 'package:circle_fitness/features/payments/presentation/plan_resume_refresh.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/two_member_postgrest.dart';

// Mission 32 · CN-2 · the client half of J13 "stale paywall" and of
// OD-M18-28's recommended option (lead scope check, cn2/LEAD_SCOPE_CHECK.md):
//
// (a) Nothing re-read the plan when the app came back to the foreground: a
//     member whose plan changed meanwhile (a webhook, another device) kept the
//     old paywall until a manual refresh. Now [PlanResumeRefresh] (at the app
//     root, main.dart) re-reads `client_plan()` once on `resumed`, only while
//     somebody is signed in, only in the generation of the account signed in
//     at that moment (refreshForAccount, M26 · FOLLOW1 A -> B -> A), and at
//     most once per [planResumeQuiet].
// (b) PaymentResultScreen re-read the plan ONCE, 2 s after a successful
//     checkout: a webhook later than that left the old plan on screen. Now it
//     re-reads at [paymentRereadSchedule] (2/6/15 s after it opens) and stops
//     at the first plan that differs from the one before, at its budget, when
//     the screen leaves, or when the account changes.
//
// No new copy, no SnackBar, no change to the screen's text or destinations.
//
// MOCKED: support/landed_screens.dart's server (real auth for A and B, under
// the real AccountScope), with `client_plan` answered per account. The
// lifecycle is driven through `handleAppLifecycleStateChanged`.
// HOW TO SEE IT FAIL: logs eng_cn2_before.* (base 2b5a197: does not compile,
// plan_resume_refresh.dart is new) and eng_cn2_before_stub4.* (base
// payment_result_screen.dart and main.dart, and a PlanResumeRefresh that only
// returns its child: each THE test fails on its THE assertion, and the
// held-read test on its premise, as no resume read is sent).

class _PlanServer extends LandedServer {
  /// `client_plan()`'s answer per account ('anon' for nobody).
  final plan = <String, String>{};

  @override
  void reset() {
    super.reset();
    plan
      ..clear()
      ..addAll({memberA: 'free', memberB: 'coach_guided', 'anon': 'free'});
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.path.endsWith('/rpc/client_plan')) {
      answers['client_plan'] = plan[TwoMemberPostgrest.who(request)];
    }
    return super.send(request);
  }

  int reads(String who) =>
      log.where((s) => s.table == 'client_plan' && s.who == who).length;
  int get allReads => log.where((s) => s.table == 'client_plan').length;
}

/// Shows the plan this generation holds (test-only text).
class _Probe extends ConsumerWidget {
  const _Probe();
  @override
  Widget build(BuildContext context, WidgetRef ref) => Text(
      ref.watch(clientPlanProvider).when(
          data: (p) => 'plan ${p.name}',
          loading: () => 'plan loading',
          error: (_, __) => 'plan failed'));
}

/// Every generation's home: the probe, and a way to the payment result.
class _Home extends StatelessWidget {
  const _Home({this.probe = true});
  final bool probe;
  @override
  Widget build(BuildContext context) => Scaffold(
      body: Column(children: [
        const Text('HOME'),
        if (probe) const _Probe(),
        TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const PaymentResultScreen(success: true))),
            child: const Text('open result')),
      ]));
}

void main() {
  final server = _PlanServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(server.reset);

  Future<void> mount(WidgetTester t, {bool probe = true}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(
        child: MaterialApp(
            builder: (_, app) => PlanResumeRefresh(child: app!),
            home: _Home(probe: probe))));
    await settleReal(t);
    expect(find.text('HOME'), findsOneWidget, reason: 'premise');
  }

  void lifecycle(WidgetTester t, AppLifecycleState s) =>
      t.binding.handleAppLifecycleStateChanged(s);

  /// To the background and back, as a phone does it.
  void background(WidgetTester t) {
    lifecycle(t, AppLifecycleState.inactive);
    lifecycle(t, AppLifecycleState.hidden);
    lifecycle(t, AppLifecycleState.paused);
  }

  void foreground(WidgetTester t) {
    lifecycle(t, AppLifecycleState.hidden);
    lifecycle(t, AppLifecycleState.inactive);
    lifecycle(t, AppLifecycleState.resumed);
    // supabase_flutter's own observer starts its token timer on resume.
    Supabase.instance.client.auth.stopAutoRefresh();
  }

  tearDown(() {
    // The binding's state is shared between tests.
    TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    Supabase.instance.client.auth.stopAutoRefresh();
  });

  bool noSnackBar() => find.byType(SnackBar).evaluate().isEmpty;

  group('(a) resume', () {
    testWidgets(
        'THE defect: back in the foreground, signed in, the plan is re-read '
        'once and the changed plan shows', (t) async {
      await mount(t);
      expect(find.text('plan free'), findsOneWidget, reason: 'premise');
      final r0 = server.reads(memberA);
      expect(r0, greaterThan(0), reason: 'premise: the first read');
      server.plan[memberA] = 'self_guided'; // a webhook, meanwhile
      background(t);
      await settleReal(t);
      expect(server.reads(memberA), r0,
          reason: 'nothing is read on the way to the background');
      foreground(t);
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1,
          reason: 'THE defect: nothing re-read the plan on resume');
      expect(find.text('plan selfGuided'), findsOneWidget,
          reason: 'THE defect: the old plan stayed on screen');
      expect(noSnackBar(), isTrue, reason: 'no new copy');
      await unmountAll(t);
    });

    // Fix round 1 (QA 1, UX 3, security 3): lead mutant N2 (any lifecycle
    // state re-reads) survived the test above, because background() sends
    // inactive, hidden and paused with no frame between them: Riverpod acts
    // on an invalidation only at the next frame, none is drawn once hidden,
    // so the read N2 starts waits for the resume and is counted as its read.
    // On a phone `inactive` alone keeps drawing (Control Centre, a call
    // banner, the app switcher). Hidden and paused are not tested alone here:
    // frames stop in those states, so the read a mutant would start there is
    // held until the resume, which the test above already counts.
    testWidgets(
        'control: inactive alone (Control Centre, a call banner), frames '
        'still drawn, reads nothing; the return to resumed reads once',
        (t) async {
      await mount(t);
      expect(t.binding.lifecycleState, AppLifecycleState.resumed,
          reason: 'premise: in the foreground');
      // Past any quiet window: the resumed-only check is the one in the way.
      await t.pump(planResumeQuiet + const Duration(seconds: 1));
      await settleReal(t);
      final r0 = server.reads(memberA);
      server.plan[memberA] = 'self_guided';
      lifecycle(t, AppLifecycleState.inactive);
      for (var i = 0; i < 3; i++) {
        await settleReal(t); // frames, while inactive
      }
      expect(t.binding.lifecycleState, AppLifecycleState.inactive,
          reason: 'premise: still inactive, still drawing');
      expect(server.reads(memberA), r0,
          reason: 'only `resumed` re-reads: nothing while merely inactive');
      expect(find.text('plan free'), findsOneWidget,
          reason: 'premise: the plan held is the old one');
      lifecycle(t, AppLifecycleState.resumed);
      Supabase.instance.client.auth.stopAutoRefresh();
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1,
          reason: 'the return to resumed re-reads (no quiet window was '
              'started while inactive)');
      expect(find.text('plan selfGuided'), findsOneWidget);
      expect(noSnackBar(), isTrue);
      await unmountAll(t);
    });

    testWidgets(
        'THE defect (debounce): repeated resumes within the quiet window read '
        'once; one after it reads again', (t) async {
      await mount(t);
      background(t);
      await settleReal(t);
      final r0 = server.reads(memberA);
      foreground(t);
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1,
          reason: 'THE defect: nothing re-read the plan on resume');
      // A system sheet or the notification shade: resumes in a row.
      for (var i = 0; i < 3; i++) {
        lifecycle(t, AppLifecycleState.inactive);
        lifecycle(t, AppLifecycleState.resumed);
        Supabase.instance.client.auth.stopAutoRefresh();
        await settleReal(t);
      }
      expect(server.reads(memberA), r0 + 1, reason: 'debounced: one re-read');
      await t.pump(planResumeQuiet);
      background(t);
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1, reason: 'premise');
      foreground(t);
      await settleReal(t);
      expect(server.reads(memberA), r0 + 2,
          reason: 'after the quiet window a resume reads again');
      await unmountAll(t);
    });

    testWidgets('signed out: a resume reads nothing', (t) async {
      await mount(t);
      await signOutNow(t);
      expect(Supabase.instance.client.auth.currentUser, isNull,
          reason: 'premise');
      final before = server.allReads;
      background(t);
      await settleReal(t);
      foreground(t);
      await settleReal(t);
      expect(server.allReads, before, reason: 'nobody is signed in');
      expect(noSnackBar(), isTrue);
      await unmountAll(t);
    });

    testWidgets(
        "A -> B while in the background: the resume reads nothing in A's "
        "generation, and B's shows B's plan, never A's", (t) async {
      await mount(t);
      server.plan[memberA] = 'self_guided';
      background(t);
      await settleReal(t);
      final a0 = server.reads(memberA);
      await switchNoFrame(t, memberB);
      final before = server.allReads;
      foreground(t); // A's tree is still mounted: no frame yet
      await settleNoFrame(t);
      expect(server.allReads, before,
          reason: "nothing re-read in A's (stale) generation on resume");
      await settleReal(t);
      expect(server.reads(memberA), a0,
          reason: 'A was read only while A was signed in');
      expect(find.text('plan coachGuided'), findsOneWidget,
          reason: "B's generation reads and shows B's plan");
      expect(find.text('plan selfGuided'), findsNothing,
          reason: "A's answer never lands in B");
      await unmountAll(t);
    });

    testWidgets(
        'A -> B -> A while in the background: only A, the account signed in '
        "now, is read, in A's NEW generation, once", (t) async {
      await mount(t);
      server.plan[memberA] = 'self_guided';
      background(t);
      await settleReal(t);
      final a0 = server.reads(memberA);
      await switchNoFrame(t, memberB);
      await switchNoFrame(t, memberA);
      final before = server.allReads;
      foreground(t); // A's FIRST tree is still mounted: no frame yet
      await settleNoFrame(t);
      expect(server.allReads, before,
          reason: "nothing re-read in A's disposed-to-be generation");
      await settleReal(t);
      expect(find.text('plan selfGuided'), findsOneWidget,
          reason: "A's new generation reads A's plan");
      expect(server.reads(memberA), a0 + 1,
          reason: "once: A's new generation's own read, nothing for the old");
      expect(server.reads(memberB), 0, reason: 'B was never read');
      await unmountAll(t);
    });

    testWidgets(
        "A's resume read still out when B signs in: its answer never lands in "
        "B's generation", (t) async {
      await mount(t);
      server.plan[memberA] = 'self_guided';
      background(t);
      await settleReal(t);
      final r0 = server.reads(memberA);
      final held = server.hold((s) => s.table == 'client_plan' && s.who == memberA);
      foreground(t);
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1,
          reason: "premise: A's resume read is out (none on the base)");
      await switchTo(t, memberB);
      held.complete();
      await settleReal(t);
      expect(find.text('plan coachGuided'), findsOneWidget);
      expect(find.text('plan selfGuided'), findsNothing,
          reason: "A's answer never lands in B");
      await unmountAll(t);
    });
  });

  group('(b) after a purchase', () {
    Future<List<String>> openResult(WidgetTester t) async {
      await t.tap(find.text('open result'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 400)); // the route's transition
      expect(find.text('You’re all set!'), findsOneWidget, reason: 'premise');
      return texts(t);
    }

    testWidgets(
        'THE defect: a plan that changes after the first re-read is caught by '
        'the next one, and the re-reads stop there', (t) async {
      await mount(t);
      expect(find.text('plan free', skipOffstage: false), findsOneWidget,
          reason: 'premise: the plan before the purchase');
      final shown = await openResult(t);
      final r0 = server.reads(memberA);
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1, reason: 'the 2 s re-read');
      server.plan[memberA] = 'self_guided'; // the webhook lands late
      await t.pump(const Duration(seconds: 4));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 2,
          reason: 'THE defect: only one re-read, at 2 s');
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 2,
          reason: 'stopped at the first changed plan');
      expect(find.text('plan selfGuided', skipOffstage: false), findsOneWidget);
      expect(texts(t), shown, reason: 'no new text');
      expect(noSnackBar(), isTrue);
      await unmountAll(t);
    });

    // Fix round 1 (QA 5, optional): the webhook lands before the first (2 s)
    // re-read, the most common timing. The plan from before the purchase is
    // the comparison, so the first re-read already ends the schedule.
    testWidgets(
        'the plan has changed by the first re-read: it shows, and the '
        're-reads stop there', (t) async {
      await mount(t);
      expect(find.text('plan free', skipOffstage: false), findsOneWidget,
          reason: 'premise: the plan before the purchase');
      final shown = await openResult(t);
      final r0 = server.reads(memberA);
      server.plan[memberA] = 'self_guided'; // the webhook, within 2 s
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1, reason: 'the 2 s re-read');
      expect(find.text('plan selfGuided', skipOffstage: false), findsOneWidget);
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1,
          reason: 'stopped at the first re-read: it already differs');
      expect(texts(t), shown, reason: 'no new text');
      expect(noSnackBar(), isTrue);
      await unmountAll(t);
    });

    testWidgets(
        'THE defect (budget): the plan never changes: three re-reads (2, 6, '
        '15 s) and no more', (t) async {
      await mount(t);
      final shown = await openResult(t);
      final r0 = server.reads(memberA);
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1);
      await t.pump(const Duration(seconds: 4));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 2,
          reason: 'THE defect: only one re-read, at 2 s');
      await t.pump(const Duration(seconds: 9));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 3);
      await t.pump(const Duration(minutes: 2));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 3, reason: 'the budget is three');
      expect(texts(t), shown, reason: 'no new text');
      expect(noSnackBar(), isTrue);
      await unmountAll(t);
    });

    testWidgets('a failed re-read is retried at the next step', (t) async {
      await mount(t);
      await openResult(t);
      final r0 = server.reads(memberA);
      server.failing = (s) => s.table == 'client_plan';
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1, reason: 'premise: it failed');
      server.failing = (_) => false;
      server.plan[memberA] = 'self_guided';
      await t.pump(const Duration(seconds: 4));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 2,
          reason: 'THE defect: a failed re-read was the last');
      expect(find.text('plan selfGuided', skipOffstage: false), findsOneWidget);
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 2, reason: 'stopped on the change');
      expect(noSnackBar(), isTrue);
      await unmountAll(t);
    });

    testWidgets('the screen leaves: the re-reads stop', (t) async {
      await mount(t);
      await openResult(t);
      final r0 = server.reads(memberA);
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1, reason: 'premise');
      Navigator.of(t.element(find.text('You’re all set!'))).pop();
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(find.text('You’re all set!'), findsNothing, reason: 'premise');
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(server.reads(memberA), r0 + 1, reason: 'nothing after it left');
      await unmountAll(t);
    });

    testWidgets(
        'the account changes (B signs in, no frame before the next step): the '
        're-reads stop, and nothing is read for anybody', (t) async {
      // No probe: nothing else listens to the plan, so every read after the
      // switch would be the screen's.
      await mount(t, probe: false);
      await openResult(t);
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      final a0 = server.reads(memberA);
      final b0 = server.reads(memberB);
      await switchNoFrame(t, memberB);
      // The 6 s step falls due before the frame that unmounts A's tree.
      await t.pump(const Duration(seconds: 4));
      await settleReal(t);
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(server.reads(memberA), a0, reason: 'A is gone');
      expect(server.reads(memberB), b0,
          reason: "A's screen read nothing as B");
      expect(find.text('HOME'), findsOneWidget,
          reason: "premise: B's new generation");
      await unmountAll(t);
    });

    testWidgets(
        'A -> B -> A before the next step: the first screen reads nothing more '
        "(it is A's FIRST generation's)", (t) async {
      await mount(t, probe: false);
      await openResult(t);
      await t.pump(const Duration(seconds: 2));
      await settleReal(t);
      final a0 = server.reads(memberA);
      await switchNoFrame(t, memberB);
      await switchNoFrame(t, memberA);
      await t.pump(const Duration(seconds: 4));
      await settleReal(t);
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(server.reads(memberA), a0,
          reason: "the old screen's steps stopped with its generation");
      expect(server.reads(memberB), 0);
      await unmountAll(t);
    });

    testWidgets('control: a canceled checkout re-reads nothing', (t) async {
      await mount(t);
      final r0 = server.reads(memberA);
      final nav = Navigator.of(t.element(find.text('HOME')));
      unawaited(nav.push(MaterialPageRoute<void>(
          builder: (_) => const PaymentResultScreen(success: false))));
      await t.pump();
      await t.pump(const Duration(seconds: 30));
      await settleReal(t);
      expect(find.text('Checkout canceled'), findsOneWidget);
      expect(server.reads(memberA), r0);
      await unmountAll(t);
    });
  });
}

/// The payment result screen's text now, in order.
List<String> texts(WidgetTester t) => [
      for (final w in t.widgetList<Text>(find.descendant(
          of: find.byType(PaymentResultScreen),
          matching: find.byType(Text))))
        w.data ?? ''
    ];
