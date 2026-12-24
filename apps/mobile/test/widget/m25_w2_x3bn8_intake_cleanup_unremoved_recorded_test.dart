import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart' show TwoMemberPostgrest;

// Mission 25 · W2 · X3b-N8, the decision-free part (REVIEW_I4_X3b N8;
// _backlog_add #23).
//
// A baseline photo re-picked in intake is stored first, then the copies under
// the other extensions are removed (M24 · PS-I4-01, `replaceBaselinePhoto`).
// Storage's remove does NOT throw for an object it may not delete: under
// row-level security it answers 200 with the objects it removed — none — and
// the old copy stays. Every reader takes the first extension that exists
// (jpg first), so the member and their coach keep seeing the OLD photo, and
// nothing was recorded: intake took a 200 as "removed".
//
// Now intake looks, as Body Progress already does (P0-FL-56a,
// progress_screen.dart `_setBaselinePhoto`) and as `clearCoachVoice` does
// (P0-FL-57a): after the remove it lists the side's copies, as the member who
// picked (and only while they are still signed in), and a copy under another
// extension still there is a failed cleanup — recorded through the existing
// `onCleanupError` path ('intake.photos.cleanup.<side>'). Nothing new is
// deleted, no reader order changes, nothing new is said (intake records a
// failed cleanup and moves on, as before). WHICH photo is shown while a stale
// copy stays is not changed here (owner/external: reader rule, retry, or a
// server-side cleanup).
//
// Also pinned: a failed replacement (the new photo's upload refused) never
// removes the original.
//
// MOCKED: MemberSwitchServer (real auth client), extended here so storage
// keeps what is uploaded, removes what a remove may remove and answers with
// the objects it removed (as storage-api does), lists a folder by name prefix
// (as storage-api's search does), and — [keepOnRemove] — answers a remove
// 200 with nothing removed, as row-level security does.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission25/impl/W2/before/.

const _photosPage = 21; // the intake's Progress Photos step
const _exts = ['jpg', 'jpeg', 'png', 'heic', 'webp'];

class _Bucket extends MemberSwitchServer {
  /// Every remove of progress photos: who asked, and the paths.
  final removals = <(String, List<String>)>[];

  /// Every list of progress photos: who asked, the folder and the search.
  final lists = <(String, String, String)>[];

  /// The order of storage calls: 'upload', 'remove', 'list'.
  final storageCalls = <String>[];

  /// Row-level security refused the delete: `200 []`, nothing removed.
  bool keepOnRemove = false;

  /// The list itself fails (500).
  bool listFails = false;

  /// An upload of a progress photo is refused (500).
  bool uploadFails = false;

  @override
  void reset() {
    super.reset();
    removals.clear();
    lists.clear();
    storageCalls.clear();
    keepOnRemove = listFails = uploadFails = false;
  }

