import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · Item 3 · batch FIKD · REVIEW_I3_DE DE-1: My Classes →
// "Cancel class" while the account leaves and comes back.
//
// The cancel's success path bumps refreshClassesProvider through the
// notifier it took before the await (FX-1). AccountScope disposes a
// generation's container when its account leaves, and the next generation,
// ownerless until someone signs in, adopts that account without remounting.
// So for coach A → signed out → A again while A's cancel is in flight, the
// owner check passes (A is signed in) and the bump went to the OLD
// generation's StateController, already disposed: in a debug build that
// throws "Tried to use StateController after dispose was called" as an
// uncaught error (a no-op in release). The bump is now made only while that
// controller is mounted; the new generation reads its lists afresh.
//
// MOCKED: CoachToolsServer (TwoMemberPostgrest's real auth), the REAL
// AccountScope, and the class list as an override that re-reads on
// refreshClassesProvider (as m24_fx_ab_cancel_class_guards_test.dart).
// HOW TO SEE IT FAIL: coach_classes_screen.dart from
// cplus-run/mission24/impl/I3_FIKD/before/.

FitnessClass _aClass() => FitnessClass(
      id: 'k-1',
      title: 'Kettlebell Basics',
      description: '',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 3,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: memberA, name: 'Nadia', role: 'coach', rating: 0),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

void main() {
  final server = CoachToolsServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  bool isCancel(Sent s) => s.table == 'classes' && s.method == 'PATCH';

  /// My Classes under the real AccountScope, pushed over a page, for A;
  /// the "Cancel class?" dialog open.
  Future<void> openDialog(WidgetTester t,
      {required void Function() read}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(AccountScope(
      overrides: [
        myCreatedClassesProvider.overrideWith((ref) async {
          ref.watch(refreshClassesProvider);
          read();
          return [_aClass()];
        }),
      ],
      child: pushedPage(Routes(), const CoachClassesScreen()),
    ));
    await t.tap(find.text('go'));
    await settleReal(t);
    expect(find.text('Kettlebell Basics'), findsOneWidget, reason: 'premise');
    await t.tap(find.text('Cancel'));
    await settleReal(t);
    expect(find.text('Cancel class?'), findsOneWidget, reason: 'premise');
  }

  testWidgets(
      'THE defect: A signs out and back in while the cancel is in flight; it '
      'succeeds: nothing throws', (t) async {
    var reads = 0;
    await openDialog(t, read: () => reads++);
    final hold = server.hold(isCancel);
    await t.tap(find.text('Cancel class'));
    await settleReal(t);
    expect(server.writes.where(isCancel).map((s) => s.who), [memberA],
        reason: 'premise: the cancel was sent, as A');

    await signOutNow(t); // A's generation is disposed
    await switchTo(t, memberA); // the next one adopts A, without remounting
    expect(Supabase.instance.client.auth.currentUser?.id, memberA,
        reason: 'premise: the owner of the cancel is signed in again');
    expect(find.text('Cancel class?'), findsNothing,
        reason: "premise: A's first generation (and its dialog) is gone");

    hold.complete();
    await settleReal(t);
    expect(t.takeException(), isNull,
        reason: 'THE defect: the refresh was bumped on the disposed '
            "generation's StateController");
    expect(reported, isEmpty, reason: 'nothing failed');
    await unmountAll(t);
  });

  testWidgets(
      'control: no account change, the cancel succeeds: the list is read '
      'again', (t) async {
    var reads = 0;
    await openDialog(t, read: () => reads++);
    final before = reads;
    await t.tap(find.text('Cancel class'));
    await settleReal(t);
    expect(server.writes.where(isCancel).map((s) => s.who), [memberA]);
    expect(t.takeException(), isNull);
    expect(reads, before + 1, reason: 'the refresh still reaches the list');
    expect(reported, isEmpty);
    await unmountAll(t);
  });
}
