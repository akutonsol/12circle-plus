import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/onboarding/domain/intake_data.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:circle_fitness/features/profile/presentation/profile_screen.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/profile_read_postgrest.dart';
import '../support/row_checking_postgrest.dart';

// M23 · M22-N1 (R-33). `user_profiles.weight_goal_kg` is `numeric` (000:74),
// and so are its siblings `height_cm` and `weight_kg` (000:62-63). A numeric
// column can hold NaN and ±Infinity, and PostgREST sends them as the JSON
// strings "NaN", "Infinity" and "-Infinity". Five places read the goal
// `as num?` (or `as num` after `?? 0`), which throws on a string:
//
//   1. the intake flow      — IntakeData.fromSupabase       (intake_data.dart)
//   2. Personal Info        — the form load                 (personal_info_screen.dart)
//   3. Profile              — the stat cards                (profile_screen.dart)
//   4. the coach's client page, Progress tab — "Goal Weight" (client_detail_screen.dart)
//   5. Progress             — the Weight tab's goal          (progress_screen.dart)
//
// Each now reads through the M22 `finiteNumberOrNull` (core/utils/
// finite_number.dart): a value that is not a finite number is read as no
// value — what each place already does with a missing one — and reported
// with the column and the value. The siblings on the same lines (height_cm,
// weight_kg of the same profile row) are read the same way: same row, same
// failure. Nothing is written: a bad stored value is not rewritten by
// reading it. Zero and negative values keep today's handling (no new
// validation rule).
//
// HOW TO SEE IT FAIL: the five files from
// cplus-run/mission23/before_copies/item2_M22N1/.

const _uid = '00000000-0000-4000-8000-0000000023a1';
const _clientId = '00000000-0000-4000-8000-0000000023c1';

const _bad = <Object>['NaN', 'Infinity', '-Infinity'];

/// What the screen must never draw for a stored non-finite value.
final _junk = RegExp(r'NaN|Infinity');

bool _drawsJunk(WidgetTester t) => t
    .widgetList<Text>(find.byType(Text))
    .any((w) => _junk.hasMatch(w.data ?? w.textSpan?.toPlainText() ?? ''));

/// The texts in the innermost Column around [label]: a stat card's label,
/// figure and unit.
List<String> _card(WidgetTester t, String label) {
  final col = find
      .ancestor(of: find.text(label).first, matching: find.byType(Column))
      .first;
  return [
    for (final w in t.widgetList<Text>(
        find.descendant(of: col, matching: find.byType(Text))))
      w.data ?? '',
  ];
}

/// Whether a RichText reading exactly [plain] is drawn.
Finder _rich(String plain) => find
    .byWidgetPredicate((w) => w is RichText && w.text.toPlainText() == plain);

