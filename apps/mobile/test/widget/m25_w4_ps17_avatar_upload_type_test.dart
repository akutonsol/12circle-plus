import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';

// Mission 25 · W4 · PS-I4-17 (REVIEW_I4_PAGINATION_STORAGE I4-17), avatar
// part: Personal Info's photo went up under the extension of the picked
// file's name, unchecked, and as `image/<that extension>`:
// - a .jpg went up as `image/jpg`, which is not a MIME type;
// - a name like `a.jpg#2` gave the object key `avatar-<ms>.jpg#2`, and the
//   stored public URL was cut at the `#`.
//
// Now it uses the shared rule of the progress gallery and the chat
// (`pickedPhotoExt` / `photoMimeOf`, M17 CN-7 and M24 PS-I4-02): the name's
// extension when it is a known photo type, else the picked type, else jpg,
// and that type's real MIME type. Nothing new is said or drawn.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart);
// image_picker answered at its platform channel with a real temporary file.
// HOW TO SEE IT FAIL: personal_info_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/PS-I4-17_avatar_before.log).

const _uid = '00000000-0000-4000-8000-0000000a4517';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);

  /// Each storage upload: its object path and the file part's content type.
  final uploads = <(String, String)>[];

  @override
  void reset() {
    super.reset();
    uploads.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = Uri.decodeComponent(request.url.path);
    if (path.startsWith('/storage/v1/object/avatars/') &&
        request is http.MultipartRequest) {
      uploads.add((
        path.substring('/storage/v1/object/avatars/'.length),
        request.files.single.contentType.mimeType
      ));
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'Key': 'k'}))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];
  late Directory tmp;
  late String picked;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
    tmp = Directory.systemTemp.createTempSync('m25_w4_ps17_avatar');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'),
            (call) async => picked);
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  /// A readable file picked under [name].
  void pick(String name) {
    final f = File('${tmp.path}/$name')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);
    picked = f.path;
  }

  /// The avatar URL the profile was pointed at.
  String linked() {
    final w = server.writes.singleWhere((w) => w.contains('/user_profiles'));
    final body = jsonDecode(w.substring(w.indexOf('{'))) as Map;
    return body['avatar_url'] as String;
  }

  Future<(String, String)> upload(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(600, 3200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider.overrideWith((ref) async => {
              'id': _uid,
              'first_name': 'Ana',
              'last_name': 'Lee',
              'role': 'client',
              'avatar_url': 'https://cdn.example/old.jpg',
            }),
      ],
      child: const MaterialApp(home: PersonalInfoScreen()),
    ));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.camera_alt));
    await t.pump();
    await pumpUntil(
        t,
        () =>
            server.writes.any((w) => w.contains('/rest/v1/user_profiles')) ||
            reported.isNotEmpty,
        what: 'the photo stored and linked');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
    expect(reported, isEmpty, reason: 'premise: stored and linked');
    return server.uploads.single;
  }

  testWidgets('a .jpg goes up as image/jpeg', (t) async {
    pick('beach.jpg');
    final (path, type) = await upload(t);
    expect(path, matches(RegExp(r'^' + _uid + r'/avatar-\d+\.jpg$')),
        reason: 'premise');
    expect(linked(), contains('/avatars/$path?t='), reason: 'premise');
    expect(type, 'image/jpeg', reason: 'THE defect: image/jpg is no type');
  });

  testWidgets('a name like a.JPG#2: the key ends .jpg, as image/jpeg',
      (t) async {
    pick('a.JPG#2');
    final (path, type) = await upload(t);
    expect(path, matches(RegExp(r'^' + _uid + r'/avatar-\d+\.jpg$')));
    expect(linked(),
        matches(RegExp(r'/avatars/' + _uid + r'/avatar-\d+\.jpg\?t=\d+$')),
        reason: 'THE defect: the unchecked extension went into the key, and '
            'the stored URL was cut at the #: ${linked()}');
    expect(type, 'image/jpeg');
  });

  testWidgets('control: a .png keeps png, as image/png', (t) async {
    pick('shot.PNG');
    final (path, type) = await upload(t);
    expect(path, matches(RegExp(r'^' + _uid + r'/avatar-\d+\.png$')));
    expect(type, 'image/png');
  });

  // M25 · W45b · A1 (REVIEW_W4 F1): a GIF keeps BASE's label, `.gif` and
  // `image/gif`, pending the owner's PS-X2-F3 (does the photo allow-list,
  // which relabels a GIF as jpg in the chat, apply to the avatar too?). A
  // status-quo control, not a correction.
  testWidgets('status quo pending PS-X2-F3: a .GIF goes up as .gif, image/gif',
      (t) async {
    pick('loop.GIF');
    final (path, type) = await upload(t);
    expect(path, matches(RegExp(r'^' + _uid + r'/avatar-\d+\.gif$')),
        reason: 'BASE stored .gif; W4 stored the GIF as .jpg');
    expect(linked(), contains('/avatars/$path?t='), reason: 'premise');
    expect(type, 'image/gif',
        reason: 'BASE sent image/gif; W4 relabelled it image/jpeg');
  });

  // M25 · FIX6 · M25-FIN-01 (REVIEW_FINAL_COMBINED; REVIEW_W4 F1): which
  // kinds an avatar may be is the owner's allow-list question, PS-X2-F3. A
  // plain extension outside the known photo kinds goes up as the M25 start
  // sent it, its own extension and `image/<ext>` (start copy:
  // impl/W4/before/lib/features/profile/presentation/personal_info_screen.dart,
  // sha 968faea7…); W4 sent each as .jpg / image/jpeg. Status-quo controls.
  for (final (name, ext) in [
    ('scan.BMP', 'bmp'),
    ('pic.avif', 'avif'),
    ('shot.HEIF', 'heif'),
    ('page.tiff', 'tiff'),
    // M26 · W3 · M25-FIN-01 residual (REVIEW_FIX6 F2): `-` and `_` too.
    ('a.x-png', 'x-png'),
    ('pic.My_Kind', 'my_kind'),
    // M26 · W5 · REVIEW_W3 F4: a `-` or `_` alone too (REVIEW_W3 F5's
    // table: `<uid>/avatar-<ms>.-`, `image/-`), so a start swap covers them.
    ('a.-', '-'),
    ('a._', '_'),
  ]) {
    testWidgets(
        'status quo pending PS-X2-F3: "$name" goes up as .$ext, image/$ext',
        (t) async {
      pick(name);
      final (path, type) = await upload(t);
      expect(path, matches(RegExp(r'^' + _uid + r'/avatar-\d+\.' + ext + r'$')),
          reason: 'the start stored .$ext; W4 stored it as .jpg');
      expect(linked(), contains('/avatars/$path?t='), reason: 'premise');
      expect(type, 'image/$ext',
          reason: 'the start sent image/$ext; W4 relabelled it image/jpeg');
    });
  }
}
