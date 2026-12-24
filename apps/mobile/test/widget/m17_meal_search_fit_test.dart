import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/nutrition/data/nutrition_service.dart';
import 'package:circle_fitness/features/nutrition/presentation/meals_dashboard_screen.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fit_matrix.dart';
import '../support/member_switch_server.dart';

// Mission 17 · UX-42 · Add Meal's "Searching food database…" line at large
// text and on narrow phones.
//
// Found by a fit-matrix sweep of the Add Meal sheet (the sweep UX-36 left:
// cplus-run/mission17/ux42/probe_meal_v1.log): opened, with results, offline,
// and with a food selected, only one thing overflowed, and in every one of
// them — the line shown while OpenFoodFacts is searched
// (meals_dashboard_screen.dart:1295), a spinner and a text in a Row that
// could not wrap: on a 320 dp phone at every size, and from 1.3x on every
// phone in the test font. The text now takes the rest of the line and wraps,
// as the failure line under it does (NUT-2). Nothing is shrunk.
//
// Harness: NUT-2's — the real sheet over the two-member PostgREST, a signed-in
// member, OpenFoodFacts answered by a fake adapter held until the test lets it
// go, so the sheet is caught searching. MOCKED.
// HOW TO SEE IT FAIL: meals_dashboard_screen.dart from
// cplus-run/mission17/before_copies/ux42/ (failfirst/m17_ux42_prefix.log).

const _searching = 'Searching food database…';

class _Held implements HttpClientAdapter {
  Completer<void> gate = Completer<void>();
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    await gate.future;
    return ResponseBody.fromString(jsonEncode({'products': []}), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final server = MemberSwitchServer();
  final held = _Held();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    NutritionService.openFoodFacts.httpClientAdapter = held;
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    held.gate = Completer<void>();
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// The sheet, searched, with OpenFoodFacts not answered yet.
  Future<void> searching(WidgetTester t) async {
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => showModalBottomSheet<void>(
                context: ctx,
                isScrollControlled: true,
                builder: (_) => AddMealSheet(onLogged: () {}),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await settle(t);
    await t.enterText(find.widgetWithText(TextField, 'Search foods'), 'oats');
    await settle(t, 10);
  }

  Future<void> close(WidgetTester t) async {
    if (!held.gate.isCompleted) held.gate.complete();
    await settle(t, 4);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  for (final MapEntry(key: w, value: h) in fitPhones.entries) {
    for (final s in fitScales) {
      testWidgets('$w dp at ${s}x: the searching line fits, nothing shrunk',
          (t) async {
        final seen = recordOverflows();
        fitWindow(t, w, h, s);
        await searching(t);
        expect(find.text(_searching), findsOneWidget, reason: 'premise');
        expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
            reason: 'THE defect: the searching line overflowed');
        expectTextNotShrunk(t, find.byType(MaterialApp), s);
        // M17 · UX-51: and no text cut off by a fixed-size box.
        expectNoTextClipped(t, find.byType(MaterialApp));
        await close(t);
      });
    }
  }

  testWidgets(
      'control at 1x (860 dp): the spinner and the words on one line, as '
      'before', (t) async {
    fitWindow(t, 860, 932, 1.0);
    await searching(t);
    final words = t.getRect(find.text(_searching));
    final spinner = t.getRect(find.byType(CircularProgressIndicator).last);
    expect(words.left, greaterThan(spinner.right));
    expect((words.center.dy - spinner.center.dy).abs(), lessThan(8));
    expectWholeOnOneLine(t, find.text(_searching));
    await close(t);
  });
}
