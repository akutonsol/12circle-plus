import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/still_reading.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart' show TwoMemberPostgrest;

// Mission 24 · Item 4 · batch X3 · PS-I4-01 (REVIEW_I4_PAGINATION_STORAGE
// I4-01): a baseline photo re-picked in intake replaces the one it replaces.
//
// A baseline photo is stored at `<uid>/<side>.<ext>`, and every reader — the
// intake probe, Body Progress (and its Comparison Tool) and the coach's Day 1
// view — takes the FIRST extension that exists, in the order jpg, jpeg, png,
// heic, webp. Body Progress clears the other extensions after storing a new
// photo (`replaceBaselinePhoto`, QAX-COR-07); intake did not. So a member whose
// Front was `front.jpg` and who picked a PNG instead in intake had both stored,
// and the member and their coach kept seeing the OLD photo; the new one was
// never shown.
//
// Intake now stores through `replaceBaselinePhoto`: the new photo first, then
// the other extensions are removed — as the member who picked it, and only
// while they are still signed in (a failed cleanup is recorded and does not
// fail the upload, as in Body Progress). The step behaves as before otherwise.
// No wording changed.
//
// MOCKED: MemberSwitchServer (real auth client, two members), extended here so
// storage keeps what is uploaded and loses what is removed (as storage does,
// within the owner's folder), and a coach (member B) may sign their client's
// photos.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission24/impl/I4_X3/before/.

const _photosPage = 21; // the intake's Progress Photos step
const _exts = ['jpg', 'jpeg', 'png', 'heic', 'webp'];

/// Member A's coach.
const _coach = memberB;

class _Bucket extends MemberSwitchServer {
  /// Every DELETE of progress photos: who asked, and the paths.
  final removals = <(String, List<String>)>[];

  /// X3b · F8: when set, a DELETE of progress photos is refused with this
  /// status (the member's own, still signed in); nothing is removed.
  int? refuseDeletes;

