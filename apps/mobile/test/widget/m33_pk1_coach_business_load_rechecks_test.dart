import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_business_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../support/coach_tools_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 33 · PK-1 · survey D5 (sweep_sec #8's sibling): the coach Business
// Profile's `_load` makes four reads in a row — the coach's own profile,
// their team memberships, the team members' profiles, their reviews. It
// checked the load (`_isCurrentLoad`: the same load, the same coach) after
// the first read and then only once more after the last. When B signed in
// (or A signed out) while read 2 or 3 was out, the reads after it went out
// with B's token (or none), still filtered on A's id and A's team. Their
// answers were thrown away at the end, so nothing was drawn — but the reads
// themselves went out as another account, against the "check around every
// await" rule (`readAsClientPageOwner`; M32 OW-2).
//
// Now `_load` asks `_isCurrentLoad` after every await.
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope).
// The screen itself follows the auth stream and starts B's own load at once
// (B's reads name B and B's team): only requests sent as B that name A or
// A's team are stray. No frame between the switch and the answer.
// HOW TO SEE IT FAIL: coach_business_screen.dart at 4855354
// (logs eng_pk1_d5_before.*).

const _teamA = 'tm-a-0000-member';
const _teamB = 'tm-b-0000-member';

bool _get(Sent s, String table) => s.method == 'GET' && s.table == table;

/// A's reads, in order.
bool _profileA(Sent s) =>
    _get(s, 'user_profiles') && s.query.contains('id=eq.$memberA');
bool _teamOfA(Sent s) =>
    _get(s, 'coach_team_members') && s.query.contains('coach_id=eq.$memberA');
bool _rosterOfA(Sent s) =>
    _get(s, 'team_member_profiles') && s.query.contains(_teamA);
bool _reviewsOfA(Sent s) =>
    _get(s, 'coach_reviews') && s.query.contains('coach_id=eq.$memberA');

bool _ofA(Sent s) =>
    _profileA(s) || _teamOfA(s) || _rosterOfA(s) || _reviewsOfA(s);

