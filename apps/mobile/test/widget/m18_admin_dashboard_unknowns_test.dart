import 'dart:async';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/data/platform_settings_service.dart';
import 'package:circle_fitness/features/admin/domain/admin_provider.dart';
import 'package:circle_fitness/features/admin/presentation/admin_dashboard_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// M18 AW-9 · the admin "Marketplace commission" card: the service answered
// 0.10 for a FAILED read (`catch (_) { return 0.10; }`) and the card drew
// `valueOrNull ?? 0.10`, so a stored 15% read as "10.0%" when the read failed
// or was still in flight, and Edit opened at 10% (saving it wrote 10% over
// 15%). A failed save (`catch (_) { return false; }`) closed the dialog with
// nothing said. Now: '—' and the failure said, Edit only for a rate that was
// read; a failed save keeps the dialog open and says nothing was saved (the
// sibling admin writes' words), recorded.
//
// M18 AW-14 · "Newest Members" drew its heading over nothing while loading and
// when the read failed; the stats card beside it says its own failure.

const _uid = '00000000-0000-4000-8000-0000000a0009';

/// Fails the `platform_settings` read when [failRead] is set.
class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  bool failRead = false;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (failRead &&
        request.method == 'GET' &&
        request.url.path.endsWith('/platform_settings')) {
      throw http.ClientException('Connection refused', request.url);
    }
    return super.send(request);
  }
}

class _Settings extends PlatformSettingsService {
  _Settings({this.read, this.saves = true});
  final Future<double> Function()? read;
  final bool saves;
  int writes = 0;
  int reads = 0;
  Completer<void>? hold;
  @override
  Future<double> getMarketplaceCommission() {
    reads++;
    return read != null ? read!() : Future.value(0.15);
  }

  @override
  Future<bool> setMarketplaceCommission(double rate) async {
    writes++;
    if (hold != null) await hold!.future;
    return saves;
  }
}

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    server.failRead = false;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> open(WidgetTester t, _Settings settings,
      {Future<List<Map<String, dynamic>>> Function()? users}) async {
    // M18 · FT-12: no overflow filter. It swallowed every "overflowed" error
    // for the whole test, so an overflow of the new failure line or the '—'
    // card would not be seen; the dashboard does not overflow at 900 dp
    // (post/final_review/probe_ft12_no_overflow_filter.txt).
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        platformSettingsServiceProvider.overrideWithValue(settings),
        platformStatsProvider.overrideWith((ref) async => <String, dynamic>{}),
        recentUsersProvider.overrideWith(
            (ref) => users != null ? users() : Future.value(const [])),
      ],
      child: const MaterialApp(home: AdminDashboardScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  TextButton edit(WidgetTester t) => t.widget<TextButton>(
      find.ancestor(of: find.text('Edit'), matching: find.byType(TextButton)));

  group('AW-9 commission', () {
    testWidgets('a failed read is not "10.0%"; said; no Edit', (t) async {
      await open(t,
          _Settings(read: () async => throw const SocketException('offline')));
      expect(find.textContaining('10.0%'), findsNothing,
          reason: 'THE defect: the fallback drawn as the stored rate');
      expect(find.textContaining("Couldn't load the commission rate"),
          findsOneWidget);
      expect(find.text('Edit'), findsNothing,
          reason: 'Edit would open at 10% and save it over the real rate');
      await close(t);
    });

    testWidgets('still reading: not "10.0%", Edit not live', (t) async {
      final never = Completer<double>();
      await open(t, _Settings(read: () => never.future));
      expect(find.textContaining('10.0%'), findsNothing);
      expect(edit(t).onPressed, isNull);
      await close(t);
    });

    testWidgets('control: the stored rate is drawn and Edit is live',
        (t) async {
      await open(t, _Settings());
      expect(find.textContaining('15.0%'), findsOneWidget);
      expect(edit(t).onPressed, isNotNull);
      await close(t);
    });

    testWidgets('a failed save keeps the dialog open and says so', (t) async {
      final s = _Settings(saves: false);
      await open(t, s);
      await t.tap(find.text('Edit'));
      await t.pumpAndSettle();
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect(s.writes, 1);
      expect(find.text('Marketplace Commission'), findsOneWidget,
          reason: 'THE defect: the dialog closed as if it had saved');
      expect(find.textContaining('Nothing was saved'), findsOneWidget);
      await close(t);
    });
  });

  testWidgets(
      'review_final FL-3: a save that lands after the dialog was closed is '
      're-read', (t) async {
    final s = _Settings()..hold = Completer<void>();
    await open(t, s);
    final before = s.reads;
    await t.tap(find.text('Edit'));
    await t.pumpAndSettle();
    await t.tap(find.text('Save'));
    await t.pump();
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    s.hold!.complete();
    await t.pumpAndSettle();
    expect(s.writes, 1, reason: 'premise');
    expect(s.reads, before + 1,
        reason: 'the saved rate was not re-read: the card kept the old one');
    await close(t);
  });

  group('AW-9 the service', () {
    test('a failed read throws (recorded), it is not the 10% default',
        () async {
      server.failRead = true;
      await expectLater(PlatformSettingsService().getMarketplaceCommission(),
          throwsA(anything));
      expect(reported.map((f) => f.origin),
          contains('PlatformSettingsService.getMarketplaceCommission'));
    });

    test('control: no stored row is the 10% default, and a stored one is read',
        () async {
      expect(await PlatformSettingsService().getMarketplaceCommission(), 0.10);
      server.reads['platform_settings'] = {'value': '0.1500'};
      expect(await PlatformSettingsService().getMarketplaceCommission(), 0.15);
    });

    // Not recorded (the ERR-G1 canary's action shape); the dialog says it.
    test('a refused save answers false', () async {
      server.mode = WriteMode.serverError;
      expect(await PlatformSettingsService().setMarketplaceCommission(0.2),
          isFalse);
    });
  });

  group('AW-14 Newest Members', () {
    testWidgets('a failed read is said under the heading', (t) async {
      await open(t, _Settings(),
          users: () async => throw const SocketException('offline'));
      expect(find.text('Newest Members'), findsOneWidget);
      expect(find.textContaining("Couldn't load the newest members"),
          findsOneWidget);
      await close(t);
    });

    testWidgets('still reading: a progress mark under the heading', (t) async {
      final never = Completer<List<Map<String, dynamic>>>();
      await open(t, _Settings(), users: () => never.future);
      expect(
          find.descendant(
              of: find
                  .ancestor(
                      of: find.text('Newest Members'),
                      matching: find.byType(Column))
                  .first,
              matching: find.byType(CircularProgressIndicator)),
          findsOneWidget);
      await close(t);
    });
  });
}