  @override
  void reset() {
    super.reset();
    removals.clear();
    refuseDeletes = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    const object = '/storage/v1/object/progress-photos/';
    final who = TwoMemberPostgrest.who(request);
    if (request.method == 'POST' && path.startsWith(object)) {
      final p = path.substring(object.length);
      if (p.startsWith('$who/')) objects.add(p);
    } else if (request.method == 'DELETE' &&
        path == '/storage/v1/object/progress-photos') {
      final paths = ((jsonDecode((request as http.Request).body)
              as Map)['prefixes'] as List)
          .cast<String>();
      removals.add((who, paths));
      final refused = refuseDeletes;
      if (refused != null) {
        return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({
              'statusCode': '$refused',
              'error': 'refused',
              'message': 'refused by the fake bucket',
            }))),
            refused,
            request: request,
            headers: {'content-type': 'application/json'});
      }
      objects.removeWhere((p) => paths.contains(p) && p.startsWith('$who/'));
    } else if (request.method == 'POST' &&
        path == '/storage/v1/object/sign/progress-photos' &&
        who == _coach) {
      // The coach's Day 1 view: the client's photos are signed for them.
      final paths =
          ((jsonDecode((request as http.Request).body) as Map)['paths'] as List)
              .cast<String>();
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode([
            for (final p in paths)
              objects.contains(p) && p.startsWith('$memberA/')
                  ? {
                      'path': p,
                      'signedURL': '/object/sign/progress-photos/$p?token=t',
                      'error': null
                    }
                  : {
                      'path': p,
                      'signedURL': null,
                      'error': 'Either the object does not exist or you do '
                          'not have access to it'
                    },
          ]))),
          200,
          request: request,
          headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Bucket();
  final reported = <AppFailure>[];
  late Directory tmp;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    tmp = Directory.systemTemp.createTempSync('m24_ps01');
    // A real 1×1 PNG, picked from the library as `front.png`.
    final png = File('${tmp.path}/front.png')
      ..writeAsBytesSync(base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhf'
          'DwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'),
            (call) async => png.path);
  });

  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'), null);
    tmp.deleteSync(recursive: true);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {
            'id': memberA,
            'onboarding_step': _photosPage,
            'weight_kg': 80.0,
            'weight_goal_kg': 75.0,
          }
        ],
        _coach: [
          {'id': memberA, 'first_name': 'Alma', 'last_name': 'Reyes'}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
    });
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Finder preview() =>
      find.byWidgetPredicate((w) => w is Image && w.image is MemoryImage);

  /// Intake, on Progress Photos, with the stored Front found by the probe;
  /// the member picks a PNG for Front and taps Continue.
  Future<void> repickFrontInIntake(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(430, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(find.text('Continue (1/3)'), findsOneWidget,
        reason: 'premise: the stored Front was found');
    await t.tap(find.text('Front Photo'));
    await settle(t, 3);
    await t.tap(find.text('Choose from Library'));
    await pumpUntil(t, () => preview().evaluate().isNotEmpty,
        what: 'the picked PNG to be read and shown');
    await settle(t, 3);
    await t.tap(find.text('Continue (1/3)'));
    await t.pump();
    await pumpUntil(t, () => find.text('Uploading...').evaluate().isEmpty,
        what: 'the upload run to finish');
    await settle(t);
  }

  /// Body Progress, Photos tab: the URLs of the photos on screen.
  Future<List<String>> bodyProgressPhotos(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2600));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t, 8);
    final tab = find.descendant(
        of: find.byWidgetPredicate((w) =>
            w is Semantics &&
            w.properties.button == true &&
            w.properties.selected != null),
        matching: find.text('Photos'));
    expect(tab, findsOneWidget, reason: 'premise: the Photos tab');
    await t.ensureVisible(tab);
    await t.pump();
    await t.tap(tab);
    await settle(t, 8);
    return t
        .widgetList<Image>(find.byType(Image))
        .map((i) => i.image)
        .whereType<NetworkImage>()
        .map((i) => i.url)
        .toList();
  }

  /// The coach's client page: the Day 1 photos it found.
  Future<Map> coachDayOne(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
    await t.runAsync(() => signInAs(_coach));
    final c = ProviderContainer(overrides: [
      tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
    ]);
    c.listen(currentUserProvider, (_, __) {});
    await t.runAsync(() async {
      for (var i = 0;
          i < 400 && c.read(currentUserProvider)?.id != _coach;
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    });
    expect(c.read(currentUserProvider)?.id, _coach, reason: 'premise');
    final p = clientDetailProvider(memberA);
    c.read(openClientPagesProvider).opened(memberA, _coach);
    c.listen<AsyncValue<Object?>>(p, (_, __) {});
    await t.runAsync(() async {
      for (var i = 0; i < 400 && c.read(p) is! AsyncData; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    });
    expect(c.read(p), isA<AsyncData>(), reason: 'premise: the page loaded');
    final photos = c.read(p).requireValue['onboarding_photos'] as Map;
    c.dispose();
    return photos;
  }

  testWidgets(
      'THE defect: front.jpg is stored; the member picks a PNG for Front in '
      'intake. Only front.png is left, and the member\'s Body Progress shows '
      'it', (t) async {
    server.objects.add('$memberA/front.jpg');
    await repickFrontInIntake(t);

    expect(server.objects, contains('$memberA/front.png'),
        reason: 'premise: the new photo was stored');
    expect(find.text('Continue (1/3)'), findsNothing,
        reason: 'the step moved on, as before');
    expect(reported, isEmpty);

    final member = await bodyProgressPhotos(t);
    expect(member.where((u) => u.contains('$memberA/front.')).toList(),
        [contains('$memberA/front.png')],
        reason: 'THE defect: Body Progress showed the old front.jpg');

    // In storage: only the new photo is left, cleared as the member.
    expect(server.objects, {'$memberA/front.png'},
        reason: 'THE defect: the old front.jpg was left, and is read first');
    final removal = server.removals.single;
    expect(removal.$1, memberA, reason: 'removed as the member who picked');
    expect(removal.$2.toSet(), {
      for (final e in _exts)
        if (e != 'png') '$memberA/front.$e'
    });
    final upload = server.seen.indexWhere((r) =>
        r.method == 'POST' && r.target == 'progress-photos/$memberA/front.png');
    final delete = server.seen.indexWhere((r) => r.method == 'DELETE');
    expect(upload, lessThan(delete),
        reason: 'stored first, then the old one cleared (QAX-COR-07)');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  });

  testWidgets(
      'THE defect, as the coach sees it: after the same re-pick, the '
      'client\'s Day 1 photos show the PNG', (t) async {
    server.objects.add('$memberA/front.jpg');
    await repickFrontInIntake(t);
    expect(server.objects, contains('$memberA/front.png'),
        reason: 'premise: the new photo was stored');

    final dayOne = await coachDayOne(t);
    expect(dayOne['front'], contains('$memberA/front.png'),
        reason: 'THE defect: the coach\'s Day 1 showed the old front.jpg');
    await t.runAsync(() => signInAs(memberA));
    // The sign-in's own timers (a provider refresh, the realtime retry).
    await t.pump(const Duration(seconds: 12));
  });

  testWidgets(
      'control: no earlier photo — the PNG is stored, the cleanup finds '
      'nothing to remove, the step moves on', (t) async {
    await t.binding.setSurfaceSize(const Size(430, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(find.text('Continue'), findsOneWidget, reason: 'premise: no photo');
    await t.tap(find.text('Front Photo'));
    await settle(t, 3);
    await t.tap(find.text('Choose from Library'));
    await pumpUntil(t, () => find.text('Continue (1/3)').evaluate().isNotEmpty,
        what: 'the pick to count');
    await t.tap(find.text('Continue (1/3)'));
    await t.pump();
    await pumpUntil(t, () => find.text('Uploading...').evaluate().isEmpty,
        what: 'the upload run to finish');
    await settle(t);
    expect(server.objects, {'$memberA/front.png'});
    expect(find.text('Continue (1/3)'), findsNothing, reason: 'moved on');
    expect(reported, isEmpty);
  });

  for (final status in [403, 500]) {
    testWidgets(
        'X3b · F8: the same member\'s cleanup is refused ($status) — the new '
        'photo counts, the step moves on; recorded as the cleanup, not as a '
        'failed upload', (t) async {
      server.objects.add('$memberA/front.jpg');
      server.refuseDeletes = status;
      await repickFrontInIntake(t);
      expect(server.objects, contains('$memberA/front.png'),
          reason: 'premise: the new photo was stored');
      expect(server.removals.single.$1, memberA,
          reason: 'premise: the cleanup was asked, as the member');
      expect(server.objects, contains('$memberA/front.jpg'),
          reason: 'premise: refused, so the old copy is still there');
      expect(find.text('Continue (1/3)'), findsNothing,
          reason: 'the step moved on: the upload itself succeeded');
      expect(reported.map((f) => f.origin).toList(),
          ['intake.photos.cleanup.front'],
          reason: 'recorded once, as the cleanup; never as '
              'intake.photos.upload.front');
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 12));
    });
  }

  testWidgets(
      'the member changes while the new photo is being stored: the other '
      'extensions are NOT removed as the next member; recorded, not said',
      (t) async {
    server.objects.add('$memberA/front.jpg');
    server
      ..holdUploadsOf = memberA
      ..uploadGate = Completer<void>();
    await t.binding.setSurfaceSize(const Size(430, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    await t.tap(find.text('Front Photo'));
    await settle(t, 3);
    await t.tap(find.text('Choose from Library'));
    await pumpUntil(t, () => preview().evaluate().isNotEmpty,
        what: 'the picked PNG to be read and shown');
    await settle(t, 3);
    await t.tap(find.text('Continue (1/3)'));
    await t.pump();
    await pumpUntil(
        t,
        () => server.seen.any((r) =>
            r.method == 'POST' &&
            r.target == 'progress-photos/$memberA/front.png'),
        what: 'the upload to be sent');
    await t.runAsync(() => signInAs(memberB));
    server.uploadGate!.complete();
    await settle(t);
    expect(server.objects, contains('$memberA/front.png'),
        reason: 'premise: the upload itself went through, as A');
    expect(server.removals, isEmpty,
        reason: 'nothing is removed as the next member (or as A, gone)');
    expect(
        server.writes().where(
            (w) => w.who == memberB && w.target.startsWith('progress-photos')),
        isEmpty);
    expect(
        reported.map((f) => f.origin), contains('intake.photos.cleanup.front'),
        reason: 'the cleanup that was not done is recorded');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
    await t.runAsync(() => signInAs(memberA));
  });
}
