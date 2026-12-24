import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/payments/domain/payment_provider.dart';
import 'package:circle_fitness/features/payments/presentation/manage_subscription_screen.dart';
import 'package:circle_fitness/features/payments/presentation/upgrade_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// J12 (P5 app-journey audit, P3): rows of Manage Subscription and Upgrade
// overflowed at 320 dp -- an action row whose label ("Manage billing & payment
// method") had no flex, and a plan card whose name/tagline column and price sat
// in a Row with nothing allowed to give way.

const _uid = '00000000-0000-4000-8000-0000000320dp';

void main() {
  late ProfileReadPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<List<String>> overflowsOn(WidgetTester tester, Widget screen,
      double textScale) async {
    final overflows = <String>[];
    final original = FlutterError.onError;
    FlutterError.onError = (d) {
      if (d.exceptionAsString().contains('overflowed')) {
        overflows.add('${d.exceptionAsString().split('\n').first} @ ${RegExp(r'lib/[^:]+:[0-9]+').firstMatch(d.toString())?.group(0)}');
      } else {
        original?.call(d);
      }
    };
    try {
      await tester.binding.setSurfaceSize(const Size(320, 3200));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
          mySubscriptionsProvider.overrideWith((ref) async => const []),
          myCoachesProvider.overrideWith((ref) async => const [
                {
                  'coach_id': 'coach-a',
                  'coach': {'first_name': 'Alexandra', 'last_name': 'Johnson-Whitfield'},
                }
              ]),
          membershipTierProvider.overrideWith((ref) async => null),
          assignedCoachProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(
          home: screen,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
        ),
      ));
      await tester.pumpAndSettle();
    } finally {
      FlutterError.onError = original;
    }
    return overflows;
  }

  for (final scale in [1.0, 1.3]) {
    testWidgets('Manage Subscription at 320 dp, ${scale}x text: no overflow',
        (tester) async {
      expect(await overflowsOn(tester, const ManageSubscriptionScreen(), scale),
          isEmpty, reason: 'THE defect: a row overflowed at 320 dp');
    });

    testWidgets('Upgrade at 320 dp, ${scale}x text: no overflow', (tester) async {
      expect(await overflowsOn(tester, const UpgradeScreen(), scale), isEmpty,
          reason: 'THE defect: a plan card overflowed at 320 dp');
    });
  }
}
