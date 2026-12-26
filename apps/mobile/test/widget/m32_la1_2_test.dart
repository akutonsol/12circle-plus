import 'dart:convert';

import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 32 · LA-1 · item 2 (sweep_qa finding 2, class M27R B4-F4): the
// marketplace commission rate after a lost answer.
//
// The `platform_settings` upsert commits, then the answer is lost
// (`http.ClientException`). `setMarketplaceCommission` turned every error
// into `false`, so the card's `marketplaceCommissionProvider` (never
// disposed) was not read again: the admin cancels the "not saved" dialog and
// the card still shows 10% while the server takes 15% — and the next Edit
// opens at 10% and can save it back. Now the service keeps the error
// (`lastError`) and a lost answer is followed by the same re-read as a save.
// The dialog's words are unchanged (C.5 #4), and a refusal the server
// answered still reads nothing.
//
// MOCKED: support/row_checking_postgrest.dart, extended with a stored rate
// (real card, real dialog, real service).
// HOW TO SEE IT FAIL: admin_dashboard_screen.dart / platform_settings_service
// .dart at 39be922 (log eng_la1_2_before.*).

const _uid = '00000000-0000-4000-8000-00000032a102';
const _notSaved =
    'The rate was not updated. You may not have permission. Nothing was saved.';

enum _Upsert { ok, lostAfterCommit, lostBeforeCommit, refused }

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// The stored `marketplace_commission_rate`.
  String stored = '0.1000';
  _Upsert upsert = _Upsert.ok;
  int rateReads = 0;
  int rateWrites = 0;

  @override
  void reset() {
    super.reset();
    stored = '0.1000';
    upsert = _Upsert.ok;
    rateReads = 0;
    rateWrites = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/platform_settings')) {
      if (request.method == 'GET') {
        rateReads++;
        reads['platform_settings'] = {'value': stored};
        return super.send(request);
      }
      rateWrites++;
      final body =
          jsonDecode((request as http.Request).body) as Map<String, dynamic>;
      switch (upsert) {
        case _Upsert.refused:
          return http.StreamedResponse(
              Stream.value(utf8.encode(
                  jsonEncode({'message': 'refused', 'code': '42501'}))),
              403,
              request: request,
              headers: {'content-type': 'application/json'});
        case _Upsert.lostBeforeCommit:
          throw http.ClientException('Connection refused', request.url);
        case _Upsert.lostAfterCommit:
          stored = body['value'] as String;
          throw http.ClientException(
              'Connection closed before full header was received',
              request.url);
        case _Upsert.ok:
          stored = body['value'] as String;
          return http.StreamedResponse(const Stream.empty(), 201,
              request: request);
      }
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(server.reset);

  Future<void> frames(WidgetTester t, [int n = 6]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        platformStatsProvider.overrideWith((ref) async => <String, dynamic>{}),
        recentUsersProvider.overrideWith((ref) async => const []),
      ],
      child: const MaterialApp(home: AdminDashboardScreen()),
    ));
    await frames(t);
    expect(find.textContaining('10.0% on marketplace'), findsOneWidget,
        reason: 'premise: the card shows the stored 10%');
  }

  /// Opens Edit, moves the rate to 15% and saves.
  Future<void> saveFifteen(WidgetTester t) async {
    await t.tap(find.text('Edit'));
    await t.pumpAndSettle();
    t.widget<Slider>(find.byType(Slider)).onChanged!(15.0);
    await t.pump();
    expect(find.text('15.0%'), findsWidgets, reason: 'premise: 15% chosen');
    await t.tap(find.text('Save'));
    await frames(t);
  }

  Future<void> cancel(WidgetTester t) async {
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    await frames(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets(
      'THE defect: the rate was stored but its answer was lost; the card is '
      'read again and shows 15%', (t) async {
    await open(t);
    final readsBefore = server.rateReads;
    server.upsert = _Upsert.lostAfterCommit;
    await saveFifteen(t);
    expect(server.rateWrites, 1, reason: 'premise: one upsert');
    expect(server.stored, '0.1500', reason: 'premise: the server took 15%');
    expect(find.text(_notSaved), findsOneWidget,
        reason: 'unchanged: the dialog says it as before (C.5 #4)');
    await cancel(t);
    expect(server.rateReads, readsBefore + 1,
        reason: 'THE defect (B4-F4 class): no re-read after a lost answer');
    expect(find.textContaining('15.0% on marketplace'), findsOneWidget,
        reason: 'THE defect: the card kept the old 10%');
    expect(t.takeException(), isNull);
    await close(t);
  });

  testWidgets(
      'control: a lost answer that did NOT store it: read again, and the card '
      'still shows 10%', (t) async {
    await open(t);
    final readsBefore = server.rateReads;
    server.upsert = _Upsert.lostBeforeCommit;
    await saveFifteen(t);
    expect(server.stored, '0.1000', reason: 'premise: nothing stored');
    expect(find.text(_notSaved), findsOneWidget);
    await cancel(t);
    expect(server.rateReads, readsBefore + 1);
    expect(find.textContaining('10.0% on marketplace'), findsOneWidget,
        reason: "the server's truth: an unsaved rate is never shown");
    await close(t);
  });

  testWidgets(
      'control: a refusal the server answered (403) reads nothing, as today',
      (t) async {
    await open(t);
    final readsBefore = server.rateReads;
    server.upsert = _Upsert.refused;
    await saveFifteen(t);
    expect(server.rateWrites, 1, reason: 'premise');
    expect(find.text(_notSaved), findsOneWidget);
    await cancel(t);
    expect(server.rateReads, readsBefore,
        reason: 'a refusal changed nothing: no re-read');
    expect(find.textContaining('10.0% on marketplace'), findsOneWidget);
    await close(t);
  });

  testWidgets('control: a saved rate closes the dialog and is read again',
      (t) async {
    await open(t);
    final readsBefore = server.rateReads;
    await saveFifteen(t);
    await t.pumpAndSettle();
    expect(find.text(_notSaved), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
    expect(server.rateReads, readsBefore + 1);
    expect(find.textContaining('15.0% on marketplace'), findsOneWidget);
    await close(t);
  });
}
