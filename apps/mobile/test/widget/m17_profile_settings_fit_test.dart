import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/notification_preferences_screen.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:circle_fitness/features/profile/presentation/subscription_screen.dart';
import 'package:circle_fitness/features/settings/presentation/help_center_screen.dart';
import 'package:circle_fitness/features/settings/presentation/privacy_policy_screen.dart';
import 'package:circle_fitness/features/settings/presentation/terms_of_service_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fit_matrix.dart';
import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-19 · the screens under Profile and Settings at large text.
//
// Found by a fit-matrix sweep of Profile, Settings and the nine screens they
// open (Profile, Settings, Integrations and Terms fit all 16 cases; P0-FL-45b
// had covered Profile and Settings at 2x on 320 dp only):
//  * Personal Info: a value beside its label ("Moderately Active", a goal, a
//    date of birth), "N days", the Gender chips and the 1–7 scale under the
//    training-days slider were unbounded in their rows — from 1.3x (and at 1x
//    on 320 dp) they overflowed; so did the "Loading your details…" line.
//  * Notification Preferences: "Loading your notification settings…" was
//    unbounded beside its spinner: it overflowed in all 16 cases in the test
//    font, its first frame on every open.
//  * Subscription: a tier's name and its POPULAR badge, and the CURRENT pill
//    beside them, overflowed from 1x on 320 dp.
//  * Help Center: a Quick Link's label beside its chevron; Privacy Policy: a
//    contact line ("privacy@12circle.app") — both from 1x on 320 dp.
// A value now goes under its label when it needs more than half the row; the
// chips, a tier's name and badge, and the CURRENT pill wrap; the 1–7 scale is
// seven equal cells; the labels wrap. Nothing is shrunk.
//
// Harness: as profile_settings_large_text_test.dart (a signed-in member over
// the row-checking PostgREST, the profile overridden). MOCKED.
// HOW TO SEE IT FAIL: the five screens from
// cplus-run/mission17/before_copies/ux19/ (failfirst/m17_ux19_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f4545';

final _row = {
  'id': _uid,
  'role': 'client',
  'first_name': 'Maximiliana',
  'last_name': 'Featherstonehaugh',
  'email': 'maximiliana.featherstonehaugh@example.com',
  'fitness_goal': 'build_muscle',
  'activity_level': 'moderately_active',
  'gender': 'Female',
  'height_cm': 172,
  'weight_kg': 82.5,
  'weight_goal_kg': 78.0,
  'training_days_per_week': 4,
  'unit_preference': 'metric',
  'onboarding_complete': true,
};

