import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/class_detail_screen.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/domain/exercise_database_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/exercise_detail_screen.dart';
import 'package:circle_fitness/features/payments/domain/entitlements.dart';
import 'package:circle_fitness/features/workout/presentation/widgets/exercise_guide_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 17 · LNK-1 · a link that does not open says so.
//
// Five places open a link outside the app, and none said anything when it did
// not open:
//  * Class detail — a booked member's online class link, and "Join Live
//    Class": `launchUrl`'s answer was dropped, so a link no app could open did
//    nothing; a malformed link threw from `Uri.parse` inside the tap, unseen.
//  * Exercise detail — a video (on a phone there is no in-app player, so every
//    video opens outside) and "Find a form video": both asked `canLaunchUrl`
//    first and did nothing when it said no. On Android 11+ it says no for
//    every https link unless the manifest declares a VIEW query, which this
//    app's does not: the buttons did nothing at all there.
//  * The exercise guide sheet's "Watch form video": `catch (_) {}`.
// Now each one opens the link directly (`launchUrl` needs no query) through
// openExternalLink, and a link that did not open is said ("Couldn't open the
// class link. Try again, or ask the instructor for the link." / "Couldn't open
// the video. …" / "Couldn't open YouTube. …") and recorded with the failure's
// type only — never the link, which for a class can carry the meeting's
// password (the N-5 rule).
//
// Harness: the real screens over the row-checking PostgREST, the class and the
// exercise overridden; url_launcher's platform channel answered (can launch /
// launched / refused). MOCKED: no app is opened.
// HOW TO SEE IT FAIL: the three files from
// cplus-run/mission17/before_copies/lnk1/ (failfirst/m17_lnk1_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000f11c1';
const _link = 'https://meet.example.com/j/123?pwd=SECRETPWD';
const _badLink = 'https://[meet.example.com/j/123?pwd=SECRETPWD';
const _classSaid =
    "Couldn't open the class link. Try again, or ask the instructor for the "
    'link.';
const _videoSaid = "Couldn't open the video. Try again in a moment.";
const _youtubeSaid = "Couldn't open YouTube. Try again in a moment.";

