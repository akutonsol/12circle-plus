import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/classes/presentation/create_class_screen.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/presentation/dynamic_program_builder_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:circle_fitness/features/exercise_database/presentation/mie_debugger_screen.dart';
import 'package:circle_fitness/features/qa/presentation/qa_center_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' show User;

import '../support/row_checking_postgrest.dart';

// Mission 26 · W1 · EA-I4-08 (TRIAGE_M26 §2, B6 sites), the staff tools:
//  * MIE Debugger › Goal and Experience chips (mie_debugger_screen.dart:159
//    `_chip`) and the AI explanation's audience toggle (:245),
//  * Program Builder › every chip row (dynamic_program_builder_screen.dart
//    :321 `_chips`: program type, duration, progression, focus),
//  * New Class › Category (create_class_screen.dart:200),
//  * Create Exercise › Primary / Secondary Muscles and Equipment (several at
//    once, create_exercise_screen.dart:84 `_chipMulti`) and Settings ›
//    Visibility (:1644),
//  * QA Center › the release categories, each a focus filter (debug-only,
//    qa_center_screen.dart:278).
// Each choice was drawn (a filled chip, a check icon, a highlighted row) and
// not said. Each now carries flags only (button, selected, and for a one-of
// choice inMutuallyExclusiveGroup), as M18 · NP-11 / M25 W1-W2 do; its name
// stays its drawn text, and nothing drawn changes.
//
// MOCKED: support/row_checking_postgrest.dart (signed in; `generate_workout`
// answered for the debugger's trace); the role read is overridden.
// HOW TO SEE IT FAIL: the five lib files from
// cplus-run/mission26/impl/W1/before/ (logs/EA08_before.log).

