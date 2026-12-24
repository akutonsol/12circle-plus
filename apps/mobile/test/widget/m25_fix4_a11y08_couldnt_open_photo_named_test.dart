import 'package:circle_fitness/core/time/local_day.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/member_switch_server.dart';

// Mission 25 · FIX4 · M25-A11Y-08 (item4 REVIEW_ITEM4_A11Y): the "couldn't
// open" photo states were icon-only. This is where M25's photo paths end when
// they fail (a PS-I4-14 re-sign that fails, a W45b kept page whose URLs
// expired, a signature that failed):
//   * Body Progress gallery, grid tile: a photo that could not be signed
//     (`unopened`), or whose image did not load, drew only
//     `Icons.broken_image_outlined`;
//   * Body Progress gallery, list row: the same, and a load that failed drew
//     `Icons.image_outlined`;
//   * the coach's client page, the client's baseline photos: a load that
//     failed drew a blank box.
// A screen reader read the tile's date and label as if the photo were there.
//
// Now each of those marks carries the existing words, "Couldn't open"
// (`progressPhotoCouldntOpenMessage`, progress_screen.dart, already shown as
// text by the comparison card and the coach's gallery), as its semantic
// label only. Nothing drawn changes; showing the words in the tile is the
// owner's (A11Y-08 owner question). A photo that is gone keeps its visible
// "no longer available" line and is not called "Couldn't open".
//
// Harness: Body Progress over support/member_switch_server.dart
// (m25_w2_ps14's); the client page as m23_p3_e07_coach_photo_tile_
// unavailable_test (its reads overridden). The test binding answers every
// image request 400, so a signed photo's image fails to load here (the
// errorBuilder state). MOCKED.
// HOW TO SEE IT FAIL: progress_screen.dart and client_detail_screen.dart
// from cplus-run/mission25/impl/FIX4/before/ (logs/A11Y-08_before.log).

const _client = 'a8-client';

Finder _galleryCards() =>
    find.byWidgetPredicate((w) => w.runtimeType.toString() == '_GalleryCard',
        description: 'gallery card');

/// Whether the node a screen reader reads for [mark] (the tile's, the row's:
/// the mark's words join the date and label read with it) says "Couldn't
/// open" as one of its lines.
bool _said(WidgetTester t, Finder mark) => t
    .getSemantics(mark)
    .getSemanticsData()
    .label
    .split('\n')
    .contains(progressPhotoCouldntOpenMessage);

Finder _in(Finder within, Finder f) => find.descendant(of: within, matching: f);

