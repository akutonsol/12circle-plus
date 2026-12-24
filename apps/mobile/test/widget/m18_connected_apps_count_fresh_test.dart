// Mission 18 · CH-3: the Profile "Connected apps" count went stale after a
// connect or disconnect.
//
// `connectedAppsCountProvider` is kept alive and watches only the signed-in
// user, and nothing re-read it after Connected Apps changed a row: a member
// who connected their first app came back to a Profile row with no count
// until the app restarted or the account changed. The provider's own doc
// says it reads the same rows as the screen behind it "so the row and the
// screen behind it cannot disagree". Now the row reads the count again when
// the member comes back from Connected Apps.
//
// The count's own read is a provider override (counted); Connected Apps is a
// stand-in page that "connects" one app and goes back.
//
// HOW TO SEE IT FAIL: run against cb3b883's profile_screen.dart: after the
// return the count was read once and no badge is shown.
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/domain/connected_apps.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000c4003';

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  var connected = 0;
  var reads = 0;

  Future<void> pumpFrames(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(600, 2400);
    addTearDown(t.view.reset);
    final router = GoRouter(initialLocation: '/profile', routes: [
      GoRoute(path: '/profile', builder: (_, __) => const ProfileScreen()),
      GoRoute(
        path: '/integrations',
        builder: (context, __) => Scaffold(
          body: TextButton(
            onPressed: () {
              connected++; // the member connects one app here
              context.pop();
            },
            child: const Text('connect one and go back'),
          ),
        ),
      ),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => {
              'id': _uid,
              'role': 'client',
              'first_name': 'Ana',
              'last_name': 'Lee',
            }),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        connectedAppsCountProvider.overrideWith((ref) async {
          reads++;
          return connected;
        }),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await pumpFrames(t);
  }

  /// The trailing figure on the (first, counted) Connected apps row, or null.
  String? badge(WidgetTester t) {
    final row = find
        .ancestor(of: find.text('Connected apps'), matching: find.byType(Row))
        .first;
    final texts = t
        .widgetList<Text>(find.descendant(of: row, matching: find.byType(Text)))
        .map((w) => w.data)
        .where((d) => d != 'Connected apps')
        .toList();
    return texts.isEmpty ? null : texts.single;
  }

  testWidgets('back from Connected Apps, the count is read again', (t) async {
    connected = 0;
    reads = 0;
    await open(t);
    expect(badge(t), isNull, reason: 'premise: nothing connected, no badge');
    expect(reads, 1);

    await t.ensureVisible(find.text('Connected apps').first);
    await t.tap(find.text('Connected apps').first);
    await pumpFrames(t);
    await t.tap(find.text('connect one and go back'));
    await pumpFrames(t);

    expect(reads, 2, reason: 'THE defect: the count was never read again');
    expect(badge(t), '1');
  });

  // Profile has a second "Connected apps" row further down (no count of its
  // own) that opens the same page: coming back through it counts too.
  testWidgets('a disconnect, through the second row, is counted the same way',
      (t) async {
    connected = 2;
    reads = 0;
    await open(t);
    expect(find.text('Connected apps'), findsNWidgets(2), reason: 'premise');
    expect(badge(t), '2');

    await t.ensureVisible(find.text('Connected apps').last);
    await t.tap(find.text('Connected apps').last);
    await pumpFrames(t);
    connected = 0; // both disconnected on that page
    await t.tap(find.text('connect one and go back'));
    await pumpFrames(t);
    // The stand-in added one back: 1 connected now.
    expect(badge(t), '1');
  });
}
