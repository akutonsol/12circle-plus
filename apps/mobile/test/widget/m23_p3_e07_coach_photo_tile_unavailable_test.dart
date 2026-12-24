import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart'
    show progressPhotoMissingMessage;
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/two_member_postgrest.dart'
    show TwoMemberPostgrest, initTwoMemberSupabase, memberA, signInAs;

// Mission 23 · P3 · E-07 (category-1 part only) · a coach's view of a client's
// progress photo that cannot be opened.
//
// clientDetailProvider gives a photo row a `url` only when storage signed it;
// a photo whose file is gone (or would not sign) has none. The tile drew
// `Image.network('')` and its errorBuilder a blank grey box — nothing said
// there was a photo that could not be shown. It now says what the member's own
// Progress screen says: no URL → "This photo is no longer available."
// (progressPhotoMissingMessage); a signed image that fails to load (offline, a
// storage 5xx, an expired URL) → "Couldn't open" (progress_screen.dart's
// `_couldntOpen`), not "gone" (review NU-1). The header count is unchanged;
// "N photos could not be opened" would be new copy (owner item). Residual
// (M23-NF-08): the provider also leaves no url when signing FAILED, so such a
// tile says "no longer available" too.
//
// Harness: a signed-in coach (a fake session over a fake server on an
// unroutable URL); the client's page and its side reads overridden (as
// m17_client_detail_fit_test.dart). MOCKED.
// HOW TO SEE IT FAIL: client_detail_screen.dart as it was before this item
// (p3_impl/NU/logs/E-07_before.log): a grey box, no text.

const _client = 'e07-client';

Map<String, dynamic> _page(List<Map<String, dynamic>> photos) => {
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
      'progress_photos': photos,
      'whole_history': {
        'weekly_checkins': true,
        'weight_logs': true,
        'workout_logs': true
      },
    };

Future<void> _open(WidgetTester t, List<Map<String, dynamic>> photos) async {
  t.view
    ..physicalSize = const Size(390, 844 * 16)
    ..devicePixelRatio = 1.0;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [
      clientDetailProvider(_client).overrideWith((ref) async => _page(photos)),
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
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 250));
  }
}

Future<void> _close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await t.pump(const Duration(seconds: 5));
}

Finder _tiles() => find.descendant(
    of: find.byType(GridView), matching: find.byType(GestureDetector));

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(TwoMemberPostgrest());
    await signInAs(memberA);
  });

  testWidgets('a photo storage would not sign says it is not available',
      (t) async {
    await _open(t, [
      // Not signed: its file is gone (the provider set no url).
      {'storage_path': '$_client/gallery_1.jpg', 'side': 'front'},
    ]);
    expect(find.text('PROGRESS PHOTOS (1)'), findsOneWidget,
        reason: 'premise, and the count is unchanged');
    expect(_tiles(), findsOneWidget, reason: 'premise: one tile');
    expect(
        find.descendant(
            of: _tiles(), matching: find.text(progressPhotoMissingMessage)),
        findsOneWidget,
        reason: 'THE defect: a blank grey box said nothing');
    expect(find.descendant(of: _tiles(), matching: find.byType(Image)),
        findsNothing,
        reason: 'no image is asked for with no address');
    expect(t.takeException(), isNull);
    await _close(t);
  });

  testWidgets('a signed photo that fails to load says "Couldn\'t open"',
      (t) async {
    // The test binding answers every image request 400: the errorBuilder.
    await _open(t, [
      {'url': 'https://photos.invalid/p1.jpg', 'storage_path': 'x'},
    ]);
    expect(find.descendant(of: _tiles(), matching: find.byType(Image)),
        findsOneWidget,
        reason: 'premise: the signed photo is asked for');
    expect(find.descendant(of: _tiles(), matching: find.text("Couldn't open")),
        findsOneWidget,
        reason: 'THE defect: its failed load was a blank grey box');
    expect(
        find.descendant(
            of: _tiles(), matching: find.text(progressPhotoMissingMessage)),
        findsNothing,
        reason: 'review NU-1: a failed load is not a photo that is gone');
    await _close(t);
  });

  testWidgets('control: a photo with no address is not opened on tap',
      (t) async {
    await _open(t, [
      {'storage_path': '$_client/gallery_1.jpg'},
    ]);
    await t.tap(_tiles().first);
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(InteractiveViewer), findsNothing);
    await _close(t);
  });
}
