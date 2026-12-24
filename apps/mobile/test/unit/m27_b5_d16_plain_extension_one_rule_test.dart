import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:circle_fitness/core/utils/photo_file_type.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 27 · B5 · D-16 (REVIEW_W3 F6): the "plain extension" rule (letters,
// digits, `-`, `_` on the lower-cased end of a name) was spelled twice: as
// `_plainExt` in core/utils/photo_file_type.dart (avatar and exercise cover)
// and inline in `CustomExerciseService.uploadVideo` (exercise video). A later
// edit to one would not follow the other. It is now one definition
// (`isPlainExt`), used by both. Behaviour is unchanged: the existing tables
// (m26_w3_fin01_keeping_plain_matrix_test, m25_w4_ps17_exercise_media_types_
// test) pin each path; this file pins that the two paths agree on one table
// of name ends, and that lib holds the pattern once.
//
// MOCKED: the real service against a fake storage (as
// m25_w4_ps17_exercise_media_types_test); an XFile's name is the last segment
// of its path.
// HOW TO SEE IT FAIL: photo_file_type.dart and custom_exercise_service.dart
// from cplus-run/mission27/implementations/B5_coaching_sheet_misc/before/:
// "lib spells the plain-extension pattern once" fails (two spellings); the
// table passes there too (the refactor changes no behaviour).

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

/// The end of a picked name (after its last dot), and whether it is plain.
/// None is a known photo or video kind, so "kept" and "not kept" differ on
/// both paths.
const _ends = <(String, bool)>[
  ('avi', true),
  ('MKV', true),
  ('3gp', true),
  ('x2', true),
  ('x-msvideo', true),
  ('My_Mov', true),
  ('-', true),
  ('_', true),
  ('', false),
  ('a b', false),
  ('avi ', false),
  ('[1]', false),
  ('mov (1)', false),
  ('ñ', false),
  ('móv', false),
  ('x+y', false),
  ('x~y', false),
  ('x%2dy', false),
  ('x#y', false),
  ('x?y', false),
  ('x\\y', false),
];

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

  group('the photo and the video uploads agree on what is plain', () {
    for (final (end, plain) in _ends) {
      test('"a.$end": ${plain ? 'kept' : 'not kept'} by both', () async {
        final lower = end.toLowerCase();

        // The avatar / exercise cover: the extension and the type sent.
        final picked = XFile('${Directory.systemTemp.path}/a.$end');
        final photoKept = pickedPhotoExtKeepingPlain(picked) == lower;
        final photoTypeKept = photoMimeKeepingPlain(lower) == 'image/$lower';

        // The exercise video: the type sent (a plain end goes up as itself,
        // anything else as mp4 / video/mp4).
        final svc = CustomExerciseService();
        final url = await svc.uploadVideo(
            Uint8List.fromList([1]), end, _id, 'Tutorial');
        expect(url, isNotNull, reason: 'premise: uploaded');
        final (name, type) = _sent();
        final videoKept = type == 'video/$lower';

        expect(isPlainExt(lower), plain);
        expect(photoKept, plain, reason: 'the photo upload');
        expect(photoTypeKept, plain, reason: 'the photo type');
        expect(videoKept, plain, reason: 'the video upload');
        if (!plain) {
          expect(name, endsWith('.mp4'));
          expect(type, 'video/mp4');
        }
      });
    }
  });

  test('isPlainExt takes a lower-cased end only (as both callers pass it)', () {
    expect(isPlainExt('mkv'), isTrue);
    expect(isPlainExt('MKV'), isFalse);
    expect(isPlainExt(''), isFalse);
  });

  test('lib spells the plain-extension pattern once', () {
    const pattern = r'[a-z0-9_-]+$';
    final at = <String>[];
    for (final f in Directory('lib').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final n = pattern.allMatches(f.readAsStringSync()).length;
      for (var i = 0; i < n; i++) {
        at.add(f.path);
      }
    }
    expect(at, ['lib/core/utils/photo_file_type.dart'],
        reason: 'D-16: one definition (isPlainExt), not a second spelling');
  });
}