void main() {
  late RowCheckingPostgrest server;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() => server.reset());

  Future<void> open(WidgetTester t, Widget screen) async {
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider.overrideWith((ref) async => _row),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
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

  // Each screen, and a text that says it is shown as a member sees it.
  final screens = <String, (Widget Function(), String)>{
    'Personal Info': (() => const PersonalInfoScreen(), 'Moderately Active'),
    'Notification Preferences': (
      () => const NotificationPreferencesScreen(),
      'Workout Reminders'
    ),
    'Subscription': (() => const SubscriptionScreen(), 'CURRENT'),
    'Help Center': (() => const HelpCenterScreen(), 'Terms of Service'),
    'Privacy Policy': (
      () => const PrivacyPolicyScreen(),
      'privacy@12circle.app'
    ),
    // M17 · UX-53: Terms shares the header UX-51 fixed on the five above
    // (UX-19 found it fit, before any clip check existed).
    'Terms of Service': (
      () => const TermsOfServiceScreen(),
      'Questions? Contact us at legal@12circle.app'
    ),
  };

  for (final MapEntry(key: name, value: (screen, premise)) in screens.entries) {
    group(name, () {
      for (final MapEntry(key: w, value: h) in fitPhones.entries) {
        for (final s in fitScales) {
          testWidgets('$w dp at ${s}x: fits, nothing shrunk', (t) async {
            final seen = recordOverflows();
            fitWindow(t, w, h * 4, s);
            await open(t, screen());
            expect(find.text(premise), findsWidgets, reason: 'premise');
            expect(overflowsIn(t, seen, find.byType(MaterialApp)), isEmpty,
                reason: 'THE defect: a row overflowed');
            expectTextNotShrunk(t, find.byType(MaterialApp), s);
            // M17 · UX-51: and no text cut off by a fixed-size box.
            expectNoTextClipped(t, find.byType(MaterialApp));
            await close(t);
          });
        }
      }
    });
  }

  // At 1x on 390 dp in the test font, "Moderately Active" left its label
  // 64 dp: "Activity" (112 dp) was broken mid-word. The value now goes under
  // the label instead.
  testWidgets(
      'Personal Info, 390 dp at 1x: "Activity Level" is not broken '
      'mid-word', (t) async {
    fitWindow(t, 390, 844 * 4, 1.0);
    await open(t, const PersonalInfoScreen());
    final label = t.renderObject<RenderParagraph>(find.text('Activity Level'));
    final word = TextPainter(
        text: TextSpan(text: 'Activity', style: label.text.style),
        textDirection: TextDirection.ltr)
      ..layout();
    expect(label.size.width, greaterThanOrEqualTo(word.width - 0.5),
        reason: 'THE defect: the label was narrower than its first word');
    word.dispose();
    expectWholeOnOneLine(t, find.text('Moderately Active'));
    await close(t);
  });

  group('controls at 1x on 390 dp: as before', () {
    bool sameRow(WidgetTester t, String a, String b) =>
        (t.getCenter(find.text(a)).dy - t.getCenter(find.text(b)).dy).abs() <
            2 &&
        t.getRect(find.text(a)).right <= t.getRect(find.text(b)).left + 0.5;

    testWidgets(
        'Personal Info: short values beside labels, chips beside Gender, '
        'the 1–7 scale on one row', (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const PersonalInfoScreen());
      expect(sameRow(t, 'Fitness Goal', 'Build Muscle'), isTrue);
      expect(sameRow(t, 'Training Days / Week', '4 days'), isTrue);
      expect(sameRow(t, 'Gender', 'Male'), isTrue);
      expect(sameRow(t, 'Male', 'Female'), isTrue);
      final scale = [for (var i = 1; i <= 7; i++) t.getRect(find.text('$i'))];
      for (var i = 1; i < 7; i++) {
        expect((scale[i].center.dy - scale[0].center.dy).abs(), lessThan(1));
        expect(scale[i].left, greaterThanOrEqualTo(scale[i - 1].right));
      }
      await close(t);
    });

    testWidgets(
        'Subscription: CURRENT beside the tier name, the badge '
        'beside its tier', (t) async {
      fitWindow(t, 390, 844 * 4, 1.0);
      await open(t, const SubscriptionScreen());
      // The tier card's (the header's "Current Plan" names it too).
      final basic = t.getRect(find.text('Basic').last);
      final current = t.getRect(find.text('CURRENT'));
      expect(current.left, greaterThanOrEqualTo(basic.right));
      expect(current.top, lessThan(basic.bottom + 20), reason: 'same row');
      expect(sameRow(t, 'Pro', 'POPULAR'), isTrue);
      await close(t);
    });
  });

  // UX-21: the Gender chips are at the right edge, as before.
  testWidgets(
      'control (UX-21): Personal Info at 1x on 390 dp, the spread '
      'lines reach the right edge', (t) async {
    fitWindow(t, 390, 844 * 4, 1.0);
    await open(t, const PersonalInfoScreen());
    expectSpreadsReachTheEdge(t, find.byType(PersonalInfoScreen));
    await close(t);
  });

  // M17 · UX-54: each notification toggle was a bare GestureDetector — a
  // screen reader found a nameless, stateless tap target 48×26 dp, and
  // could not tell which setting it was or whether it was on. Each is now
  // a switch named by the setting's title (already on screen), with its
  // state and a press, at least 44 dp each way.
  testWidgets(
      'Notification Preferences: each toggle is a switch named by its '
      'setting, with its state, a press, and 44×44 dp', (t) async {
    fitWindow(t, 390, 844 * 4, 1.0);
    await open(t, const NotificationPreferencesScreen());
    expect(find.text('Workout Reminders'), findsWidgets, reason: 'premise');
    for (final title in const [
      'Workout Reminders',
      'Check-in Reminders',
      'Coach Messages',
      'Progress Updates',
      'Challenges',
      'Community',
    ]) {
      final f = find.semantics.byPredicate((n) {
        final d = n.getSemanticsData();
        return d.label == title && d.flagsCollection.isToggled != Tristate.none;
      });
      expect(f, findsOne, reason: '"$title": no switch by that name');
      final n = f.evaluate().single;
      expect(n.getSemanticsData().hasAction(SemanticsAction.tap), isTrue,
          reason: '"$title": a screen reader cannot press it');
      expect(n.rect.width, greaterThanOrEqualTo(44), reason: '"$title" width');
      expect(n.rect.height, greaterThanOrEqualTo(44),
          reason: '"$title" height');
    }
    await close(t);
  });

  // M17 · UX-55: Personal Info's fields were named only by their hint
  // ("Required" / "Optional"): once typed in, a screen reader announced
  // the value with no name. Each is named by the label drawn beside it.
  testWidgets(
      'Personal Info: each field is announced by its label, with text '
      'in it', (t) async {
    final h = t.ensureSemantics();
    fitWindow(t, 390, 844 * 4, 1.0);
    await open(t, const PersonalInfoScreen());
    expect(find.text('Moderately Active'), findsWidgets, reason: 'premise');
    for (final name in const [
      'First Name',
      'Last Name',
      'Phone',
      'Height (cm)',
      'Current Weight (kg)',
      'Goal Weight (kg)'
    ]) {
      final field = find.descendant(
          of: find
              .ancestor(of: find.text(name).first, matching: find.byType(Row))
              .first,
          matching: find.byType(TextField));
      expect(field, findsOneWidget, reason: 'premise: the $name field');
      await t.ensureVisible(field);
      await t.pump();
      await expectFieldNamed(t, field, name, text: '7');
    }
    h.dispose();
    await close(t);
  });
}
