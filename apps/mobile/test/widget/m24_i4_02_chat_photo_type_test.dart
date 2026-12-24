import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/messaging/data/messaging_service.dart';
import 'package:circle_fitness/features/messaging/domain/messaging_provider.dart';
import 'package:circle_fitness/features/messaging/presentation/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// Mission 24 · Item 4 · PS-I4-02 (REVIEW_I4_PAGINATION_STORAGE I4-02): the
// chat photo send still took its extension from `picked.path.split('.')`
// and its type as `image/$ext` -- the rule M17 CN-7 retired in the progress
// gallery.
//
//  * On web `XFile.path` is a `blob:` URL: the "extension" became the end of
//    the URL, `ChatMediaPath.build` refused it (not alphanumeric) and EVERY web
//    photo send failed with "Couldn't send your photo". Here: a picked file
//    whose path ends in something that is not an extension (no `.` in the
//    name, a `.` earlier in the path), as a `blob:` path does.
//  * On mobile a .jpg went up as `image/jpg`, which is not a MIME type.
// It now uses the gallery's own rule (the file's name, then its type, else
// jpg) and MIME map, shared from `photo_file_type.dart`.
//
// MOCKED: a fake PostgREST/Storage server (support/row_checking_postgrest.dart
// for the message row; storage answered here, the upload's part type read as
// storage_client sends it); image_picker answered at its platform channel
// with files named here; the thread opened by a fake MessagingService (the
// real `sendMessage`).
// HOW TO SEE IT FAIL: chat_screen.dart from cplus-run/mission24/impl/I4_X2/
// before/ (logs/I4-02_before.log).

const _uid = '00000000-0000-4000-8000-0000000c4402';
const _conv = 'conv-i402';

class _Upload {
  _Upload(this.path, this.contentType);
  final String path;
  final String? contentType;
}

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  final uploads = <_Upload>[];

  @override
  void reset() {
    super.reset();
    uploads.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (!path.startsWith('/storage/v1/')) return super.send(request);
    const object = '/storage/v1/object/chat-media/';
    if (request.method == 'POST' && path.startsWith(object)) {
      // storage_client sends the file as a multipart part with its type.
      uploads.add(_Upload(
          Uri.decodeFull(path.substring(object.length)),
          request is http.MultipartRequest
              ? request.files.single.contentType.mimeType
              : null));
      return _json({'Key': 'k'}, request);
    }
    return _json([], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

/// The real `sendMessage`; only opening the thread is answered here.
class _Thread extends MessagingService {
  final _stream = StreamController<List<Map<String, dynamic>>>();

  @override
  Future<String?> getOrCreateClientCoachConversation() async => _conv;
  @override
  Future<List<Map<String, dynamic>>> getMessages(String id) async => const [];
  @override
  Future<void> markAsRead(String id) async {}
  @override
  Stream<List<Map<String, dynamic>>> messagesStream(String id) =>
      _stream.stream;
  void dispose() => unawaited(_stream.close());
}

bool _isMessageInsert(String line) => line.startsWith('POST /rest/v1/messages');

void main() {
  late _Server server;
  late Directory tmp;
  final reported = <AppFailure>[];

  /// image_picker's answer: this path.
  String? picked;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tmp = Directory.systemTemp.createTempSync('m24i402_');
    server = _Server();
    await initSignedInSupabase(server);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'),
            (call) async => picked);
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  setUp(() async {
    await signInAs(_uid);
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// A readable 1x1 PNG at [relative] under the temporary folder.
  String file(String relative) {
    final f = File('${tmp.path}/$relative')
      ..createSync(recursive: true)
      ..writeAsBytesSync(base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhf'
          'DwAChwGA60e6kgAAAABJRU5ErkJggg=='));
    return f.path;
  }

  /// Opens the thread, attaches [path] and waits for the send to finish; the
  /// one upload, if one was sent.
  Future<_Upload?> send(WidgetTester t, String path) async {
    picked = path;
    final svc = _Thread();
    addTearDown(svc.dispose);
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [messagingServiceProvider.overrideWithValue(svc)],
      child: const MaterialApp(home: ChatScreen()),
    ));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    await t.tap(find.byIcon(Icons.image_outlined));
    await pumpUntil(
        t,
        () =>
            server.writes.any(_isMessageInsert) ||
            find.byType(SnackBar).evaluate().isNotEmpty,
        what: 'the photo send outcome');
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(server.uploads.length, lessThanOrEqualTo(1));
    return server.uploads.isEmpty ? null : server.uploads.single;
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 7));
  }

  final stored = RegExp('^messages/$_conv/$_uid/\\d+\\.');

  testWidgets('a .jpg goes up as image/jpeg, not image/jpg', (t) async {
    final up = (await send(t, file('IMG_0001.jpg')))!;
    expect(up.contentType, 'image/jpeg',
        reason: 'THE defect: image/jpg is not a MIME type');
    expect(up.path, matches(RegExp('${stored.pattern}jpg\$')));
    expect(server.writes.where(_isMessageInsert).single, contains(up.path));
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets(
      'a picked path that ends in no extension (as a web blob: URL does) is '
      'sent, and the path is not put into the stored name', (t) async {
    final up = await send(t, file('blob.http/0d3f9a2c'));
    expect(up, isNotNull,
        reason: 'THE defect: the end of the path became the "extension", '
            'ChatMediaPath refused it and the photo was never sent');
    expect(up!.path, matches(RegExp('${stored.pattern}jpg\$')),
        reason: 'the name, then the type, else jpg');
    expect(up.contentType, 'image/jpeg');
    expect(server.writes.where(_isMessageInsert).single, contains(up.path),
        reason: 'one message row naming the stored object');
    expect(find.byType(SnackBar), findsNothing);
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('control: a .png is stored as .png, image/png', (t) async {
    final up = (await send(t, file('shot.png')))!;
    expect(up.path, matches(RegExp('${stored.pattern}png\$')));
    expect(up.contentType, 'image/png');
    expect(reported, isEmpty);
    await close(t);
  });

  testWidgets('control: a .HEIC is stored as .heic, image/heic', (t) async {
    final up = (await send(t, file('IMG_0002.HEIC')))!;
    expect(up.path, matches(RegExp('${stored.pattern}heic\$')));
    expect(up.contentType, 'image/heic');
    await close(t);
  });
}
