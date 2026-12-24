import 'dart:convert';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/presentation/pods/pods_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/landed_refusing_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep row #189: joining an accountability pod.
//
// A member joins a pod; while the insert is out the screen that made it goes
// (A -> B -> A, or closed), and a new copy is opened. The new copy read the
// member's pods BEFORE the join landed and kept offering Join until reopened:
// the old screen's `_load(again: true)` sat behind `if (!mounted) return`.
// Now the screen that joined says it landed (sayLanded, from itself) and
// every other copy reads again (onLanded), also over a read of its own that
// is still on its way (`again`).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B2_d02_sites/before/.

const _pods = 'accountability_pods';

/// The member's own pods: the first read of every `_load`.
bool _reads(Sent s) =>
    s.table == _pods && s.query.contains('accountability_pod_members!inner');

bool _join(Sent s) =>
    s.method == 'POST' && s.table == 'accountability_pod_members';

/// [RefusingServer] that answers "my pods" per member (the fake's own GET
/// filter does not reach the embedded membership), as it was when the read
/// arrived.
class _PodsServer extends RefusingServer {
  final mine = <String, List<Map<String, Object?>>>{};

  @override
  void reset() {
    super.reset();
    mine.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    final isMine = request.method == 'GET' &&
        u.path.endsWith('/$_pods') &&
        Uri.decodeFull(u.query).contains('accountability_pod_members!inner');
    final body = isMine
        ? jsonEncode(mine[TwoMemberPostgrest.who(request)] ?? const [])
        : null;
    final answer = await super.send(request);
    if (body == null) return answer;
    return http.StreamedResponse(Stream.value(utf8.encode(body)), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  final server = _PodsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  final pod = <String, Object?>{
    'id': 'pod-1',
    'name': 'Morning Movers',
    'status': 'open',
    'coach_id': 'coach-1',
    'public_profiles': {'first_name': 'Sam', 'last_name': 'Rivera'},
  };

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables[_pods] = [pod];
  });
  tearDown(resetFailureSink);

  final pages = {'pods': () => const PodsScreen()};

  /// The join landed: the pod is A's from now on.
  void landed() => server.mine[memberA] = [pod];

  Future<HeldWrite> startJoin(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'pods');
    expect(find.text('Join'), findsOneWidget, reason: 'premise');
    final w = holdA(server, 'POST', 'accountability_pod_members');
    await t.tap(find.text('Join'));
    await pumpUntil(t, () => w.out, what: 'the join is out');
    return w;
  }

  void showsJoined() {
    expect(find.text('My Pods'), findsOneWidget, reason: 'the pod is theirs');
    expect(find.text('Join'), findsNothing);
  }

  void showsNotJoined() {
    expect(find.text('My Pods'), findsNothing);
    expect(find.text('Join'), findsOneWidget);
  }

  testWidgets(
      'THE defect: A -> B -> A while the join is out, a new pods screen '
      'opened: it lands and the new screen reads again once', (t) async {
    final w = await startJoin(t);
    await switchAwayAndBack(t);
    await openPage(t, 'pods');
    showsNotJoined();
    final before = server.readsBy(memberA, _reads);
    final ofB = server.readsBy(memberB, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    showsJoined();
    expect(server.readsBy(memberB, _reads), ofB, reason: 'nothing for B');
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets('closed and reopened while it is out: read again once',
      (t) async {
    final w = await startJoin(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'pods');
    showsNotJoined();
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    showsJoined();
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets(
      "it lands while the new screen's own read is out: read again at once "
      '(that read may predate it), and the latest is shown', (t) async {
    final w = await startJoin(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    final read = holdA(server, 'GET', _pods);
    await openPage(t, 'pods');
    expect(read.out, isTrue, reason: "premise: the new screen's read is out");
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'not dropped because a read is on its way');
    await releaseLanded(t, read);
    showsJoined();
    await unmountLanded(t);
  });

  testWidgets(
      "control: A -> B while it is out, B opens the pods: B's copy reads "
      'nothing more, and nothing is read as A', (t) async {
    final w = await startJoin(t);
    await switchTo(t, memberB);
    await openPage(t, 'pods');
    expect(landedListenerCount, 1, reason: "premise: B's copy listens");
    final ofA = server.readsBy(memberA, _reads);
    final ofB = server.readsBy(memberB, _reads);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), ofA);
    expect(server.readsBy(memberB, _reads), ofB);
    await unmountLanded(t);
  });

  testWidgets(
      'control: no switch, the screen stays: read again once, by itself',
      (t) async {
    final w = await startJoin(t);
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'its own re-read; no second one from the signal');
    showsJoined();
    await unmountLanded(t);
  });

  testWidgets('control: a failed join after the screen closed reads nothing',
      (t) async {
    server.failing = _join;
    final w = await startJoin(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'pods');
    final before = server.readsBy(memberA, _reads);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before,
        reason: 'nothing was joined, so nothing to read');
    showsNotJoined();
    expect(reported, isNotEmpty, reason: 'the failure is recorded');
    await unmountLanded(t);
  });

  testWidgets(
      '"already a member" (23505) after the screen closed: read again once, '
      'as the screen itself would', (t) async {
    server.refusing = _join;
    final w = await startJoin(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'pods');
    final before = server.readsBy(memberA, _reads);
    landed(); // joined already, elsewhere
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 1);
    showsJoined();
    await unmountLanded(t);
  });

  testWidgets(
      'REVIEW_B2 F1: the screen that joined is still mounted under a newer '
      'copy: the newer copy reads again once and shows the pod', (t) async {
    final w = await startJoin(t);
    await pushAgain(t, 'pods');
    expect(landedListenerCount, 2, reason: 'premise: both copies are mounted');
    showsNotJoined();
    final before = server.readsBy(memberA, _reads);
    landed();
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before + 2,
        reason: 'the sender reads again by itself, the newer copy once');
    showsJoined();
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  });

  testWidgets('one listener per open screen, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'pods');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
