import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:circle_fitness/features/coach/presentation/coach_packages_screen.dart';
import 'package:circle_fitness/features/coach/presentation/coach_pricing_sheet.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/payments/data/payment_service.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/packages_server.dart';

// Mission 17 · MNY-1 · a coach's prices are saved as typed, or refused and
// said — never replaced.
//
// Before the fix, the package editor and the monthly price sheet read a price
// with `double.tryParse`:
//  * an existing session tier edited to "449,50" (a comma keyboard), "$449" or
//    "abc" was saved as 0 — and a tier at 0 is DELETED;
//  * a single package's "49,99" was saved at $0; "-5" at -$5;
//  * a stored $49.99 was put back in its field as "50", so opening the package
//    and saving it unchanged wrote $50 (the price sheet likewise);
//  * every price field had the plain number keyboard: no decimal key on iOS;
//  * a client's Custom Price refused "149,50", took "149.999", and confirmed
//    $149.50 as "Custom price set to $150/mo."
// Now every price is read as measured values are (decimal_input.dart): a point
// or a comma for the cents. One that cannot be read is said in the editor, in
// those readers' words, and nothing is written. An EMPTY price is unchanged
// (a blank tier is "not offered"; whether $0 is a price is undecided).
//
// Harness: the real screens over the fake packages server
// (packages_pricing_failures_said_test.dart). MOCKED.
// HOW TO SEE IT FAIL: the files from cplus-run/mission17/before_copies/mny1/.

Map<String, Object?> _pkg(String id, String name,
        {String type = 'monthly', num price = 99, int sessions = 0}) =>
    {
      'id': id,
      'coach_id': userA,
      'type': type,
      'name': name,
      'price': price,
      'sessions': sessions,
      'description': '',
      'active': true
    };

class _Payments extends PaymentService {}

