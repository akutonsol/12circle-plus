import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/classes/presentation/create_class_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/two_member_postgrest.dart';

// Mission 17 · MNY-1 · New class: a paid class's price is sent as typed, or
// refused and said.
//
// Before the fix the price was read with `double.tryParse`: "25,50" (a comma
// keyboard), "$25" or "abc" came back null, and the class the coach had marked
// "Charge for this class" was created with no price — free to join. "-25" was
// sent as -25. The field had the plain number keyboard: no decimal key on iOS.
// Now the price is read as measured values are (decimal_input.dart); one that
// cannot be read is said, as a missing title is, and nothing is sent. A blank
// price is unchanged (sent as no price; whether a paid class needs one is the
// owner's call, as R1-5 made it for a vendor's event).
//
// Harness: the real form and class service over the fake server, signed in as
// coach A (create_class_keeps_its_owner_test.dart). MOCKED.
// HOW TO SEE IT FAIL: create_class_screen.dart from
// cplus-run/mission17/before_copies/mny1/.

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

  Iterable<Sent> inserts() =>
      server.writes.where((s) => s.table == 'classes' && s.method == 'POST');

  Finder priceField() => find.descendant(
      of: find
          .ancestor(of: find.text('Price (USD)'), matching: find.byType(Column))
          .first,
      matching: find.byType(TextField));

  /// The form for coach A, titled, marked paid, with [price] typed.
  Future<void> open(WidgetTester t, {String? price}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 3000);
    addTearDown(t.view.reset);
    await t.runAsync(() => signInAs(memberA));
    final c = ProviderContainer();
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
        container: c, child: const MaterialApp(home: CreateClassScreen())));
    await settleReal(t);
    expect(find.text('New Class'), findsOneWidget, reason: 'premise');
    await t.enterText(find.byType(TextField).first, 'Paid yoga');
    final paid = find.descendant(
        of: find.ancestor(
            of: find.text('Charge for this class'), matching: find.byType(Row)),
        matching: find.byType(Switch));
    await t.tap(paid);
    await t.pump();
    expect(find.text('Members pay to register.'), findsOneWidget,
        reason: 'premise: marked paid');
    if (price != null) await t.enterText(priceField(), price);
    await t.pump();
  }

  Future<void> publish(WidgetTester t) async {
    await t.ensureVisible(find.text('Publish Class'));
    await t.pump();
    await t.tap(find.text('Publish Class'));
    await settleReal(t);
  }

  testWidgets('"25,50" is sent as 25.5', (t) async {
    await open(t, price: '25,50');
    await publish(t);
    expect(inserts(), hasLength(1), reason: 'premise: created');
    expect(inserts().single.json['price'], 25.5,
        reason: 'THE defect: sent with no price — a free class');
    await unmountAll(t);
  });

  for (final typed in [r'$25', 'abc', '-25', '1,200']) {
    testWidgets('"$typed" is refused and said; nothing is sent', (t) async {
      await open(t, price: typed);
      await publish(t);
      expect(inserts(), isEmpty,
          reason: 'THE defect: "$typed" was sent (no price, or negative)');
      expect(find.textContaining('Check the price: "$typed"'), findsOneWidget);
      expect(find.text('New Class'), findsOneWidget, reason: 'still open');
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  }

  testWidgets('the price field has a decimal key', (t) async {
    await open(t);
    expect(t.widget<TextField>(priceField()).keyboardType, decimalKeyboard,
        reason: 'THE defect');
    await unmountAll(t);
  });

  testWidgets(
      'control: "25" is sent as 25; a blank price is sent as none, as '
      'before', (t) async {
    await open(t, price: '25');
    await publish(t);
    expect(inserts().single.json['price'], 25);
    await unmountAll(t);
    server.reset();
    await open(t, price: '');
    await publish(t);
    expect(inserts().single.json['price'], isNull);
    expect(reported, isEmpty);
    await unmountAll(t);
  });
}
