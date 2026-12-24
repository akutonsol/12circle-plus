// Mission 19 device run · diagnostic for D8's fit001 failure ("pumpAndSettle
// timed out" mounting AppShell under dart_defines/dev.json). Mounts the shell
// exactly as fit001_client_nav_device_test.dart does, pumps for 15 s, and
// says what is still animating: indicators on screen, and the frames the
// scheduler still has queued. It asserts nothing; it reports.

import 'package:circle_fitness/core/constants/app_constants.dart';
import 'package:circle_fitness/core/router/app_shell.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'm19_device_support.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    mark('STATE diag supabaseUrl="${AppConstants.supabaseUrl}"');
    await Supabase.initialize(
      url: AppConstants.supabaseUrl,
      publishableKey: AppConstants.supabaseAnonKey,
    );
  });

  testWidgets('what keeps the shell from settling', (t) async {
    final router = GoRouter(initialLocation: '/home', routes: [
      GoRoute(
          path: '/home',
          builder: (_, __) => const AppShell(
              currentLocation: '/home', child: Text('AT /home'))),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider
            .overrideWith((ref) async => <String, dynamic>{'role': 'client'}),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    for (var i = 0; i < 60; i++) {
      await realWait(const Duration(milliseconds: 250));
      await t.pump();
    }
    final sched = SchedulerBinding.instance;
    mark('STATE diag transientCallbacks=${sched.transientCallbackCount} '
        'hasScheduledFrame=${sched.hasScheduledFrame}');
    for (final type in [
      CircularProgressIndicator,
      LinearProgressIndicator,
      RefreshProgressIndicator,
    ]) {
      final found = find.byType(type).evaluate();
      for (final e in found) {
        final path = <String>[];
        e.visitAncestorElements((a) {
          final n = a.widget.runtimeType.toString();
          if (!n.startsWith('_') && path.length < 12) path.add(n);
          return true;
        });
        mark('STATE diag $type under ${path.join(' < ')}');
      }
      if (found.isEmpty) mark('STATE diag no $type');
    }
    final tickers = find.byWidgetPredicate((w) =>
        w.runtimeType.toString().contains('Shimmer') ||
        w.runtimeType.toString().contains('Skeleton') ||
        w.runtimeType.toString().contains('Pulse'));
    for (final e in tickers.evaluate()) {
      mark('STATE diag animated widget ${e.widget.runtimeType}');
    }
    final texts = find
        .byType(Text)
        .evaluate()
        .map((e) {
          final w = e.widget as Text;
          return w.data ?? w.textSpan?.toPlainText() ?? '';
        })
        .where((s) => s.isNotEmpty)
        .take(40)
        .toList();
    mark('STATE diag texts=$texts');
    await ready(t, 'diag_shell', hold: const Duration(seconds: 8));
    await t.pumpWidget(const SizedBox());
  });
}
