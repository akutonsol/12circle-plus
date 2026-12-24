import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_video_response_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 25 · W4 · PS-I4-15 (REVIEW_I4_PAGINATION_STORAGE I4-15), decision-
// free part: Coach Video Response. The video is uploaded first, then the
// `coach_video_responses` row is written. When that write failed ("Couldn't
// send your response"), the video stayed in storage with no row, and sending
// again uploaded the SAME video a second time, under a new name: one more
// object about a named client in coach-media per retry.
//
// Now the upload that succeeded is kept with the video it was made from, for
// this coach, and Send again reuses its path instead of uploading again. It is
// let go when the response is sent, when the video is removed or another is
// chosen, or when the account changes. Nothing new is said or drawn.
//
// Not here (owner / external): removing the object a failed send leaves
// behind is remote deletion (as OD-M18-122 and the X2b rule), and so is the
// bucket being public (SEC proposal).
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart);
// image_picker answered at its platform channel with a real temporary file.
// HOW TO SEE IT FAIL: coach_video_response_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/PS-I4-15_before.log).

const _uid = '00000000-0000-4000-8000-0000000a4515';
const _client = 'Alexandria Montgomery';
const _generic =
    'try again in a moment. If it keeps happening, contact support.';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Each coach-media upload's object path.
  final uploads = <String>[];

  @override
  void reset() {
    super.reset();
    uploads.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = Uri.decodeComponent(request.url.path);
    const prefix = '/storage/v1/object/coach-media/';
    if (path.startsWith(prefix) && request is http.MultipartRequest) {
      uploads.add(path.substring(prefix.length));
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'Key': 'k'}))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }

  /// The `video_url` of each response row written.
  List<Object?> get responses => [
        for (final w in writes)
          if (w.contains('/rest/v1/coach_video_responses'))
            (jsonDecode(w.substring(w.indexOf(' {') + 1)) as Map)['video_url']
      ];
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late Directory tmp;
  late List<String> files;
  var picks = 0;
  const channel = MethodChannel('plugins.flutter.io/image_picker');

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
    tmp = Directory.systemTemp.createTempSync('m25_w4_ps15');
    files = [
      for (final n in ['weekly-review.mp4', 'second-take.mov'])
        (File('${tmp.path}/$n')..writeAsBytesSync([0, 0, 0, 1])).path
    ];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            channel, (call) async => files[picks++ % files.length]);
  });
  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    tmp.deleteSync(recursive: true);
  });

  setUp(() {
    server.reset();
    picks = 0;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> show(WidgetTester t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(390, 2000);
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(
        home: CoachVideoResponseScreen(
            clientId: 'client-1', clientName: _client)));
    await t.pumpAndSettle();
  }

  /// Taps [text], then lets it finish: reading the picked file is real I/O,
  /// which only runs outside the test's fake clock.
  Future<void> tap(WidgetTester t, String text) async {
    await t.tap(find.text(text));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.pumpAndSettle();
  }

  /// The response row's write is refused once.
  void refuseResponseOnce() {
    server
      ..mode = WriteMode.serverError
      ..modeAppliesTo = (w) => w.contains('/rest/v1/coach_video_responses');
  }

  void acceptAll() {
    server
      ..mode = WriteMode.oneRow
      ..modeAppliesTo = null;
  }

  testWidgets(
      'the response row failed: Send again reuses the uploaded video, and '
      'the row names that one object', (t) async {
    await show(t);
    await tap(t, 'From Gallery');
    expect(find.text('weekly-review.mp4'), findsOneWidget, reason: 'premise');
    refuseResponseOnce();
    await tap(t, 'Send to Client');
    expect(find.text("Couldn't send your response — $_generic"), findsOneWidget,
        reason: 'premise: the row was refused');
    expect(server.uploads, hasLength(1), reason: 'premise: uploaded once');
    expect(server.uploads.single,
        matches(RegExp(r'^coach-videos/' + _uid + r'/client-1/\d+\.mp4$')));

    acceptAll();
    await tap(t, 'Send to Client');
    expect(server.uploads, hasLength(1),
        reason: 'THE defect: sending again uploaded the same video a second '
            'time, and the first object stayed with no row: '
            '${server.uploads}');
    expect(server.responses, [server.uploads.first, server.uploads.first],
        reason: 'both attempts name the one object');
    expect(reported.where((f) => f.origin == 'CoachVideoResponseScreen._send'),
        hasLength(1),
        reason: 'only the first attempt failed (its notice may still be up)');
  });

  testWidgets('control: another video chosen after a failed send is uploaded',
      (t) async {
    await show(t);
    await tap(t, 'From Gallery');
    refuseResponseOnce();
    await tap(t, 'Send to Client');
    expect(server.uploads, hasLength(1), reason: 'premise');
    await tap(t, 'Remove');
    await tap(t, 'From Gallery');
    expect(find.text('second-take.mov'), findsOneWidget, reason: 'premise');
    acceptAll();
    await tap(t, 'Send to Client');
    expect(server.uploads, hasLength(2));
    expect(server.uploads.last, endsWith('.mov'));
    expect(server.responses.last, server.uploads.last);
  });

  testWidgets(
      'control: the same file removed and chosen again is a new choice — '
      'uploaded again', (t) async {
    files = [files.first];
    addTearDown(() => files = [
          for (final n in ['weekly-review.mp4', 'second-take.mov'])
            '${tmp.path}/$n'
        ]);
    await show(t);
    await tap(t, 'From Gallery');
    refuseResponseOnce();
    await tap(t, 'Send to Client');
    await tap(t, 'Remove');
    await tap(t, 'From Gallery');
    acceptAll();
    await tap(t, 'Send to Client');
    expect(server.uploads, hasLength(2));
  });

  testWidgets(
      'positive control: a send that works uploads once and names '
      'that object', (t) async {
    await show(t);
    await tap(t, 'From Gallery');
    await tap(t, 'Send to Client');
    expect(server.uploads, hasLength(1), reason: 'premise: sent');
    expect(server.responses, [server.uploads.single]);
    expect(reported, isEmpty);
  });
}
