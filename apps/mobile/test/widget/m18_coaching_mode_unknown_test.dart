import 'dart:async';

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coaching_mode/domain/coaching_mode_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

/// M18 AW-5 · `coachingModeProvider` is `valueOrNull ?? selfGuided`, so a
/// coaching-mode read still in flight, or one that FAILED (it is never
/// retried), was named "Self Guided" on Profile and Settings, for a
/// Coach-Guided member too (D4: a read not answered is not an answer). Shown
/// now as the plan chip beside it is (P0-FL-17): '…' while unread, '—' when the
/// read failed; Settings' row reads it again when tapped after a failure.
const _uid = '00000000-0000-4000-8000-0000000a0005';

/// A notifier held in [s]: built with no member, so its own read answers at
/// once and is then replaced.
class _Held extends CoachingModeNotifier {
  _Held(Ref ref, AsyncValue<CoachingMode> s) : super(ref, '') {
    state = s;
  }
}

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() => server.reset());

  final failed =
      AsyncValue<CoachingMode>.error(StateError('offline'), StackTrace.empty);
  const unread = AsyncValue<CoachingMode>.loading();
  var built = 0;

  Future<void> open(WidgetTester t, Widget screen, AsyncValue<CoachingMode> s,
      {double height = 2400}) async {
    built = 0;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = Size(600, height);
    addTearDown(t.view.reset);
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
        // The PLAN is Coach-Guided: "Self Guided" anywhere is the mode's.
        clientPlanProvider.overrideWith((ref) async => ClientPlan.coachGuided),
        tableTickerProvider.overrideWith((ref, _) => Stream.value(0)),
        coachingModeNotifierProvider.overrideWith((ref) {
          built++;
          return _Held(ref, s);
        }),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  group('Profile chip', () {
    // M18 · FT-12: '—' / '…' are looked for ON the chip (Profile shows other
    // unknown figures as '—' too, which a screen-wide finder would accept).
    Finder onChip(String text) => find.descendant(
        of: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Chip'),
        matching: find.text(text));

    testWidgets('failed read: not "Self Guided"; "—"', (t) async {
      await open(t, const ProfileScreen(), failed);
      expect(find.text('Self Guided'), findsNothing,
          reason: 'THE defect: a failed read named a mode');
      expect(onChip('—'), findsOneWidget);
      await close(t);
    });

    testWidgets('still reading: not "Self Guided"; "…"', (t) async {
      await open(t, const ProfileScreen(), unread);
      expect(find.text('Self Guided'), findsNothing);
      expect(onChip('…'), findsOneWidget);
      await close(t);
    });

    testWidgets('control: a read mode is named', (t) async {
      await open(t, const ProfileScreen(),
          const AsyncValue.data(CoachingMode.coachGuided));
      expect(find.text('Coach Guided'), findsOneWidget);
      await close(t);
    });
  });

  group('Settings row', () {
    testWidgets('failed read: "—", and a tap reads it again', (t) async {
      await open(t, const SettingsScreen(), failed, height: 4000);
      expect(find.text('Self Guided'), findsNothing);
      final row = find
          .ancestor(of: find.text('Coaching Mode'), matching: find.byType(Row))
          .first;
      expect(
          find.descendant(of: row, matching: find.text('—')), findsOneWidget);
      await t.tap(find.descendant(of: row, matching: find.text('—')));
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(built, 2, reason: 'the mode is read again');
      await close(t);
    });

    testWidgets('still reading: not "Self Guided"', (t) async {
      await open(t, const SettingsScreen(), unread, height: 4000);
      expect(find.text('Self Guided'), findsNothing);
      await close(t);
    });
  });
}
