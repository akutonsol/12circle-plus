import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_ecosystem_screen.dart';
import 'package:circle_fitness/features/admin/presentation/admin_people_screen.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 24 · batch C2 · C-5 (REVIEW_I3_C): the shared AdminSearchBox made a
// NEW TextEditingController on every build and never disposed any of them.
// Every keystroke goes onChanged → the query provider → a rebuild, so each
// keystroke leaked a controller and replaced the live one with a fresh one
// whose cursor sat at the END: an operator editing the middle of a query had
// the cursor jump to the end after one character.
//
// Pinned on both screens that carry the box (People, Ecosystem):
//  * one controller for the life of the box, across rebuilds;
//  * the cursor stays where the operator put it, mid-text, across the
//    rebuild a keystroke causes;
//  * the controller is disposed when the box goes;
//  * control: the query provider stays the source of truth — set from
//    outside (a reset), the box shows it, in the same controller.
//
// Harness: the real screens, every provider they read overridden with an
// answer that needs no network. MOCKED.

final _ecosystem = <Override>[
  currentUserProvider.overrideWithValue(null),
  adminCommunityOverviewProvider.overrideWith((_) async => null),
  adminEventsOverviewProvider.overrideWith((_) async => null),
  adminTrainingOverviewProvider.overrideWith((_) async => null),
  adminRevenueOverviewProvider.overrideWith((_) async => null),
  adminWearableConnectionsProvider.overrideWith((_) async => null),
  adminOpenReportsProvider.overrideWith((_) async => null),
  adminCanModerateProvider.overrideWith((_) async => false),
  adminCanCreateEventsProvider.overrideWith((_) async => false),
  adminEventDirectoryProvider.overrideWith((_) async => null),
  adminCanUpdateEventsProvider.overrideWith((_) async => false),
];

final _people = <Override>[
  currentUserProvider.overrideWithValue(null),
  adminUserOverviewProvider.overrideWith((_) async => null),
  adminUserDirectoryProvider.overrideWith((_) async => null),
  adminCanUpdateUsersProvider.overrideWith((_) async => false),
];

Future<ProviderContainer> _open(
    WidgetTester t, Widget screen, List<Override> o) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(390, 40000);
  addTearDown(t.view.reset);
  late ProviderContainer container;
  await t.pumpWidget(ProviderScope(
    overrides: o,
    child: Consumer(builder: (ctx, ref, _) {
      container = ProviderScope.containerOf(ctx);
      return MaterialApp(home: screen);
    }),
  ));
  for (var i = 0; i < 4; i++) {
    await t.pump(const Duration(milliseconds: 50));
  }
  return container;
}

TextEditingController _controller(WidgetTester t) =>
    t.widget<TextField>(find.byType(TextField)).controller!;

void main() {
  final screens = <String, (Widget, List<Override>, StateProvider<String>)>{
    'People': (const AdminPeopleScreen(), _people, adminUserSearchProvider),
    'Ecosystem': (
      const AdminEcosystemScreen(),
      _ecosystem,
      adminEventSearchProvider
    ),
  };

  for (final MapEntry(key: name, value: (screen, o, query))
      in screens.entries) {
    group(name, () {
      testWidgets(
          'typing keeps ONE controller: the rebuild a keystroke causes does '
          'not replace it', (t) async {
        final c = await _open(t, screen, o);
        expect(find.byType(TextField), findsOneWidget, reason: 'premise');
        final first = _controller(t);
        await t.enterText(find.byType(TextField), 'abcdef');
        await t.pump();
        expect(c.read(query), 'abcdef',
            reason: 'premise: the keystroke reached the query provider, '
                'which rebuilds the box');
        expect(identical(_controller(t), first), isTrue,
            reason: 'THE defect (C-5): every build made a new controller '
                '(and leaked the old one)');
        expect(first.text, 'abcdef');
      });

      testWidgets(
          'the cursor stays mid-text across the rebuild a keystroke causes',
          (t) async {
        final c = await _open(t, screen, o);
        await t.enterText(find.byType(TextField), 'abcdef');
        await t.pump();
        // The operator puts the cursor after "abc" and types "X".
        t.testTextInput.updateEditingValue(const TextEditingValue(
            text: 'abcdef', selection: TextSelection.collapsed(offset: 3)));
        await t.pump();
        t.testTextInput.updateEditingValue(const TextEditingValue(
            text: 'abcXdef', selection: TextSelection.collapsed(offset: 4)));
        await t.pump();
        expect(c.read(query), 'abcXdef', reason: 'premise: a rebuild ran');
        final now = _controller(t);
        expect(now.text, 'abcXdef');
        expect(now.selection, const TextSelection.collapsed(offset: 4),
            reason: 'THE defect (C-5): the rebuilt box put the cursor at the '
                'end (offset 7)');
      });

      testWidgets('the controller is disposed when the box goes', (t) async {
        await _open(t, screen, o);
        final c = _controller(t);
        expect(() => ChangeNotifier.debugAssertNotDisposed(c), returnsNormally,
            reason: 'premise: live while the box is shown');
        await t.pumpWidget(const SizedBox());
        expect(
            () => ChangeNotifier.debugAssertNotDisposed(c), throwsFlutterError,
            reason: 'THE defect (C-5): the controller was never disposed');
      });

      testWidgets(
          'control: the query provider is the source of truth — a reset from '
          'outside clears the box, in the same controller', (t) async {
        final c = await _open(t, screen, o);
        await t.enterText(find.byType(TextField), 'abc');
        await t.pump();
        final before = _controller(t);
        c.read(query.notifier).state = '';
        await t.pump();
        expect(_controller(t).text, isEmpty,
            reason: 'a provider reset must still clear the box');
        c.read(query.notifier).state = 'set elsewhere';
        await t.pump();
        expect(_controller(t).text, 'set elsewhere');
        expect(
            _controller(t).selection, const TextSelection.collapsed(offset: 13),
            reason: 'an outside value puts the cursor at its end, as before');
        // The identity half of this control holds only once C-5 is fixed;
        // the text half is the behaviour that must be kept.
        expect(identical(_controller(t), before), isTrue,
            reason: 'one controller for the life of the box');
      });
    });
  }
}
