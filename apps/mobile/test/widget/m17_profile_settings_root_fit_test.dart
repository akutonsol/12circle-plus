// Mission 17 · UX-60 · Profile and Settings themselves at every phone and
// text size.
//
// The pages they open are fit-tested (m17_profile_settings_fit_test); the two
// screens were tested only at 2x on a 320 dp phone, for overflow
// (profile_settings_large_text_test, P0-FL-45b). This runs both, for a member
// and a coach, at 4 phones × 4 text sizes: no row overflows, no text is cut,
// and no text is drawn at a smaller text scale than the member set.
//
// Not checked by the shared expectTextNotShrunk, which refuses any FittedBox:
// P0-FL-45b chose to scale a row's trailing value (a plan chip, "METRIC", a
// badge) and the SETTINGS title down at large text, rather than wrap them —
// a reviewed choice this mission does not reverse (OD-M17-17 item 43 asks the
// owner, as item 30 does for the score ring). Each test instead prints how far
// every FittedBox scaled its content (`SCALED <factor> <text>`), so the
// question has its numbers.
//
// MOCKED: profile, plan and tickers are provider overrides.
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:circle_fitness/features/settings/presentation/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

const _uid = '00000000-0000-4000-8000-0000000f4560';

Map<String, dynamic> _row(String role) => {
      'id': _uid,
      'role': role,
      'first_name': 'Maximiliana',
      'last_name': 'Featherstonehaugh-Okonkwo',
      'email': 'maximiliana.featherstonehaugh@example.com',
      'fitness_goal': 'build_muscle',
      'activity_level': 'moderately_active',
      'height_cm': 172,
      'weight_kg': 82.5,
      'weight_goal_kg': 78.0,
      'training_days_per_week': 4,
      'unit_preference': 'metric',
    };

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> open(WidgetTester t, Widget screen, String role) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => _row(role)),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: MaterialApp(home: screen),
    ));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// expectTextNotShrunk's text-scale check, without its refusal of every
  /// FittedBox (see the header): no text is laid out at a smaller text scale
  /// than [scale]. AppBar and CircleAvatar text exempt, as there.
  void textScaleKept(WidgetTester t, double scale) {
    var checked = 0;
    for (final e in find.byType(RichText).evaluate()) {
      final p = e.renderObject! as RenderParagraph;
      if ((p.text.style?.fontFamily ?? '').contains('Icons')) continue;
      var exempt = false;
      e.visitAncestorElements((a) {
        if (a.widget is AppBar || a.widget is CircleAvatar) exempt = true;
        return !exempt;
      });
      if (exempt) continue;
      expect(p.textScaler.scale(10), closeTo(10 * scale, 0.01),
          reason: '"${p.text.toPlainText()}" was laid out smaller');
      checked++;
    }
    expect(checked, greaterThan(0), reason: 'premise: some text was measured');
  }

  /// How far each FittedBox scaled its content down (1 = not at all).
  void reportScaled(WidgetTester t, String label) {
    for (final e in find.byType(FittedBox).evaluate()) {
      final box = e.renderObject! as RenderBox;
      final child =
          (e.renderObject! as RenderObjectWithChildMixin<RenderBox>).child;
      if (child == null || !child.hasSize || child.size.width == 0) continue;
      final f = box.size.width / child.size.width;
      if (f < 0.999) {
        final text = find
            .descendant(
                of: find.byWidget(e.widget), matching: find.byType(RichText))
            .evaluate()
            .map((r) => (r.renderObject! as RenderParagraph).text.toPlainText())
            .join(' ');
        // ignore: avoid_print
        print('SCALED $label ${f.toStringAsFixed(2)} "$text"');
      }
    }
  }

  final screens = <String, (Widget Function(), String)>{
    'Profile': (() => const ProfileScreen(), 'Edit Profile'),
    'Settings': (() => const SettingsScreen(), 'SETTINGS'),
  };

  for (final MapEntry(key: name, value: (build, premise)) in screens.entries) {
    for (final role in ['client', 'coach']) {
      group('$name ($role)', () {
        for (final MapEntry(key: w, value: h) in fitPhones.entries) {
          for (final s in fitScales) {
            testWidgets('$w dp at ${s}x: fits, no text cut or laid out smaller',
                (t) async {
              final seen = recordOverflows();
              fitWindow(t, w, h * 4, s);
              await open(t, build(), role);
              expect(find.text(premise), findsWidgets,
                  reason: 'premise: $name drawn');
              expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                  reason: 'THE defect: a row overflowed');
              textScaleKept(t, s);
              expectNoTextClipped(t, find.byType(MaterialApp));
              reportScaled(t, '$name $role $w ${s}x');
              await unmount(t);
            });
          }
        }
      });
    }
  }
}
