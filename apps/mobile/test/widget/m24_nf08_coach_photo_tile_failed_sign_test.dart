import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/coach/domain/package_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/dashboard/presentation/client_detail_screen.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart'
    show progressPhotoMissingMessage;
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/two_coach_postgrest.dart';

// Mission 24 · M23-NF-08 (review NU-1 residual) · the coach's client page,
// Progress Photos tile of a photo whose signature FAILED.
//
// clientDetailProvider left a row with no `url` both when the photo's file is
// not there and when signing it failed (offline, a storage 5xx, a refused
// token). The tile (M23 E-07) reads "no url" as "This photo is no longer
// available.", so after a transient failure the coach was told the client's
// photo is gone. The provider now marks a row whose signing failed, and the
// tile says "Couldn't open" (its existing words for a photo it could not
// load). "Not there" is decided by the one shared definition
// (core/data/storage_object_missing.dart, as Body Progress uses): 404 /
// not_found. A 400 that is not "not found" (an expired token is a 400
// "InvalidJWT") is a failure, no longer "missing".
//
// The rows on screen are the REAL provider's answer over a fake storage
// (TwoCoachPostgrest), handed to the page as E-07's test does (side reads
// overridden). MOCKED.
// HOW TO SEE IT FAIL: coach_ecosystem_provider.dart and
// client_detail_screen.dart from mission24/impl/P/before/: every failed
// signature reads "This photo is no longer available.".

const _client = 'nf08-client';

/// TwoCoachPostgrest, plus a sign request with no connection ([offline]) or
/// with a given answer ([answers]), by object path suffix.
class _Server extends TwoCoachPostgrest {
  final offline = <String>{};
  final answers = <String, (int, Map<String, Object?>)>{};

  @override
  void reset() {
    super.reset();
    offline.clear();
    answers.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.contains('/object/sign/')) {
      if (offline.any(path.endsWith)) {
        throw http.ClientException('no connection SECRET', request.url);
      }
      for (final a in answers.entries) {
        if (path.endsWith(a.key)) {
          final (status, body) = a.value;
          return http.StreamedResponse(
              Stream.value(utf8.encode(jsonEncode(body))), status,
              request: request, headers: {'content-type': 'application/json'});
        }
      }
    }
    return super.send(request);
  }
}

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

