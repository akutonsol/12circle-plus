import 'dart:convert';
import 'dart:typed_data';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 25 · W4 · PS-I4-17 (REVIEW_I4_PAGINATION_STORAGE I4-17), exercise
// media part: the service sent an exercise's image as `image/<ext>` and its
// video as `video/<ext>`, from the picked file's name: a .jpg went up as
// `image/jpg`, a .mov as `video/mov` and a .m4v as `video/m4v`, none of which
// is a MIME type (QuickTime is `video/quicktime`).
//
// Now an image goes up as its real type (`photoMimeOf`, the shared photo
// rule; the screen picks the extension with `pickedPhotoExt`), and a video as
// one of the four kinds the app already sends from the coach's video response
// (mp4, mov, webm) plus m4v, each under its real type; any other extension
// goes up as mp4. Nothing new is said or drawn.
//
// MOCKED: the real service against a fake storage (as
// exercise_media_upload_path_test). HOW TO SEE IT FAIL:
// custom_exercise_service.dart from cplus-run/mission25/impl/W4/before/
// (logs/PS-I4-17_exercise_before.log).

const _id = '0b5e0000-0000-0000-0000-0000000004a7';

final _requests = <http.MultipartRequest>[];

class _FakeHttp extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is http.MultipartRequest) _requests.add(request);
    return http.StreamedResponse(
      Stream.value(utf8.encode('{"Key":"exercise-media/x","Id":"1"}')),
      200,
      request: request,
      headers: {'content-type': 'application/json'},
    );
  }
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

