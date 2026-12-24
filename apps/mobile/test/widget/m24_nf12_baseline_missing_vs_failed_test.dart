import 'dart:convert';

import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/progress/presentation/progress_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/member_switch_server.dart';

// Mission 24 · M23-NF-12 (review R2-6) · Body Progress → Photos tells a
// baseline photo that is NOT THERE ("Add") from one it could not open (the
// failure banner, "Couldn't open"). The batch sign answers each path on its
// own, and its per-path answer carries only a message. The screen called a
// path "missing" when that message merely CONTAINED "does not exist", so any
// other per-path message with those words hid a failure as "no photo yet".
// It now matches storage-api's exact text, defined once
// (core/data/storage_object_missing.dart) and imported by the fakes.
//
// The six answers the brief names: a missing object, the whole request
// refused (a signing failure, 500), no connection, a permission refusal
// (403), an unexpected answer (200, not a list), and a per-path message other
// than the missing one.
//
// MOCKED: MemberSwitchServer, plus an inline override for answers it does not
// give (a 403, a non-list 200, other per-path messages).
// HOW TO SEE IT FAIL: progress_screen.dart from before M24
// (mission24/impl/P/before/), with core/data/storage_object_missing.dart
// present: the "other message" test shows "Add" for the front.

const _sign = '/storage/v1/object/sign/progress-photos';

/// MemberSwitchServer, but the batch sign can be answered with [batch]
/// (status, body for the asked paths) instead.
class _Server extends MemberSwitchServer {
  (int, Object?) Function(List<String> paths)? batch;

  @override
  void reset() {
    super.reset();
    batch = null;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = batch;
    if (answer != null &&
        request.method == 'POST' &&
        request.url.path == _sign &&
        request is http.Request) {
      final paths =
          ((jsonDecode(request.body) as Map)['paths'] as List).cast<String>();
      final (status, body) = answer(paths);
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(body))), status,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
  });

  setUp(() async {
    server.reset();
    await signInAs(memberA);
    reported.clear();
    setFailureSink(reported.add);
    server.rows.addAll({
      'user_profiles': {
        memberA: [
          {'weight_kg': 80.0, 'weight_goal_kg': 75.0}
        ],
      },
      'weight_logs': {memberA: []},
      'body_measurements': {memberA: []},
    });
  });
  tearDown(resetFailureSink);

  Iterable<String> origins() => reported.map((f) => f.origin);

  Future<void> settle(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> openPhotos(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 2600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: ProgressScreen())));
    await settle(t);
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
    await settle(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 12));
  }

  int signRequests() =>
      server.seen.where((r) => r.target == 'sign/progress-photos').length;

  /// Every side could not be opened: said once, recorded once, no "Add".
  void expectAllFailed(WidgetTester t, String why) {
    expect(origins(), ['ProgressScreen.openPhoto'],
        reason: '$why: recorded once');
    expect(find.text("Couldn't load some of your photos"), findsOneWidget,
        reason: '$why: said');
    expect(find.text("Couldn't open"), findsNWidgets(3),
        reason: '$why: unknown is not "no photo"');
    expect(find.text('Add'), findsNothing,
        reason: '$why: a failure is not "no photo yet"');
    expect(find.textContaining('SECRET'), findsNothing,
        reason: 'no server text is shown');
  }

  testWidgets('a missing object is no photo there: "Add", nothing said',
      (t) async {
    // The default server: nothing is stored, so every path gets storage-api's
    // missing answer.
    await openPhotos(t);
    expect(signRequests(), 1, reason: 'premise: one batch request');
    expect(find.text('Add'), findsNWidgets(3));
    expect(find.text("Couldn't load some of your photos"), findsNothing);
    expect(find.text("Couldn't open"), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('the whole request refused (a signing failure, 500)', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.fails.add('POST sign/progress-photos:$memberA');
    await openPhotos(t);
    expectAllFailed(t, 'a 500');
    await close(t);
  });

  testWidgets('no connection for the request', (t) async {
    server.objects.add('$memberA/front.jpg');
    server.offline.add('POST sign/progress-photos:$memberA');
    await openPhotos(t);
    expectAllFailed(t, 'offline');
    await close(t);
  });

  testWidgets('a permission refusal of the request (403)', (t) async {
    server.batch = (_) => (
          403,
          {
            'statusCode': '403',
            'error': 'Unauthorized',
            'message': 'refused SECRET'
          }
        );
    await openPhotos(t);
    expect(signRequests(), 0, reason: 'premise: answered by the override');
    expectAllFailed(t, 'a 403');
    await close(t);
  });

  testWidgets('an unexpected answer (200, not one entry per path)', (t) async {
    server.batch = (_) => (200, {'unexpected': 'SECRET'});
    await openPhotos(t);
    expectAllFailed(t, 'a non-list answer');
    await close(t);
  });

  testWidgets(
      'a per-path message other than the missing one is a failure, not '
      '"no photo yet"', (t) async {
    final handle = t.ensureSemantics();
    server.batch = (paths) => (
          200,
          [
            for (final p in paths)
              if (p.startsWith('$memberA/front.'))
                // Not storage-api's missing answer, although it says
                // "does not exist".
                {
                  'path': p,
                  'signedURL': null,
                  'error': 'Tier does not exist for this object SECRET'
                }
              else if (p.startsWith('$memberA/side.'))
                // Neither a URL nor an error: the client calls it
                // "Unknown error".
                {'path': p, 'signedURL': null, 'error': null}
              else
                {
                  'path': p,
                  'signedURL': null,
                  'error': storageObjectMissingError
                },
          ]
        );
    await openPhotos(t);
    expect(find.bySemanticsLabel("Front photo, couldn't open"), findsOneWidget,
        reason: 'THE defect: "does not exist" anywhere in the message was '
            'read as "no photo there"');
    expect(find.bySemanticsLabel("Side photo, couldn't open"), findsOneWidget);
    expect(find.text('Add'), findsOneWidget, reason: 'only the back is absent');
    expect(find.text("Couldn't load some of your photos"), findsOneWidget);
    expect(origins(), ['ProgressScreen.openPhoto'],
        reason: 'per-path failures: recorded once per load');
    expect(find.textContaining('SECRET'), findsNothing);
    handle.dispose();
    await close(t);
  });
}
