import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_video_response_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 26 · FOLLOW2 · M26-W3R-F1 (REVIEW_W3 F1, P2), Coach Video Response:
// the object key was built from the raw end of the picked file's name, and
// storage_client sends the key through `Uri.parse`, which turns `\` into `/`,
// decodes `%2e`, removes the dot segments and cuts at `#` / `?`. So a name
// could put the upload (an upsert) into another folder, or store under one
// name and record another.
//
// The end of the name is now kept only when it is a plain segment
// (`isUrlStableSegment`: letters, digits, `-`, `_`), as every ordinary name
// keeps it; anything else goes up as mp4, the key a name with no extension
// has always had. No kind of file is refused; the content type is unchanged.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart);
// image_picker answered at its platform channel with a real temporary file.
// HOW TO SEE IT FAIL: coach_video_response_screen.dart from
// cplus-run/mission26/impl/FOLLOW2/before/ (logs/W3RF1_before.log).

const _uid = '00000000-0000-4000-8000-0000000f0201';
const _client = 'client-1';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Each coach-media upload: the object path the request went to, and the
  /// content type of the file part.
  final uploads = <(String, String)>[];

  @override
  void reset() {
    super.reset();
    uploads.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    const prefix = '/storage/v1/object/';
    if (path.startsWith(prefix) && request is http.MultipartRequest) {
      uploads.add((
        Uri.decodeComponent(path.substring(prefix.length)),
        request.files.single.contentType.mimeType,
      ));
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

/// Names whose end a URL parse would not leave as it is.
const _moved = {
  'climbs into another coach\'s folder':
      r'clip.mp4\%2e%2e\%2e%2e\%2e%2e\other-coach\other-client\1',
  'a backslash makes another folder': r'clip.mp4\x',
  'a # cuts the key': 'clip.mp4#x',
  'a ? cuts the key': 'clip.mp4?x=1',
  'percent escapes are decoded': 'clip.%6D%6F%76',
};

/// Ordinary names: (name, the key's end, the content type), as before.
const _kept = [
  ('a.mp4', 'mp4', 'video/mp4'),
  ('a.MOV', 'mov', 'video/quicktime'),
  ('a.webm', 'webm', 'video/webm'),
  ('a.m4v', 'm4v', 'video/mp4'),
  ('a.my_mov', 'my_mov', 'video/mp4'),
  ('a.x-msvideo', 'x-msvideo', 'video/mp4'),
  ('a.-', '-', 'video/mp4'),
  ('a._', '_', 'video/mp4'),
  ('no-extension', 'mp4', 'video/mp4'),
  ('trailing.', '', 'video/mp4'),
];

/// M27 · B5 · D-24 (REVIEW_FOLLOW2 F4): ordinary names whose end (after the
/// last dot) holds a space, a bracket, `+`, `~` or a non-ASCII letter. That
/// end is not plain, so the video goes up as mp4 (FOLLOW2 changed the key;
/// the content type is the one sent before). Pinned as it is now, not as a
/// decision about which kinds are allowed.
const _endNotPlain = [
  'Session 1.2 squat',
  'clip.mov (1)',
  'clip.mp4 ',
  'clip.[1]',
  'clip.mov+1',
  'clip.mov~',
  'clip.móv',
  'clip.ñ',
];

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late Directory tmp;
  late String picked;
  const channel = MethodChannel('plugins.flutter.io/image_picker');

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
    tmp = Directory.systemTemp.createTempSync('m26_follow2_video');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => picked);
  });
  tearDownAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    tmp.deleteSync(recursive: true);
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// Picks a video named [name] and sends it: the one upload made.
  Future<(String, String)> send(WidgetTester t, String name) async {
    picked = (File('${tmp.path}/$name')..writeAsBytesSync([0, 0, 0, 1])).path;
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2600);
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(
        home: CoachVideoResponseScreen(
            clientId: _client, clientName: 'Alma Stone')));
    await t.pumpAndSettle();
    await t.tap(find.text('From Gallery'));
    await pumpUntil(t, () => find.text(name).evaluate().isNotEmpty,
        what: 'the video is picked', step: const Duration(milliseconds: 50));
    await t.ensureVisible(find.text('Send to Client'));
    await t.tap(find.text('Send to Client'));
    await pumpUntil(t, () => server.responses.isNotEmpty,
        what: 'the response row', step: const Duration(milliseconds: 50));
    await t.pumpAndSettle();
    expect(reported, isEmpty, reason: 'premise: sent');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
    return server.uploads.single;
  }

  /// The key's end for a name that goes up as [end]: `<ms>.<end>`, directly
  /// in this coach's folder for this client.
  Matcher keyEnding(String end) => matches(RegExp(
      '^coach-media/coach-videos/$_uid/$_client/\\d+\\.${RegExp.escape(end)}\$'));

  _moved.forEach((what, name) {
    testWidgets('THE defect: $what', (t) async {
      final (path, type) = await send(t, name);
      expect(path, keyEnding('mp4'),
          reason: 'THE defect: the picked name moved or cut the object key');
      expect('coach-media/${server.responses.single}', path,
          reason: 'THE defect: the row names another object than the one '
              'uploaded');
      expect(type, 'video/mp4');
    });
  });

  for (final (name, end, type) in _kept) {
    testWidgets('control: $name keeps .$end, $type', (t) async {
      final (path, sent) = await send(t, name);
      expect(path, keyEnding(end), reason: 'as before');
      expect('coach-media/${server.responses.single}', path);
      expect(sent, type, reason: 'as before');
    });
  }

  for (final name in _endNotPlain) {
    testWidgets('pinned (M27 · B5 · D-24): "$name" goes up as .mp4, video/mp4',
        (t) async {
      final (path, sent) = await send(t, name);
      expect(path, keyEnding('mp4'));
      expect('coach-media/${server.responses.single}', path);
      expect(sent, 'video/mp4', reason: 'the type sent before FOLLOW2 too');
    });
  }
}