/// The uploaded object's name, and the file part's content type.
(String, String) _sent() {
  final r = _requests.single;
  final p = Uri.decodeComponent(r.url.path);
  const marker = '/object/exercise-media/';
  return (
    p.substring(p.indexOf(marker) + marker.length),
    r.files.single.contentType.mimeType
  );
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _FakeHttp(),
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });
  setUp(_requests.clear);

  group('image', () {
    for (final (ext, type) in [
      ('jpg', 'image/jpeg'),
      ('jpeg', 'image/jpeg'),
      ('png', 'image/png'),
      ('webp', 'image/webp'),
      ('heic', 'image/heic'),
    ]) {
      test('.$ext goes up as $type', () async {
        final svc = CustomExerciseService();
        final url = await svc.uploadImage(Uint8List.fromList([1]), ext, _id);
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, sent) = _sent();
        expect(name, endsWith('.$ext'), reason: 'premise');
        expect(sent, type,
            reason: ext == 'jpg' ? 'THE defect: image/jpg is no type' : null);
      });
    }

    // M25 · W45b · A1 (REVIEW_W4 F1): a GIF keeps BASE's label, `.gif` and
    // `image/gif`, pending the owner's PS-X2-F3 (does the photo allow-list,
    // which relabels a GIF as jpg in the chat, apply here too?). A status-quo
    // control, not a correction.
    test('status quo pending PS-X2-F3: .gif goes up as image/gif', () async {
      final svc = CustomExerciseService();
      final url = await svc.uploadImage(Uint8List.fromList([1]), 'gif', _id);
      expect(url, isNotNull, reason: 'premise: uploaded');
      final (name, sent) = _sent();
      expect(name, endsWith('.gif'), reason: 'premise');
      expect(sent, 'image/gif',
          reason: 'BASE sent image/gif; W4 relabelled it image/jpeg');
    });
  });

  group('video', () {
    for (final (ext, file, type) in [
      ('mp4', 'mp4', 'video/mp4'),
      ('mov', 'mov', 'video/quicktime'),
      ('m4v', 'm4v', 'video/x-m4v'),
      ('webm', 'webm', 'video/webm'),
      // M25 · FIX6 · M25-FIN-01: avi moved to the status-quo group below
      // (lead-ordered: the start's `.avi` / `video/avi` is restored pending
      // PS-X2-F3). A name whose end is not a plain extension keeps the mp4
      // default: the start put `mp42` in the key and sent `video/mp4#2`.
      ('mp4#2', 'mp4', 'video/mp4'),
      ('', 'mp4', 'video/mp4'),
    ]) {
      test('"$ext" goes up as .$file, $type', () async {
        final svc = CustomExerciseService();
        final url = await svc.uploadVideo(
            Uint8List.fromList([1]), ext, _id, 'Tutorial');
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, sent) = _sent();
        expect(name, startsWith('exercises/$_id/video_tutorial-'),
            reason: 'premise');
        expect(name, endsWith('.$file'));
        // M25 · W45b · A2 (REVIEW_W4 F2): only mov and m4v are THE defect.
        // avi (and no extension) are controls of the mp4 default the triage
        // prescribed, not a correction: AVI is video/x-msvideo, so its new
        // label is a mislabel too (with the allow-list question, PS-X2-F3).
        expect(sent, type,
            reason: ext == 'mov' || ext == 'm4v'
                ? 'THE defect: video/$ext is no type'
                : 'control: the mp4 default (not a correction for $ext)');
        expect(url, endsWith('/exercise-media/$name'));
      });
    }
  });

  // M25 · FIX6 · M25-FIN-01 (REVIEW_FINAL_COMBINED; REVIEW_W4 F1/F2): which
  // kinds an exercise image or video may be is the owner's allow-list
  // question, PS-X2-F3. Until it is decided, a plain extension outside the
  // known kinds goes up as the M25 start sent it: its own extension in the
  // key and `image/<ext>` / `video/<ext>` (start copy:
  // impl/S1/before/lib/features/exercise_database/data/
  // custom_exercise_service.dart, sha c9937824…). W4 sent these as jpg /
  // image/jpeg and mp4 / video/mp4. Status-quo controls, not corrections.
  group('status quo pending PS-X2-F3 (FIX6 · M25-FIN-01)', () {
    // M26 · W3 · M25-FIN-01 residual (REVIEW_FIX6 F2): an extension with
    // `-` or `_` (x-png, my_kind) is plain too, as the start kept it.
    for (final ext in [
      'bmp',
      'avif',
      'heif',
      'gif',
      'tiff',
      'x-png',
      'my_kind'
    ]) {
      test('image ".$ext" goes up as .$ext, image/$ext', () async {
        final svc = CustomExerciseService();
        final url = await svc.uploadImage(Uint8List.fromList([1]), ext, _id);
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, sent) = _sent();
        expect(name, endsWith('.$ext'), reason: 'premise');
        expect(sent, 'image/$ext',
            reason: 'the start sent image/$ext; W4 relabelled it image/jpeg');
      });
    }

    // M26 · W3 · M25-FIN-01 residual (REVIEW_FIX6 F2): my_mov and x-msvideo
    // too, as the start kept them.
    for (final ext in ['avi', 'mkv', '3gp', 'my_mov', 'x-msvideo']) {
      test('video "$ext" goes up as .$ext, video/$ext', () async {
        final svc = CustomExerciseService();
        final url = await svc.uploadVideo(
            Uint8List.fromList([1]), ext, _id, 'Tutorial');
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, sent) = _sent();
        expect(name, startsWith('exercises/$_id/video_tutorial-'),
            reason: 'premise');
        expect(name, endsWith('.$ext'),
            reason: 'the start kept .$ext in the key; W4 stored it as .mp4');
        expect(sent, 'video/$ext',
            reason: 'the start sent video/$ext; W4 relabelled it video/mp4');
        expect(url, endsWith('/exercise-media/$name'));
      });
    }

    // M26 · W5 · REVIEW_W3 F4: a `-` or `_` alone (REVIEW_W3 F5's table):
    // the key's extension is cleaned to .bin and the type keeps it, as the
    // start did, so a start swap covers these rows too.
    for (final ext in ['-', '_']) {
      test('image ".$ext" goes up as .bin, image/$ext', () async {
        final svc = CustomExerciseService();
        final url = await svc.uploadImage(Uint8List.fromList([1]), ext, _id);
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, sent) = _sent();
        expect(name, endsWith('.bin'));
        expect(sent, 'image/$ext');
      });

      test('video "$ext" goes up as .bin, video/$ext', () async {
        final svc = CustomExerciseService();
        final url = await svc.uploadVideo(
            Uint8List.fromList([1]), ext, _id, 'Tutorial');
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, sent) = _sent();
        expect(name, startsWith('exercises/$_id/video_tutorial-'),
            reason: 'premise');
        expect(name, endsWith('.bin'));
        expect(sent, 'video/$ext');
        expect(url, endsWith('/exercise-media/$name'));
      });
    }
  });
}