void main() {
  final server = _Server();
  final reported = <String>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    reported.clear();
    setFailureSink((f) => reported.add(f.origin));
    await signInAs(memberA);
    server.seed('user_profiles', memberA, [
      {'id': _client, 'first_name': 'Ada'}
    ]);
  });
  tearDown(resetFailureSink);

  void gallery(List<String> names) =>
      server.seed('progress_photo_logs', memberA, [
        for (final (i, n) in names.indexed)
          {
            'id': 'ph-$i',
            'user_id': _client,
            'storage_path': '$_client/$n',
            'logged_at': '2026-11-0${i + 1}T10:00:00Z',
          }
      ]);

  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(ok(), isTrue, reason: 'never: $what');
  }

  /// The coach opens the client's page: the REAL clientDetailProvider, as
  /// coach A. Its photo rows, newest first.
  Future<List<Map<String, dynamic>>> readPage(WidgetTester t) async =>
      (await t.runAsync(() async {
        final c = ProviderContainer(overrides: [
          tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
        ]);
        try {
          c.listen(currentUserProvider, (_, __) {});
          await until(() => c.read(currentUserProvider)?.id == memberA, 'A');
          final p = clientDetailProvider(_client);
          c.read(openClientPagesProvider).opened(_client, memberA);
          c.listen<AsyncValue<Object?>>(p, (_, __) {});
          await until(() => c.read(p) is! AsyncLoading, 'the page');
          return (c.read(p).requireValue['progress_photos'] as List)
              .cast<Map<String, dynamic>>();
        } finally {
          c.dispose();
        }
      }))!;

  Future<void> show(WidgetTester t, List<Map<String, dynamic>> photos) async {
    t.view
      ..physicalSize = const Size(390, 844 * 16)
      ..devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        clientDetailProvider(_client)
            .overrideWith((ref) async => _page(photos)),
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
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Finder tiles() => find.descendant(
      of: find.byType(GridView), matching: find.byType(GestureDetector));
  Finder inTiles(Finder f) => find.descendant(of: tiles(), matching: f);
  Iterable<String> drawn(WidgetTester t) => t
      .widgetList<Image>(inTiles(find.byType(Image)))
      .map((i) => (i.image as NetworkImage).url);

  /// The tile of a photo whose signature failed: "Couldn't open", not
  /// "gone"; no image asked for, nothing to open.
  Future<void> expectCouldntOpen(WidgetTester t, String why) async {
    expect(inTiles(find.text("Couldn't open")), findsOneWidget,
        reason: 'THE defect ($why): the coach was told the photo is gone');
    expect(inTiles(find.text(progressPhotoMissingMessage)), findsNothing,
        reason: '$why is not a photo that is gone');
    expect(inTiles(find.byType(Image)), findsNothing,
        reason: 'no address, no image request');
    await t.tap(tiles().first);
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
    expect(find.byType(InteractiveViewer), findsNothing,
        reason: 'nothing to open');
    expect(find.textContaining('SECRET'), findsNothing);
  }

  testWidgets('a photo whose file is not there: "no longer available"',
      (t) async {
    gallery(['gone.jpg']); // not in server.photos: storage answers 404
    final rows = await readPage(t);
    expect(rows.single['url'], isNull, reason: 'premise: not signed');
    await show(t, rows);
    expect(inTiles(find.text(progressPhotoMissingMessage)), findsOneWidget);
    expect(inTiles(find.text("Couldn't open")), findsNothing);
    expect(reported, isEmpty, reason: 'a missing photo is not a failure');
    await close(t);
  });

  testWidgets(
      'a photo whose signature failed (storage 500): "Couldn\'t open", '
      'recorded once', (t) async {
    gallery(['a.jpg', 'b.jpg']);
    server.photos.addAll(['$_client/a.jpg', '$_client/b.jpg']);
    server.fails
      ..add('POST a.jpg:$memberA')
      ..add('POST b.jpg:$memberA');
    final rows = await readPage(t);
    expect(rows.map((r) => r['url']), [null, null], reason: 'premise');
    expect(reported, ['clientDetailProvider.signPhoto'],
        reason: 'recorded once per load (M18 CL-8), unchanged');
    await show(t, rows);
    expect(inTiles(find.text("Couldn't open")), findsNWidgets(2),
        reason: 'THE defect: both said "no longer available"');
    expect(inTiles(find.text(progressPhotoMissingMessage)), findsNothing);
    expect(inTiles(find.byType(Image)), findsNothing);
    await close(t);
  });

  testWidgets('one missing and one failed are told apart, tile by tile',
      (t) async {
    gallery(['a.jpg', 'gone.jpg']);
    server.photos.add('$_client/a.jpg');
    server.fails.add('POST a.jpg:$memberA');
    final rows = await readPage(t);
    await show(t, rows);
    expect(inTiles(find.text("Couldn't open")), findsOneWidget);
    expect(inTiles(find.text(progressPhotoMissingMessage)), findsOneWidget);
    expect(reported, ['clientDetailProvider.signPhoto']);
    await close(t);
  });

  testWidgets('no connection while signing: "Couldn\'t open"', (t) async {
    gallery(['a.jpg']);
    server.photos.add('$_client/a.jpg');
    server.offline.add('$_client/a.jpg');
    final rows = await readPage(t);
    expect(rows.single['url'], isNull, reason: 'premise');
    expect(reported, ['clientDetailProvider.signPhoto']);
    await show(t, rows);
    await expectCouldntOpen(t, 'offline');
    await close(t);
  });

  testWidgets(
      'a refused token (400 InvalidJWT) is a failure, not a missing photo',
      (t) async {
    gallery(['a.jpg']);
    server.photos.add('$_client/a.jpg');
    server.answers['$_client/a.jpg'] = (
      400,
      {
        'statusCode': '400',
        'error': 'InvalidJWT',
        'message': '"exp" claim timestamp check failed SECRET'
      }
    );
    final rows = await readPage(t);
    expect(reported, ['clientDetailProvider.signPhoto'],
        reason: 'a 400 that is not "not found" was taken for a missing '
            'photo and recorded nowhere');
    await show(t, rows);
    await expectCouldntOpen(t, 'an expired token');
    await close(t);
  });

  testWidgets('control: a signed photo is drawn from its URL', (t) async {
    gallery(['a.jpg']);
    server.photos.add('$_client/a.jpg');
    final rows = await readPage(t);
    await show(t, rows);
    expect(drawn(t).single, contains('$_client/a.jpg'));
    // (The image itself cannot load in a widget test; its errorBuilder may
    // read "Couldn't open". The address is what was signed.)
    expect(inTiles(find.text(progressPhotoMissingMessage)), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      'opening the page again after a failed signature signs again: the '
      'photo is shown', (t) async {
    // The page has no photo retry of its own (none is added); a new read of
    // the page (leaving and opening it) is its retry.
    gallery(['a.jpg']);
    server.photos.add('$_client/a.jpg');
    server.fails.add('POST a.jpg:$memberA');
    final first = await readPage(t);
    await show(t, first);
    expect(inTiles(find.text("Couldn't open")), findsOneWidget,
        reason: 'premise: the first read failed');
    await close(t);

    server.fails.clear();
    final again = await readPage(t);
    await show(t, again);
    expect(drawn(t).single, contains('$_client/a.jpg'),
        reason: 'signed this time, and drawn');
    expect(inTiles(find.text(progressPhotoMissingMessage)), findsNothing);
    expect(server.count('POST a.jpg:$memberA'), 2,
        reason: 'premise: signed once per read');
    await close(t);
  });
}