void main() {
  final server = LandedServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  Map<String, Object?> profile(String uid, String bio) => {
        'id': uid,
        'bio': bio,
        'tagline': 'Strong',
        'pricing_monthly': 100,
        'years_experience': 5,
        'specialties': <String>[],
        'certifications': <String>[],
        'transformation_photo_urls': <String>[],
        'rating_avg': 4.5,
      };

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    server.tables['user_profiles'] = [
      profile(memberA, 'Alpha bio'),
      profile(memberB, 'Bravo bio'),
    ];
    server.tables['coach_team_members'] = [
      {'id': 'm-a', 'coach_id': memberA, 'member_id': _teamA},
      {'id': 'm-b', 'coach_id': memberB, 'member_id': _teamB},
    ];
    server.tables['team_member_profiles'] = [
      {'id': _teamA, 'first_name': 'Ann'},
      {'id': _teamB, 'first_name': 'Bob'},
    ];
    server.tables['coach_reviews'] = [];
  });
  tearDown(resetFailureSink);

  final pages = {'business': () => const CoachBusinessScreen()};

  /// Opens the screen as A with A's first request that [match] accepts held.
  Future<HeldWrite> heldAt(WidgetTester t, bool Function(Sent) match) async {
    await mountLanded(t, pages);
    Sent? first;
    final w = HeldWrite(server, (s) {
      if (first == null && match(s) && s.who == memberA) first = s;
      return identical(s, first);
    });
    await t.tap(find.text('open business'));
    await pumpUntil(t, () => w.out, what: "A's read is out");
    return w;
  }

  Future<void> releaseNoFrame(WidgetTester t, HeldWrite w) async {
    w.gate.complete();
    for (var i = 0; i < 400 && !w.answered; i++) {
      await settleNoFrame(t, rounds: 1);
    }
    expect(w.answered, isTrue, reason: 'premise: it was answered');
    await settleNoFrame(t, rounds: 20);
  }

  Future<void> switchNoFrameKeepingA(WidgetTester t, String? to) async {
    await switchNoFrame(t, to);
    // skipOffstage: no frame since the tap, so its route is still offstage.
    expect(find.byType(CoachBusinessScreen, skipOffstage: false),
        findsOneWidget,
        reason: "premise: A's screen is still mounted (no frame)");
  }

  /// Requests sent as [who] that name A or A's team.
  List<Sent> strayAs(String who) =>
      server.log.where((s) => s.who == who && _ofA(s)).toList();

  Future<void> finish(WidgetTester t) async {
    await settleReal(t);
    expect(t.takeException(), isNull);
    await unmountLanded(t);
  }

  testWidgets(
      'THE defect (after read 2): B signs in while the team read is out: '
      "A's roster and reviews are not read as B", (t) async {
    final w = await heldAt(t, _teamOfA);
    await switchNoFrameKeepingA(t, memberB);
    expect(Supabase.instance.client.auth.currentUser?.id, memberB);
    await releaseNoFrame(t, w);
    expect(strayAs(memberB), isEmpty,
        reason: "THE defect (D5): A's load read A's team profiles and reviews "
            "with B's token");
    expect(server.log.where((s) => _rosterOfA(s) || _reviewsOfA(s)), isEmpty,
        reason: 'and not as A either: A is not signed in');
    await finish(t);
  });

  testWidgets(
      'THE defect (after read 3): B signs in while the roster read is out: '
      "A's reviews are not read as B", (t) async {
    final w = await heldAt(t, _rosterOfA);
    await switchNoFrameKeepingA(t, memberB);
    await releaseNoFrame(t, w);
    expect(strayAs(memberB), isEmpty,
        reason: "THE defect (D5): A's load read A's reviews with B's token");
    expect(server.log.where(_reviewsOfA), isEmpty);
    await finish(t);
  });

  testWidgets(
      'THE defect (signed out): A signs out while the team read is out: '
      'nothing more of A is read (not even anonymously)', (t) async {
    final w = await heldAt(t, _teamOfA);
    await switchNoFrameKeepingA(t, null);
    await releaseNoFrame(t, w);
    expect(strayAs('anon'), isEmpty,
        reason: "THE defect (D5): A's load went on reading after sign-out");
    expect(server.log.where((s) => s.method == 'GET' && s.who == 'anon'),
        isEmpty);
    await finish(t);
  });

  testWidgets(
      'generation (after read 2): A -> B -> A with no frame: the stale load '
      "stops; only A's new load reads A's roster and reviews (once each)",
      (t) async {
    final w = await heldAt(t, _teamOfA);
    await switchNoFrameKeepingA(t, memberB);
    await switchNoFrameKeepingA(t, memberA);
    await releaseNoFrame(t, w);
    expect(strayAs(memberB), isEmpty);
    expect(server.log.where(_rosterOfA), hasLength(1),
        reason: "the stale load read A's roster again beside A's new load");
    expect(server.log.where(_reviewsOfA), hasLength(1),
        reason: "the stale load read A's reviews again beside A's new load");
    // (After the next frame AccountScope draws A's new generation at its
    // base page: this screen's form is not drawn again.)
    await finish(t);
  });

  testWidgets(
      'control (after read 1, guarded before this change): B signs in while '
      "A's profile read is out: nothing more of A is read as B", (t) async {
    final w = await heldAt(t, _profileA);
    await switchNoFrameKeepingA(t, memberB);
    await releaseNoFrame(t, w);
    expect(strayAs(memberB), isEmpty);
    expect(server.log.where(_teamOfA), isEmpty);
    await finish(t);
  });

  testWidgets('control: no switch: all four reads go out as A, and the form '
      "shows A's profile", (t) async {
    final w = await heldAt(t, _teamOfA);
    await releaseNoFrame(t, w);
    for (final (name, read) in [
      ('profile', _profileA),
      ('team', _teamOfA),
      ('roster', _rosterOfA),
      ('reviews', _reviewsOfA),
    ]) {
      expect(server.log.where((s) => read(s) && s.who == memberA),
          hasLength(1),
          reason: name);
    }
    expect(server.log.where((s) => s.who == memberB), isEmpty);
    await settleReal(t);
    expect(find.text('Alpha bio'), findsOneWidget);
    await finish(t);
  });

  testWidgets('control: a token refresh of A mid-load stops nothing',
      (t) async {
    final w = await heldAt(t, _teamOfA);
    await refreshNoFrame(t);
    await releaseNoFrame(t, w);
    expect(server.log.where((s) => _reviewsOfA(s) && s.who == memberA),
        hasLength(1));
    await settleReal(t);
    expect(find.text('Alpha bio'), findsOneWidget);
    await finish(t);
  });
}