  http.StreamedResponse _reply(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});

  Map<String, Object?> _file(String name) => {
        'name': name,
        'id': 'obj-$name',
        'updated_at': '2026-12-01T00:00:00Z',
        'created_at': '2026-12-01T00:00:00Z',
        'last_accessed_at': '2026-12-01T00:00:00Z',
        'metadata': <String, Object?>{},
      };

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    const object = '/storage/v1/object/progress-photos/';
    final who = TwoMemberPostgrest.who(request);
    if (request.method == 'POST' && path.startsWith(object)) {
      storageCalls.add('upload');
      if (uploadFails) {
        return _reply(
            {'statusCode': '500', 'error': 'x', 'message': 'refused SECRET'},
            500,
            request);
      }
      final p = path.substring(object.length);
      if (p.startsWith('$who/')) objects.add(p);
    } else if (request.method == 'DELETE' &&
        path == '/storage/v1/object/progress-photos') {
      storageCalls.add('remove');
      final paths = ((jsonDecode((request as http.Request).body)
              as Map)['prefixes'] as List)
          .cast<String>();
      removals.add((who, paths));
      final hold = holds['DELETE progress-photos:$who'];
      if (hold != null) await hold.future;
      final removed = keepOnRemove
          ? const <String>[]
          : [
              for (final p in objects)
                if (paths.contains(p) && p.startsWith('$who/')) p
            ];
      objects.removeAll(removed);
      return _reply([for (final p in removed) _file(p)], 200, request);
    } else if (request.method == 'POST' &&
        path == '/storage/v1/object/list/progress-photos') {
      storageCalls.add('list');
      final body = jsonDecode((request as http.Request).body) as Map;
      final folder = '${body['prefix']}';
      final search = '${body['search'] ?? ''}';
      lists.add((who, folder, search));
      if (listFails) {
        return _reply(
            {'statusCode': '500', 'error': 'x', 'message': 'refused SECRET'},
            500,
            request);
      }
      // Only the member's own folder is visible to them.
      return _reply([
        for (final p in objects)
          if (folder == who &&
              p.startsWith('$folder/') &&
              p.substring(folder.length + 1).startsWith(search))
            _file(p.substring(folder.length + 1)),
      ], 200, request);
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
    tmp = Directory.systemTemp.createTempSync('m25_x3bn8');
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
        memberB: [
          {'id': memberB, 'onboarding_step': 0}
        ],
      },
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

  List<String> origins() => [for (final f in reported) f.origin];

  /// Intake, on Progress Photos ([stored]: with a Front the probe finds);
  /// the member picks a PNG for Front and taps Continue.
  Future<void> pickFrontAndContinue(WidgetTester t,
      {bool stored = true, bool waitForUpload = true}) async {
    await t.binding.setSurfaceSize(const Size(430, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: IntakeFlowScreen())));
    await settle(t);
    expect(find.text(stored ? 'Continue (1/3)' : 'Continue'), findsOneWidget,
        reason: stored
            ? 'premise: the stored Front was found'
            : 'premise: no photo stored');
    await t.tap(find.text('Front Photo'));
    await settle(t, 3);
    await t.tap(find.text('Choose from Library'));
    await pumpUntil(t, () => preview().evaluate().isNotEmpty,
        what: 'the picked PNG to be read and shown');
    await settle(t, 3);
    await t.tap(find.text('Continue (1/3)'));
    await t.pump();
    if (!waitForUpload) return;
    await pumpUntil(t, () => find.text('Uploading...').evaluate().isEmpty,
        what: 'the upload run to finish');
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  testWidgets(
      'THE defect: the remove answers 200 and removes nothing (row-level '
      'security) — the old front.jpg is still there; recorded as the '
      'cleanup, the step moves on', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.keepOnRemove = true;
    await pickFrontAndContinue(t);

    expect(server.objects, {'$memberA/front.png', '$memberA/front.jpg'},
        reason: 'premise: the new photo was stored and the old one kept');
    expect(server.removals.single.$1, memberA,
        reason: 'premise: the cleanup was asked, as the member');
    expect(find.text('Continue (1/3)'), findsNothing,
        reason: 'the step moved on, as before: the upload succeeded');
    expect(origins(), ['intake.photos.cleanup.front'],
        reason: 'THE defect: a 200 was taken as "removed" and nothing was '
            'recorded, while the old photo is the one every reader shows');
    expect(reported.single.error, isA<StateError>());
    expect(server.lists, [(memberA, memberA, 'front.')],
        reason: 'looked for, in the member\'s own folder, as the member');
    expect(server.storageCalls, ['upload', 'remove', 'list'],
        reason: 'stored, then removed, then checked');
    await close(t);
  });

  testWidgets(
      'CONTROL: the remove really removes — checked, nothing left, nothing '
      'recorded', (t) async {
    server.objects.add('$memberA/front.jpg');
    await pickFrontAndContinue(t);
    expect(server.objects, {'$memberA/front.png'});
    expect(server.removals.single.$2.toSet(), {
      for (final e in _exts)
        if (e != 'png') '$memberA/front.$e'
    });
    expect(find.text('Continue (1/3)'), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      'CONTROL: no earlier photo — the remove answers [] and the list finds '
      'only the new one: not a failed cleanup', (t) async {
    await pickFrontAndContinue(t, stored: false);
    expect(server.objects, {'$memberA/front.png'});
    expect(find.text('Continue (1/3)'), findsNothing);
    expect(reported, isEmpty,
        reason: 'the photo just stored is not an earlier copy');
    await close(t);
  });

  testWidgets(
      'the check itself fails: unknown is not "removed" — recorded as the '
      'cleanup, the step moves on', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.listFails = true;
    await pickFrontAndContinue(t);
    expect(server.objects, {'$memberA/front.png'},
        reason: 'premise: the remove itself went through');
    expect(find.text('Continue (1/3)'), findsNothing);
    expect(origins(), ['intake.photos.cleanup.front'],
        reason: 'THE defect: an unchecked cleanup counted as done');
    await close(t);
  });

  testWidgets(
      'PIN: a failed replacement — the new photo\'s upload is refused — '
      'removes nothing and lists nothing; the original stays', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.uploadFails = true;
    await pickFrontAndContinue(t);
    expect(server.objects, {'$memberA/front.jpg'},
        reason: 'the original photo is never deleted on a failed replacement');
    expect(server.removals, isEmpty);
    expect(server.lists, isEmpty);
    expect(server.storageCalls, ['upload']);
    expect(origins(), ['intake.photos.upload.front'],
        reason: 'a failed upload, not a cleanup');
    await close(t);
  });

  testWidgets(
      'the member changes during the remove: the folder is not listed as the '
      'next member; the unchecked cleanup is recorded', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.keepOnRemove = true;
    final gate =
        server.holds['DELETE progress-photos:$memberA'] = Completer<void>();
    await pickFrontAndContinue(t, waitForUpload: false);
    await pumpUntil(t, () => server.removals.isNotEmpty,
        what: 'the remove to be sent');
    await t.runAsync(() => signInAs(memberB));
    gate.complete();
    await settle(t);
    expect(server.lists.where((l) => l.$1 != memberA), isEmpty,
        reason: 'nothing is asked as the next member');
    expect(server.lists, isEmpty,
        reason: 'nor as A, who is gone: their folder looks empty to B');
    expect(origins(), contains('intake.photos.cleanup.front'),
        reason: 'THE defect: the unchecked cleanup was not recorded');
    await close(t);
    await t.runAsync(() => signInAs(memberA));
  });
}