void main() {
  final server = PackagesServer();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initPackagesSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    await Supabase.instance.client.auth.recoverSession(sessionFor(userA));
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pumpApp(WidgetTester t, Widget app) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(overrides: [
      paymentServiceProvider.overrideWithValue(_Payments()),
      coachConnectStatusProvider.overrideWith(
          (ref) async => const {'connected': true, 'charges_enabled': true}),
    ], child: app));
    await settle(t);
  }

  Iterable<String> packageWrites() =>
      server.writes.where((w) => w.contains('coach_packages'));

  /// The text field under the label [label] in the editor.
  Finder fieldUnder(String label) => find.descendant(
      of: find
          .ancestor(of: find.text(label), matching: find.byType(Column))
          .first,
      matching: find.byType(TextField));

  String textOf(WidgetTester t, Finder f) =>
      t.widget<TextField>(f).controller!.text;

  group('Coach Packages · the editor', () {
    Future<void> open(WidgetTester t) =>
        pumpApp(t, const MaterialApp(home: CoachPackagesScreen()));

    const saveTiers = 'Save session packages';
    const saveOne = 'Save package';
    const perSession = r'Price ($/session)';

    Finder button(String text) => find.ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton));

    Future<void> tapSave(WidgetTester t, String text) async {
      await t.ensureVisible(button(text));
      await t.tap(button(text), warnIfMissed: false);
      await settle(t);
    }

    Future<void> newPackage(WidgetTester t) async {
      await t.tap(find.text('New Package'));
      await settle(t);
      expect(find.text(perSession), findsOneWidget,
          reason: 'premise: the editor');
    }

    Future<void> editTiers(WidgetTester t) async {
      server.packages.addAll([
        for (final s in [4, 8])
          _pkg('b$s', 'Pack $s', type: 'bulk', price: s * 100, sessions: s),
      ]);
      await open(t);
      await newPackage(t);
      await t.tap(find.text('Session Package').last);
      await settle(t);
      expect(find.text('400'), findsOneWidget, reason: 'premise: tiers read');
    }

    Finder tier4(WidgetTester t) => find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == '400');

    testWidgets(
        'a session tier edited to "449,50" is saved at 449.50, not '
        'deleted', (t) async {
      await editTiers(t);
      await t.enterText(tier4(t), '449,50');
      await tapSave(t, saveTiers);
      expect(server.packages.where((p) => p['id'] == 'b4'), hasLength(1),
          reason: 'THE defect: the 4-session tier was deleted');
      expect(
          server.packages.singleWhere((p) => p['id'] == 'b4')['price'], 449.5,
          reason: 'THE defect');
      expect(find.text(saveTiers), findsNothing, reason: 'saved: closed');
      expect(reported, isEmpty);
    });

    for (final typed in [r'$449', 'abc', '-449', '1,200']) {
      testWidgets(
          'a session tier edited to "$typed" is refused and said; no '
          'tier is touched', (t) async {
        await editTiers(t);
        final before = [for (final p in server.packages) Map.of(p)];
        await t.enterText(tier4(t), typed);
        await tapSave(t, saveTiers);
        expect(packageWrites(), isEmpty,
            reason: 'THE defect: "$typed" was saved as 0 (the tier deleted)');
        expect(server.packages, before);
        expect(find.textContaining('Check the 4-session price: "$typed"'),
            findsOneWidget);
        expect(find.text(saveTiers), findsOneWidget, reason: 'still open');
        expect(reported, isEmpty);
      });
    }

    testWidgets('a new package typed "49,99" is saved at 49.99', (t) async {
      await open(t);
      await newPackage(t);
      await t.enterText(fieldUnder('Name'), 'Single');
      await t.enterText(fieldUnder(perSession), '49,99');
      await tapSave(t, saveOne);
      expect(server.packages.single['price'], 49.99,
          reason: r'THE defect: saved at $0');
      expect(find.text(saveOne), findsNothing, reason: 'saved: closed');
    });

    for (final typed in ['-5', r'$49', '49.999']) {
      testWidgets('a new package typed "$typed" is refused and said',
          (t) async {
        await open(t);
        await newPackage(t);
        await t.enterText(fieldUnder('Name'), 'Single');
        await t.enterText(fieldUnder(perSession), typed);
        await tapSave(t, saveOne);
        expect(packageWrites(), isEmpty,
            reason: 'THE defect: "$typed" was saved');
        expect(
            find.textContaining('Check the price: "$typed"'), findsOneWidget);
        expect(find.text(saveOne), findsOneWidget, reason: 'still open');
      });
    }

    testWidgets('a hybrid with "4.5" sessions is refused, not saved with 0',
        (t) async {
      await open(t);
      await newPackage(t);
      await t.tap(find.text('Hybrid Membership').last);
      await settle(t);
      await t.enterText(fieldUnder('Name'), 'Hybrid');
      await t.enterText(fieldUnder(r'Price ($/month)'), '300');
      await t.enterText(fieldUnder('Sessions included per month'), '4.5');
      await tapSave(t, saveOne);
      expect(packageWrites(), isEmpty,
          reason: 'THE defect: saved with 0 sessions');
      expect(
          find.textContaining(
              'Check the sessions included per month: "4.5" is not a whole number.'),
          findsOneWidget);
    });

    testWidgets(
        r'a stored $49.99 package shows 49.99, and saved unchanged it '
        r'stays $49.99', (t) async {
      server.packages.add(_pkg('m1', 'Monthly', price: 49.99));
      await open(t);
      await t.tap(find.byIcon(Icons.more_horiz).first);
      await settle(t);
      await t.tap(find.text('Edit').last);
      await settle(t);
      expect(find.text('Edit Package'), findsOneWidget, reason: 'premise');
      expect(textOf(t, fieldUnder(r'Price ($/month)')), '49.99',
          reason: 'THE defect: shown as 50');
      await tapSave(t, saveOne);
      expect(server.packages.single['price'], 49.99,
          reason: r'THE defect: saved unchanged, it became $50');
    });

    testWidgets('every price field has a decimal key', (t) async {
      await editTiers(t);
      final tierFields = find.byWidgetPredicate(
          (w) => w is TextField && w.decoration?.hintText == 'Price');
      expect(tierFields, findsNWidgets(4), reason: 'premise: four tiers');
      for (final f in t.widgetList<TextField>(tierFields)) {
        expect(f.keyboardType, decimalKeyboard, reason: 'THE defect');
      }
      await t.tap(find.text('Single Session').last);
      await settle(t);
      expect(t.widget<TextField>(fieldUnder(perSession)).keyboardType,
          decimalKeyboard,
          reason: 'THE defect');
    });

    testWidgets(
        'control: "350" and a whole stored price are as before; a '
        'blank single price is still saved as 0 (undecided, unchanged)',
        (t) async {
      server.packages.add(_pkg('m1', 'Monthly', price: 120));
      await open(t);
      await t.tap(find.byIcon(Icons.more_horiz).first);
      await settle(t);
      await t.tap(find.text('Edit').last);
      await settle(t);
      expect(textOf(t, fieldUnder(r'Price ($/month)')), '120');
      await t.enterText(fieldUnder(r'Price ($/month)'), '350');
      await tapSave(t, saveOne);
      expect(server.packages.single['price'], 350);
      await newPackage(t);
      await t.enterText(fieldUnder('Name'), 'Blank');
      await t.enterText(fieldUnder(perSession), '');
      await tapSave(t, saveOne);
      expect(server.packages.last['price'], 0);
      expect(reported, isEmpty);
    });
  });

  group('the monthly price sheet', () {
    Future<void> open(WidgetTester t) async {
      await pumpApp(
          t,
          MaterialApp(
              home: Scaffold(
                  body: Builder(
                      builder: (c) => TextButton(
                          onPressed: () => showCoachPricingSheet(c),
                          child: const Text('open'))))));
      await t.tap(find.text('open'));
      await settle(t);
    }

    String? saved() {
      final w = server.writes.where((w) => w.contains('user_profiles'));
      return w.isEmpty ? null : w.single;
    }

    testWidgets('"149,50" is saved at 149.5', (t) async {
      await open(t);
      await t.enterText(find.byType(TextField), '149,50');
      await t.tap(find.text('Save price'));
      await settle(t);
      expect(saved(), contains('"pricing_monthly":149.5'),
          reason: r'THE defect: refused as "above $0"');
      expect(find.textContaining('Pricing updated'), findsOneWidget);
    });

    testWidgets(r'a stored $149.50 shows 149.50; saved unchanged it stays',
        (t) async {
      server.pricingMonthly = 149.5;
      await open(t);
      expect(t.widget<TextField>(find.byType(TextField)).controller!.text,
          '149.50',
          reason: 'THE defect: shown as 150');
      await t.tap(find.text('Save price'));
      await settle(t);
      expect(saved(), contains('"pricing_monthly":149.5'),
          reason: r'THE defect: saved as $150');
    });

    testWidgets('"1,200" is refused and says why', (t) async {
      await open(t);
      await t.enterText(find.byType(TextField), '1,200');
      await t.tap(find.text('Save price'));
      await settle(t);
      expect(saved(), isNull);
      expect(find.textContaining('Check the price: "1,200"'), findsOneWidget,
          reason: r'THE defect: "Enter a monthly price above $0."');
    });

    testWidgets('the field has a decimal key', (t) async {
      await open(t);
      expect(t.widget<TextField>(find.byType(TextField)).keyboardType,
          decimalKeyboard,
          reason: 'THE defect');
    });

    testWidgets(
        r'control: blank or 0 still says "Enter a monthly price above '
        r'$0."', (t) async {
      await open(t);
      for (final typed in ['', '0']) {
        await t.enterText(find.byType(TextField), typed);
        await t.tap(find.text('Save price'));
        await settle(t);
        expect(find.text(r'Enter a monthly price above $0.'), findsOneWidget);
      }
      expect(saved(), isNull);
    });
  });

  group('a client\'s Custom Price', () {
    Future<void> open(WidgetTester t) async {
      await pumpApp(
          t,
          MaterialApp(
              home: Scaffold(
                  body: Builder(
                      builder: (c) => TextButton(
                          onPressed: () =>
                              showCustomPriceDialogForTest(c, 'client-1'),
                          child: const Text('open'))))));
      await t.tap(find.text('open'));
      await settle(t);
      expect(find.text('Custom Price'), findsOneWidget, reason: 'premise');
    }

    Future<void> saveAs(WidgetTester t, String typed) async {
      await t.enterText(find.byType(TextField), typed);
      await t.tap(find.text('Save'));
      await settle(t);
    }

    Iterable<String> priceWrites() =>
        server.writes.where((w) => w.contains('coach_client_relationships'));

    testWidgets('"149,50" is saved at 149.5 and said with its cents',
        (t) async {
      await open(t);
      await saveAs(t, '149,50');
      expect(priceWrites(), hasLength(1),
          reason: 'THE defect: refused as not a number');
      expect(priceWrites().single, contains('"monthly_price":149.5'));
      expect(find.text(r'Custom price set to $149.50/mo.'), findsOneWidget);
    });

    testWidgets('"149.5" is said with its cents, not as \$150', (t) async {
      await open(t);
      await saveAs(t, '149.5');
      expect(priceWrites().single, contains('"monthly_price":149.5'),
          reason: 'premise: saved');
      expect(find.text(r'Custom price set to $149.50/mo.'), findsOneWidget,
          reason: r'THE defect: "Custom price set to $150/mo."');
    });

    testWidgets('"149.999" is refused, as a third decimal is everywhere',
        (t) async {
      await open(t);
      await saveAs(t, '149.999');
      expect(priceWrites(), isEmpty, reason: 'THE defect: 149.999 was saved');
      expect(find.text('Enter the monthly price as a number, like 150.'),
          findsOneWidget);
    });

    testWidgets('the field has a decimal key', (t) async {
      await open(t);
      expect(t.widget<TextField>(find.byType(TextField)).keyboardType,
          decimalKeyboard,
          reason: 'THE defect');
    });

    testWidgets('control: "1,500" is refused; "150" is "\$150/mo."', (t) async {
      await open(t);
      await saveAs(t, '1,500');
      expect(priceWrites(), isEmpty);
      expect(find.text('Enter the monthly price as a number, like 150.'),
          findsOneWidget);
      await saveAs(t, '150');
      expect(find.text(r'Custom price set to $150/mo.'), findsOneWidget);
      expect(priceWrites(), hasLength(1));
    });

    testWidgets('control: blank clears, as the dialog says', (t) async {
      await open(t);
      await saveAs(t, '');
      expect(find.text('Custom price cleared — using your standard rate.'),
          findsOneWidget);
      expect(priceWrites().single, contains('"monthly_price":null'));
    });
  });
}