FitnessClass _class(String? link, {bool live = false}) => FitnessClass(
      id: 'c1',
      title: 'Kettlebell Basics',
      description: 'Full-body kettlebell work.',
      category: ClassCategory.strength,
      status: live ? ClassStatus.live : ClassStatus.upcoming,
      startTime: DateTime.now().add(Duration(days: live ? 0 : 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 3,
      waitlistCount: 0,
      instructor: ClassInstructor(
          id: 'i1', name: 'Coach Avery', role: 'coach', rating: 4.9),
      location: 'Online',
      isVirtual: true,
      isBooked: true,
      isWaitlisted: false,
      streamUrl: link,
      tags: const ['strength'],
    );

ExerciseDetail _exercise({String? videoUrl}) => ExerciseDetail(
      id: 'ex-1',
      name: 'Goblet Squat',
      category: 'strength',
      muscleGroup: 'legs',
      secondaryMuscles: const [],
      equipment: 'kettlebell',
      difficulty: 'beginner',
      description: 'A squat holding a weight at the chest.',
      videoUrl: videoUrl,
      instructions: const ['Hold the bell at your chest.'],
      coachingCues: const [],
      commonMistakes: const [],
      alternatives: const [],
      tags: const [],
    );

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];
  final launched = <String>[];
  var canLaunch = true;
  var launchWorks = true;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    reported.clear();
    launched.clear();
    canLaunch = launchWorks = true;
    setFailureSink(reported.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/url_launcher'), (c) async {
      if (c.method == 'canLaunch') return canLaunch;
      launched.add((c.arguments as Map)['url'] as String);
      return launchWorks;
    });
  });
  tearDown(() {
    resetFailureSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/url_launcher'), null);
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t, Widget screen,
      {FitnessClass? klass, ExerciseDetail? exercise}) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 3000);
    addTearDown(t.view.reset);
    final router =
        GoRouter(routes: [GoRoute(path: '/', builder: (_, __) => screen)]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'client'}),
        clientPlanProvider.overrideWith((ref) async => ClientPlan.selfGuided),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        globalApprovedExercisesProvider
            .overrideWith((ref) async => const <ExerciseDetail>[]),
        myExercisesProvider
            .overrideWith((ref) async => const <ExerciseDetail>[]),
        if (klass != null) selectedClassProvider.overrideWith((ref) => klass),
        if (exercise != null)
          selectedExerciseDetailProvider.overrideWith((ref) => exercise),
      ],
      child: MaterialApp.router(routerConfig: router),
    ));
    await settle(t);
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  /// Recorded once, without the link (it carries the meeting's password).
  void recordedWithoutTheLink(String origin) {
    expect(reported.map((f) => f.origin), [origin]);
    expect('${reported.single.error}', isNot(contains('SECRETPWD')));
    expect('${reported.single.context ?? ''}', isNot(contains('SECRETPWD')));
  }

  group('Class detail', () {
    testWidgets('a class link no app opens: said and recorded', (t) async {
      launchWorks = false;
      await open(t, const ClassDetailScreen(), klass: _class(_link));
      await tap(t, find.text(_link));
      expect(launched, [_link], reason: 'premise: it was asked to open');
      expect(find.text(_classSaid), findsOneWidget,
          reason: 'THE defect: the tap did nothing and said nothing');
      recordedWithoutTheLink('ClassDetailScreen.openClassLink');
      await close(t);
    });

    testWidgets('a malformed class link: said and recorded, never thrown',
        (t) async {
      await open(t, const ClassDetailScreen(), klass: _class(_badLink));
      await tap(t, find.text(_badLink));
      expect(t.takeException(), isNull,
          reason: 'THE defect: Uri.parse threw inside the tap');
      expect(launched, isEmpty);
      expect(find.text(_classSaid), findsOneWidget,
          reason: 'THE defect: the tap did nothing and said nothing');
      recordedWithoutTheLink('ClassDetailScreen.openClassLink');
      await close(t);
    });

    testWidgets('"Join Live Class" no app opens: said and recorded', (t) async {
      launchWorks = false;
      await open(t, const ClassDetailScreen(),
          klass: _class(_link, live: true));
      await tap(t, find.text('Join Live Class'));
      expect(launched, [_link], reason: 'premise');
      expect(find.text(_classSaid), findsOneWidget,
          reason: 'THE defect: the tap did nothing and said nothing');
      recordedWithoutTheLink('ClassDetailScreen.openClassLink');
      await close(t);
    });

    testWidgets('control: the class link opens; nothing said', (t) async {
      await open(t, const ClassDetailScreen(), klass: _class(_link));
      await tap(t, find.text(_link));
      expect(launched, [_link]);
      expect(find.text(_classSaid), findsNothing);
      expect(reported, isEmpty);
      await close(t);
    });
  });

  group('Exercise detail', () {
    const video = 'https://www.youtube.com/watch?v=abc123';

    testWidgets(
        'a video where canLaunchUrl says no (Android 11+): it is opened '
        'anyway', (t) async {
      canLaunch = false;
      await open(t, const ExerciseDetailScreen(),
          exercise: _exercise(videoUrl: video));
      await tap(t, find.text('TUTORIAL'));
      expect(launched, [video],
          reason: 'THE defect: canLaunchUrl said no, so nothing was opened');
      expect(reported, isEmpty);
      await close(t);
    });

    testWidgets('"Find a form video" where canLaunchUrl says no: opened',
        (t) async {
      canLaunch = false;
      await open(t, const ExerciseDetailScreen(), exercise: _exercise());
      await tap(t, find.text('FIND A FORM VIDEO'));
      expect(launched, hasLength(1),
          reason: 'THE defect: canLaunchUrl said no, so nothing was opened');
      expect(launched.single, startsWith('https://www.youtube.com/results'));
      await close(t);
    });

    testWidgets('a video that does not open: said and recorded', (t) async {
      launchWorks = false;
      await open(t, const ExerciseDetailScreen(),
          exercise: _exercise(videoUrl: video));
      await tap(t, find.text('TUTORIAL'));
      expect(launched, [video], reason: 'premise');
      expect(find.text(_videoSaid), findsOneWidget,
          reason: 'THE defect: the tap did nothing and said nothing');
      expect(reported.map((f) => f.origin), ['ExerciseDetailScreen.openVideo']);
      await close(t);
    });

    testWidgets('"Find a form video" that does not open: said and recorded',
        (t) async {
      launchWorks = false;
      await open(t, const ExerciseDetailScreen(), exercise: _exercise());
      await tap(t, find.text('FIND A FORM VIDEO'));
      expect(find.text(_youtubeSaid), findsOneWidget,
          reason: 'THE defect: the tap did nothing and said nothing');
      expect(reported.map((f) => f.origin), ['ExerciseDetailScreen.findVideo']);
      await close(t);
    });

    testWidgets('control: a video opens; nothing said', (t) async {
      await open(t, const ExerciseDetailScreen(),
          exercise: _exercise(videoUrl: video));
      await tap(t, find.text('TUTORIAL'));
      expect(launched, [video]);
      expect(find.text(_videoSaid), findsNothing);
      expect(reported, isEmpty);
      await close(t);
    });
  });

  group('Exercise guide sheet', () {
    Future<void> openGuide(WidgetTester t) async {
      await open(
          t,
          Scaffold(
              body: Builder(
                  builder: (ctx) => TextButton(
                      onPressed: () => showExerciseGuide(ctx, 'Goblet Squat'),
                      child: const Text('guide')))));
      await t.tap(find.text('guide'));
      await settle(t);
    }

    testWidgets('"Watch form video" that does not open: said and recorded',
        (t) async {
      launchWorks = false;
      await openGuide(t);
      await tap(t, find.text('Watch form video'));
      expect(launched, hasLength(1), reason: 'premise');
      expect(find.text(_youtubeSaid), findsOneWidget,
          reason: 'THE defect: the tap did nothing and said nothing');
      expect(
          reported.map((f) => f.origin), ['ExerciseGuideSheet.watchExternal']);
      await close(t);
    });

    testWidgets('control: "Watch form video" opens; nothing said', (t) async {
      await openGuide(t);
      await tap(t, find.text('Watch form video'));
      expect(launched, hasLength(1));
      expect(launched.single, startsWith('https://www.youtube.com/results'));
      expect(find.text(_youtubeSaid), findsNothing);
      expect(reported, isEmpty);
      await close(t);
    });
  });
}