void main() {
  late ProfileReadPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = ProfileReadPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// The failures reported for [column], one per bad read.
  List<AppFailure> reportsFor(String column) => [
        for (final f in reported)
          if ('${f.error}'.contains('user_profiles.$column')) f,
      ];

  // ── 1. Intake flow ────────────────────────────────────────────────────────
  group('1 · IntakeData.fromSupabase', () {
    for (final v in [..._bad, true, 'heavy']) {
      test('weight_goal_kg $v reads as no goal, and is reported', () {
        final d = IntakeData.fromSupabase(
            {'weight_goal_kg': v, 'weight_kg': 80, 'height_cm': 170});
        expect(d.weightGoalKg, 0.0,
            reason: 'THE defect: `as num?` threw on "$v"; no goal reads as '
                '0.0, as a missing one always did');
        expect(d.weightKg, 80.0, reason: 'the rest of the row is kept');
        expect(d.heightCm, 170);
        expect(reportsFor('weight_goal_kg'), hasLength(1),
            reason: 'reported with the column, not lost');
        expect(
            '${reportsFor('weight_goal_kg').single.error}', endsWith(': $v'));
      });
    }

    test('height_cm NaN and weight_kg -Infinity read as missing too', () {
      final d = IntakeData.fromSupabase(
          {'height_cm': 'NaN', 'weight_kg': '-Infinity', 'weight_goal_kg': 70});
      expect(d.heightCm, 0);
      expect(d.weightKg, 0.0);
      expect(d.weightGoalKg, 70.0);
      expect(reportsFor('height_cm'), hasLength(1));
      expect(reportsFor('weight_kg'), hasLength(1));
    });

    test('control: finite, zero and null values are as before', () {
      final a = IntakeData.fromSupabase(
          {'weight_goal_kg': 72.5, 'weight_kg': 80.25, 'height_cm': 171.6});
      expect(a.weightGoalKg, 72.5);
      expect(a.weightKg, 80.25);
      expect(a.heightCm, 171, reason: 'toInt truncates, as before');
      final z = IntakeData.fromSupabase({'weight_goal_kg': 0});
      expect(z.weightGoalKg, 0.0);
      final n = IntakeData.fromSupabase({});
      expect(n.weightGoalKg, 0.0);
      expect(n.weightKg, 0.0);
      expect(n.heightCm, 0);
      expect(reported, isEmpty, reason: 'nothing to report');
    });

    test('a bad goal is not written back by the step saves', () {
      // toSupabasePartial is what each step's Continue writes; like a missing
      // goal, an unreadable one is left out, so the stored value stays.
      final d = IntakeData.fromSupabase({'weight_goal_kg': 'NaN'});
      expect(d.toSupabasePartial(3).containsKey('weight_goal_kg'), isFalse);
    });
  });

  // ── 2. Personal Info ──────────────────────────────────────────────────────
  group('2 · Personal Info', () {
    Future<void> open(WidgetTester t,
        {Object? height = 180,
        Object? weight = 82.5,
        Object? goal = 78.0}) async {
      t.view.physicalSize = const Size(800, 3000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProfileProvider.overrideWith((ref) async => {
                'id': _uid,
                'first_name': 'Jordan',
                'last_name': 'Lee',
                'role': 'client',
                'height_cm': height,
                'weight_kg': weight,
                'weight_goal_kg': goal,
                'training_days_per_week': 4,
              }),
        ],
        child: const MaterialApp(home: PersonalInfoScreen()),
      ));
      await t.pumpAndSettle();
    }

    Finder fieldOf(String label) => find.descendant(
        of: find.ancestor(of: find.text(label), matching: find.byType(Row)),
        matching: find.byType(TextField));
    String shown(WidgetTester t, String label) =>
        t.widget<TextField>(fieldOf(label)).controller!.text;

    for (final v in _bad) {
      testWidgets('a goal of $v leaves the goal field empty, the rest filled',
          (t) async {
        await open(t, goal: v);
        expect(t.takeException(), isNull,
            reason: 'THE defect: the form load threw on "$v"');
        expect(shown(t, 'Goal Weight (kg)'), '');
        expect(shown(t, 'Current Weight (kg)'), '82.5');
        expect(shown(t, 'Height (cm)'), '180');
        expect(shown(t, 'First Name'), 'Jordan',
            reason: 'the rest of the form loaded');
        expect(_drawsJunk(t), isFalse);
        expect(reportsFor('weight_goal_kg'), isNotEmpty);
        expect(server.writes, isEmpty, reason: 'opening writes nothing');
      });
    }

    testWidgets(
        'a height of NaN and a weight of Infinity leave those fields '
        'empty too', (t) async {
      await open(t, height: 'NaN', weight: 'Infinity');
      expect(t.takeException(), isNull);
      expect(shown(t, 'Height (cm)'), '');
      expect(shown(t, 'Current Weight (kg)'), '');
      expect(shown(t, 'First Name'), 'Jordan');
      expect(_drawsJunk(t), isFalse);
      expect(reportsFor('height_cm'), isNotEmpty);
      expect(reportsFor('weight_kg'), isNotEmpty);
      expect(server.writes, isEmpty, reason: 'opening writes nothing');
    });

    testWidgets('control: stored values are shown as before', (t) async {
      await open(t, height: 172.5, weight: 72.25, goal: 68.75);
      expect(shown(t, 'Goal Weight (kg)'), '68.75');
      expect(shown(t, 'Current Weight (kg)'), '72.25');
      expect(shown(t, 'Height (cm)'), '172.5');
      expect(reported, isEmpty);
    });
  });

  // ── 3. Profile ────────────────────────────────────────────────────────────
  group('3 · Profile', () {
    Future<void> open(WidgetTester t, Map<String, Object?> numbers) async {
      server.profile = {
        'id': _uid,
        'first_name': 'Jordan',
        'last_name': 'Lee',
        'role': 'client',
        'unit_preference': 'metric',
        ...numbers,
      };
      await t.binding.setSurfaceSize(const Size(600, 3200));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
        overrides: [
          currentUserProvider
              .overrideWithValue(Supabase.instance.client.auth.currentUser),
          clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        ],
        child: const MaterialApp(home: ProfileScreen()),
      ));
      await t.pumpAndSettle();
    }

    for (final v in _bad) {
      testWidgets('a goal of $v shows "—" for GOAL WEIGHT, not a crash',
          (t) async {
        await open(
            t, {'weight_kg': 80.0, 'weight_goal_kg': v, 'height_cm': 175});
        expect(t.takeException(), isNull,
            reason: 'THE defect: the profile build threw on "$v"');
        expect(find.text('GOAL\nWEIGHT'), findsOneWidget,
            reason: 'premise: the stat cards are drawn');
        expect(find.text('80.0 kg'), findsWidgets);
        expect(find.text('175 cm'), findsOneWidget);
        expect(_card(t, 'GOAL\nWEIGHT'), contains('—'));
        expect(_rich('80.0 kg / —'), findsOneWidget,
            reason: 'WEIGHT GOAL reads the goal as unknown');
        expect(_drawsJunk(t), isFalse);
        expect(reportsFor('weight_goal_kg'), isNotEmpty);
      });
    }

    testWidgets('height NaN and weight Infinity show "—" too', (t) async {
      await open(t, {
        'weight_kg': 'Infinity',
        'weight_goal_kg': 70.0,
        'height_cm': 'NaN'
      });
      expect(t.takeException(), isNull);
      expect(find.text('70.0 kg'), findsWidgets);
      expect(_rich('— / 70.0 kg'), findsOneWidget);
      expect(_drawsJunk(t), isFalse);
      expect(reportsFor('weight_kg'), isNotEmpty);
      expect(reportsFor('height_cm'), isNotEmpty);
    });

    testWidgets('control: finite values are shown as before', (t) async {
      await open(
          t, {'weight_kg': 80.0, 'weight_goal_kg': 72.5, 'height_cm': 175});
      expect(find.text('72.5 kg'), findsWidgets);
      expect(_rich('80.0 kg / 72.5 kg'), findsOneWidget);
      expect(reported, isEmpty);
    });
  });

  // ── 4. The coach's client page, Progress tab ──────────────────────────────
  group("4 · the coach's client page", () {
    Future<void> open(WidgetTester t, Object? goal,
        {Map<String, Object?> more = const {}, bool progress = true}) async {
      await t.binding.setSurfaceSize(const Size(600, 3200));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final router = GoRouter(
        initialLocation: '/client',
        routes: [
          GoRoute(
            path: '/client',
            builder: (_, __) => const ClientDetailScreen(
                clientId: _clientId, clientName: 'Jordan', owner: _uid),
          ),
        ],
      );
      addTearDown(router.dispose);
      await t.pumpWidget(ProviderScope(
        overrides: [
          clientDetailProvider(_clientId).overrideWith((ref) async => {
                'id': _clientId,
                'first_name': 'Jordan',
                'last_name': 'Test',
                'role': 'client',
                // M24 · M23-M22N1-N3: in the app the goal reaches this map
                // through the `get_client_assessment` merge; the profile
                // select (`clientDetailProfileColumns`) does not read it.
                // The merged map has this shape.
                'weight_goal_kg': goal,
                ...more,
                // "Goal Weight" sits in the weight trend, drawn only with logs.
                'weight_logs': [
                  {'weight_kg': 80.0, 'logged_at': '2026-03-08T12:00:00Z'},
                  {'weight_kg': 82.0, 'logged_at': '2026-03-01T12:00:00Z'},
                ],
              }),
          clientHasPaidPlanProvider(_clientId)
              .overrideWith((ref) async => true),
          clientScheduleProvider(_clientId).overrideWith((ref) async => null),
          clientScoreProvider(_clientId).overrideWith((ref) async => null),
        ],
        child: MaterialApp.router(routerConfig: router),
      ));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      if (!progress) return;
      await t.tap(find.text('Progress'));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    // The Overview tab (the page's first) draws the height and weight the
    // assessment read returned as chips beside the name.
    for (final v in _bad) {
      testWidgets('Overview: a height and weight of $v leave out those chips',
          (t) async {
        await open(t, 75,
            more: {'height_cm': v, 'weight_kg': v}, progress: false);
        expect(t.takeException(), isNull,
            reason: 'THE defect: the Overview tab threw on "$v"');
        expect(find.textContaining('Jordan'), findsWidgets,
            reason: 'premise: the Overview is drawn');
        expect(find.textContaining(RegExp(r'^[0-9.]+(cm|kg)$')), findsNothing,
            reason: 'no height or weight chip, as with none stored (the '
                'timeline\'s "Latest Weight" is weight_logs, not these)');
        expect(_drawsJunk(t), isFalse);
        expect(reportsFor('height_cm'), isNotEmpty);
        expect(reportsFor('weight_kg'), isNotEmpty);
      });
    }

    testWidgets(
        'Overview control: stored height and weight are shown as '
        'before', (t) async {
      await open(t, 75,
          more: {'height_cm': 180, 'weight_kg': 82.5}, progress: false);
      expect(find.text('180cm'), findsOneWidget);
      expect(find.text('82.5kg'), findsOneWidget);
      expect(reported, isEmpty);
    });

    testWidgets('Overview control: a height with a fraction is as before',
        (t) async {
      await open(t, 75,
          more: {'height_cm': 172.5, 'weight_kg': 70}, progress: false);
      expect(find.text('172.5cm'), findsOneWidget);
      expect(find.text('70.0kg'), findsOneWidget);
      expect(reported, isEmpty);
    });

    for (final v in _bad) {
      testWidgets('a goal of $v leaves out the Goal Weight row', (t) async {
        await open(t, v);
        expect(find.text('WEIGHT TREND'), findsOneWidget,
            reason: 'premise: the weight trend is drawn');
        expect(t.takeException(), isNull,
            reason: 'THE defect: the Progress tab threw on "$v"');
        expect(find.text('Goal Weight'), findsNothing,
            reason: 'as with no goal');
        expect(_drawsJunk(t), isFalse);
        expect(reportsFor('weight_goal_kg'), isNotEmpty);
      });
    }

    testWidgets('control: a stored goal is shown as before', (t) async {
      await open(t, 75);
      expect(find.text('Goal Weight'), findsOneWidget);
      expect(find.text('75.0 kg'), findsOneWidget);
      expect(reportsFor('weight_goal_kg'), isEmpty);
    });
  });

  // ── 5. Progress ───────────────────────────────────────────────────────────
  group('5 · Progress', () {
    Future<void> open(WidgetTester t, Map<String, Object?> numbers) async {
      server.profile = {...numbers};
      await t.binding.setSurfaceSize(const Size(500, 4000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
          const ProviderScope(child: MaterialApp(home: ProgressScreen())));
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    }

    for (final v in _bad) {
      testWidgets('a goal of $v draws the Weight tab as with no goal',
          (t) async {
        await open(
            t, {'weight_kg': 80.0, 'weight_goal_kg': v, 'height_cm': 175});
        expect(t.takeException(), isNull,
            reason: 'THE defect: the Weight tab threw on "$v"');
        expect(_card(t, 'GOAL'), contains('--'), reason: 'as with no goal');
        expect(_card(t, 'REMAINING'), contains('--'));
        expect(_drawsJunk(t), isFalse);
        expect(reportsFor('weight_goal_kg'), isNotEmpty);
        await close(t);
      });
    }

    testWidgets('a profile weight of NaN (no logs) is read as missing',
        (t) async {
      await open(t, {'weight_kg': 'NaN', 'weight_goal_kg': 70.0});
      expect(t.takeException(), isNull);
      expect(_card(t, 'CURRENT WEIGHT'), contains('--'),
          reason: 'as with no weight');
      expect(_card(t, 'GOAL'), contains('70.0'), reason: 'premise');
      expect(_drawsJunk(t), isFalse);
      expect(reportsFor('weight_kg'), isNotEmpty);
      await close(t);
    });
  });

  // ── Guard ─────────────────────────────────────────────────────────────────
  // weight_goal_kg and height_cm are user_profiles columns wherever they are
  // read; `weight_kg` is too on the client page's `detail` (other tables'
  // weight_kg, e.g. weight_logs, are another finding).
  // M24 · M23-M22N1-GUARD: and on every other user_profiles reader of
  // `weight_kg` — Profile's `profile?`, Progress's `_profile?`, Personal
  // Info's `p`, the intake's `d` — whose reverts the guard did not see.
  test(
      'no file under lib/ reads a profile body number with a bare `as num` '
      'cast', () {
    final offenders = <String>[];
    final cast = RegExp(r"(weight_goal_kg'\]|height_cm'\]|"
        r"\b(detail|_?profile\??|p|d)\['weight_kg'\])"
        r"\s*(\?\?\s*0\s*\))?\s*as\s+num");
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (cast.hasMatch(lines[i])) offenders.add('${f.path}:${i + 1}');
      }
    }
    expect(offenders, isEmpty,
        reason: 'read it through finiteNumberOrNull (M22-N1)');
  });
}