const _uid = '00000000-0000-4000-8000-0000000e0801';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/rpc/generate_workout')) {
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({
            'trace_id': 'a1b2c3d4-0000-4000-8000-000000000001',
            'trace': [
              {'name': 'Goblet squat', 'decision': 'accepted', 'score': 80},
            ],
            'volume_factor': 1.0,
          }))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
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
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester t, Widget home,
      {String role = 'coach'}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 4000);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(User(
            id: _uid,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '2026-11-01T00:00:00Z')),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': role}),
        coachProgramServiceProvider.overrideWithValue(CoachProgramService()),
        myProgramsProvider.overrideWith((ref) async => const []),
      ],
      child: MaterialApp(home: home),
    ));
    await settle(t);
  }

  Future<void> unmount(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// [text]'s node: a button whose selected state is [selected]; [oneOf]
  /// when it is one choice of several.
  void expectChoice(WidgetTester t, Finder text,
      {required bool selected, bool oneOf = true}) {
    final node = t.getSemantics(text);
    final drawn = t.widget<Text>(text).data!;
    expect(node.label, contains(drawn), reason: 'its name is its drawn text');
    final flags = node.flagsCollection;
    expect(flags.isButton, isTrue,
        reason: 'THE defect: "$drawn" had no role (EA-I4-08)');
    expect(flags.isSelected, selected ? Tristate.isTrue : Tristate.isFalse,
        reason: selected
            ? 'THE defect: "$drawn" is chosen and did not say so'
            : 'THE defect: "$drawn" had no selected state at all');
    expect(flags.isInMutuallyExclusiveGroup, oneOf,
        reason: oneOf ? 'one choice of several' : 'several may be chosen');
  }

  Future<void> choose(WidgetTester t, Finder text) async {
    await t.ensureVisible(text);
    await t.pump();
    await t.tap(text);
    await t.pump();
  }

  testWidgets(
      'THE defect: MIE Debugger › Goal, Experience and the audience toggle '
      'say which is chosen, and it moves', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const MieDebuggerScreen(), role: 'admin');
    expectChoice(t, find.text('hypertrophy'), selected: true);
    expectChoice(t, find.text('fat loss'), selected: false);
    expectChoice(t, find.text('intermediate'), selected: true);
    expectChoice(t, find.text('advanced'), selected: false);
    await choose(t, find.text('fat loss'));
    await choose(t, find.text('advanced'));
    expectChoice(t, find.text('fat loss'), selected: true);
    expectChoice(t, find.text('hypertrophy'), selected: false);
    expectChoice(t, find.text('advanced'), selected: true);
    expectChoice(t, find.text('intermediate'), selected: false);
    // The audience toggle, under a trace.
    await t.tap(find.text('Generate & trace'));
    await settle(t);
    expect(find.text('AI EXPLANATION'), findsOneWidget, reason: 'premise');
    expectChoice(t, find.text('client'), selected: true);
    expectChoice(t, find.text('coach'), selected: false);
    await choose(t, find.text('coach'));
    expectChoice(t, find.text('coach'), selected: true);
    expectChoice(t, find.text('client'), selected: false);
    expect(reported, isEmpty);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Program Builder › every chip row says which is chosen, '
      'and it moves', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const DynamicProgramBuilderScreen());
    expectChoice(t, find.text('Hypertrophy'), selected: true);
    expectChoice(t, find.text('Strength'), selected: false);
    expectChoice(t, find.text('12 wk'), selected: true);
    expectChoice(t, find.text('8 wk'), selected: false);
    expectChoice(t, find.text('linear'), selected: true);
    expectChoice(t, find.text('block'), selected: false);
    expectChoice(t, find.text('Full Body'), selected: true);
    expectChoice(t, find.text('Mobility'), selected: false);
    for (final o in ['Strength', '8 wk', 'block', 'Mobility']) {
      await choose(t, find.text(o));
      expectChoice(t, find.text(o), selected: true);
    }
    for (final o in ['Hypertrophy', '12 wk', 'linear', 'Full Body']) {
      expectChoice(t, find.text(o), selected: false);
    }
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: New Class › Category says which is chosen, and it moves',
      (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const CreateClassScreen());
    expect(find.text('New Class'), findsOneWidget, reason: 'premise');
    expectChoice(t, find.text('Hiit'), selected: true);
    expectChoice(t, find.text('Yoga'), selected: false);
    await choose(t, find.text('Yoga'));
    expectChoice(t, find.text('Yoga'), selected: true);
    expectChoice(t, find.text('Hiit'), selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: Create Exercise › muscles and equipment say which are '
      'chosen (several at once); Visibility says which is chosen', (t) async {
    final semantics = t.ensureSemantics();
    await mount(t, const CreateExerciseScreen());
    final biceps = find.text('Biceps').first; // Primary Muscles
    final kettlebell = find.text('Kettlebell');
    expectChoice(t, biceps, selected: false, oneOf: false);
    expectChoice(t, kettlebell, selected: false, oneOf: false);
    await choose(t, biceps);
    await choose(t, kettlebell);
    expectChoice(t, biceps, selected: true, oneOf: false);
    expectChoice(t, kettlebell, selected: true, oneOf: false);
    expectChoice(t, find.text('Triceps').first, selected: false, oneOf: false);
    await choose(t, find.text('Triceps').first);
    expectChoice(t, find.text('Triceps').first, selected: true, oneOf: false);
    expectChoice(t, biceps, selected: true, oneOf: false);
    // Settings › Visibility.
    await t.tap(find.text('SETTINGS'));
    await t.pumpAndSettle();
    expectChoice(t, find.text('Private'), selected: true);
    expectChoice(t, find.text('Team'), selected: false);
    await choose(t, find.text('Team'));
    expectChoice(t, find.text('Team'), selected: true);
    expectChoice(t, find.text('Private'), selected: false);
    semantics.dispose();
    await unmount(t);
  });

  testWidgets(
      'THE defect: QA Center › a release category says whether it is the '
      'focus, and it moves', (t) async {
    final semantics = t.ensureSemantics();
    // QA Center's module tiles report "ListTile background color or ink
    // splashes may be invisible" in a debug build: RECORDED, NOT FIXED
    // (M24 · I4-X4; m24_i4_x4_m17eng5_internal_tools_fit_test pins it). Set
    // aside here as that test does; every other report still fails this one.
    final forward = FlutterError.onError;
    FlutterError.onError = (d) {
      if (!d.toString().contains(
          'ListTile background color or ink splashes may be invisible')) {
        forward?.call(d);
      }
    };
    addTearDown(() => FlutterError.onError = forward);
    await mount(t, const QaCenterScreen(debugTools: true));
    // The category rows of the release card (a name can be a suite group's
    // too, listed below it).
    Finder row(String name) => find.descendant(
        of: find
            .ancestor(
                of: find.text('RELEASE CERTIFICATION'),
                matching: find.byType(Container))
            .first,
        matching: find.text(name));
    final feature = row('Feature');
    final data = row('Data Integrity');
    expectChoice(t, feature, selected: false, oneOf: false);
    expectChoice(t, data, selected: false, oneOf: false);
    await choose(t, feature);
    expectChoice(t, feature, selected: true, oneOf: false);
    expectChoice(t, data, selected: false, oneOf: false);
    await choose(t, feature);
    expectChoice(t, feature, selected: false, oneOf: false);
    semantics.dispose();
    await unmount(t);
  });
}