void main() {
  final server = MemberSwitchServer();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    localDayClock = () => DateTime(2026, 12, 10, 9);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
      'progress_photo_logs': {
        memberA: [
          {
            'id': 'p1',
            'storage_path': '$memberA/gallery_1.jpg',
            'side': 'front',
            'logged_at': '2026-12-09T08:00:00Z',
          },
        ],
      },
    });
    server.objects.add('$memberA/gallery_1.jpg');
  });
  tearDown(() => localDayClock = DateTime.now);

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openGallery(WidgetTester t, {bool list = false}) async {
    await t.binding.setSurfaceSize(const Size(500, 4000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: ProgressScreen(initialTab: 2))));
    await settle(t);
    if (list) {
      await t.tap(find.byIcon(Icons.view_list_rounded));
      await settle(t, 3);
      expect(_galleryCards(), findsNothing, reason: 'premise: the list');
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  /// The list row of the gallery photo ("Front photo").
  Finder row() => find
      .ancestor(of: find.text('Front photo'), matching: find.byType(Row))
      .first;

  group('Body Progress, a photo that could not be signed', () {
    setUp(() => server.unsignable.add('$memberA/gallery_1.jpg'));

    testWidgets('grid tile: named "Couldn\'t open"', (t) async {
      final handle = t.ensureSemantics();
      await openGallery(t);
      expect(_galleryCards(), findsOneWidget, reason: 'premise: one tile');
      expect(
          find.descendant(
              of: _galleryCards(),
              matching: find.byIcon(Icons.broken_image_outlined)),
          findsOneWidget,
          reason: 'premise: the broken-image mark, as drawn before');
      expect(
          _said(t,
              _in(_galleryCards(), find.byIcon(Icons.broken_image_outlined))),
          isTrue,
          reason: 'THE defect: icon-only, read as if the photo were there');
      handle.dispose();
      await close(t);
    });

    testWidgets('list row: named "Couldn\'t open"', (t) async {
      final handle = t.ensureSemantics();
      await openGallery(t, list: true);
      expect(
          find.descendant(
              of: row(), matching: find.byIcon(Icons.broken_image_outlined)),
          findsOneWidget,
          reason: 'premise: as drawn before');
      expect(_said(t, _in(row(), find.byIcon(Icons.broken_image_outlined))),
          isTrue,
          reason: 'THE defect');
      handle.dispose();
      await close(t);
    });
  });

  group('Body Progress, a signed photo whose image did not load', () {
    testWidgets('grid tile: named "Couldn\'t open"', (t) async {
      final handle = t.ensureSemantics();
      await openGallery(t);
      expect(find.descendant(of: _galleryCards(), matching: find.byType(Image)),
          findsOneWidget,
          reason: 'premise: the signed photo is asked for');
      expect(
          find.descendant(
              of: _galleryCards(),
              matching: find.byIcon(Icons.broken_image_outlined)),
          findsOneWidget,
          reason: 'premise: its load failed (the errorBuilder)');
      expect(
          _said(t,
              _in(_galleryCards(), find.byIcon(Icons.broken_image_outlined))),
          isTrue,
          reason: 'THE defect');
      handle.dispose();
      await close(t);
    });

    testWidgets('list row: named "Couldn\'t open"', (t) async {
      final handle = t.ensureSemantics();
      await openGallery(t, list: true);
      expect(
          find.descendant(
              of: row(), matching: find.byIcon(Icons.image_outlined)),
          findsOneWidget,
          reason: 'premise: its load failed (the errorBuilder), as drawn');
      expect(_said(t, _in(row(), find.byIcon(Icons.image_outlined))), isTrue,
          reason: 'THE defect');
      handle.dispose();
      await close(t);
    });
  });

  testWidgets(
      'control: a photo that is gone is not called "Couldn\'t open" (its '
      'row says "no longer available")', (t) async {
    final handle = t.ensureSemantics();
    server.objects.remove('$memberA/gallery_1.jpg');
    await openGallery(t, list: true);
    expect(
        find.descendant(
            of: row(), matching: find.text(progressPhotoMissingMessage)),
        findsOneWidget,
        reason: 'premise');
    expect(_said(t, _in(row(), find.byIcon(Icons.broken_image_outlined))),
        isFalse);
    handle.dispose();
    await close(t);
  });

  testWidgets(
      "the coach's client page: a baseline photo that did not load is named "
      '"Couldn\'t open"', (t) async {
    final handle = t.ensureSemantics();
    t.view
      ..physicalSize = const Size(390, 844 * 16)
      ..devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        clientDetailProvider(_client).overrideWith((ref) async => {
              'id': _client,
              'first_name': 'Ada',
              'last_name': 'Client',
              'role': 'client',
              'onboarding_complete': true,
              'created_at': DateTime.now().toUtc().toIso8601String(),
              'habits': const [],
              'weekly_checkins': const [],
              'weight_logs': const [],
              'workout_logs': const [],
              'progress_photos': const [],
              'onboarding_photos': {
                'front': 'https://photos.invalid/front.jpg'
              },
              'whole_history': {
                'weekly_checkins': true,
                'weight_logs': true,
                'workout_logs': true
              },
            }),
        clientAssessmentProvider(_client).overrideWith((ref) async =>
            const ClientAssessment(ClientAssessmentStatus.loaded, {})),
        clientHasPaidPlanProvider(_client).overrideWith((ref) async => true),
        clientScheduleProvider(_client).overrideWith((ref) async => null),
        clientScoreProvider(_client).overrideWith((ref) async => null),
        myProgramsProvider
            .overrideWith((ref) async => const <Map<String, dynamic>>[]),
      ],
      child: const MaterialApp(
        home: ClientDetailScreen(
            clientId: _client,
            clientName: 'Ada Client',
            owner: memberA,
            initialTab: 3),
      ),
    ));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 250));
    }
    final baseline = find
        .ancestor(
            of: find.text('STARTING PHOTOS · BASELINE'),
            matching: find.byType(Column))
        .first;
    expect(find.descendant(of: baseline, matching: find.byType(Image)),
        findsOneWidget,
        reason: 'premise: the baseline photo is asked for');
    expect(find.descendant(of: baseline, matching: find.text('Front')),
        findsOneWidget,
        reason: 'premise: its visible label, unchanged');
    expect(_said(t, _in(baseline, find.byType(Image))), isTrue,
        reason: 'THE defect: a blank box, nothing said');
    expect(
        find.descendant(
            of: baseline, matching: find.text(progressPhotoCouldntOpenMessage)),
        findsNothing,
        reason: 'nothing drawn changes: the words are not shown');
    handle.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });
}
