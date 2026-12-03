import 'dart:convert';
import 'dart:typed_data';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Migration 205 (published exercise media is bound to its record).
//
// The server now refuses to overwrite the object behind a published exercise
// and accepts only canonical references into the exercise's own folder:
//   exercise-media/exercises/<id>/<file>, file = [A-Za-z0-9][A-Za-z0-9._-]*
// The app used to upload to a FIXED name (`exercises/<id>/image.<ext>`) with
// `upsert: true`, so replacing the picture of an already-published exercise
// would now be refused. Every upload is a NEW, timestamped object instead, and
// the row is repointed — the row write is where publishing is reviewed.
//
// The canonical pattern below is the SQL one from
// supabase/migrations/205_published_exercise_media_binding.sql
// (exercise_storage_refs_ok), so a name the app builds is one the server
// accepts.

const _id = '0b5e0000-0000-0000-0000-0000000000e1';
final _canonical = RegExp(
    r'^exercises/' + _id + r'/[A-Za-z0-9][A-Za-z0-9._-]{0,254}$');

final _requests = <http.BaseRequest>[];

class _FakeHttp extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _requests.add(request);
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

/// The object name a storage upload request was sent for.
String _objectName(http.BaseRequest r) {
  final p = Uri.decodeComponent(r.url.path);
  const marker = '/object/exercise-media/';
  final i = p.indexOf(marker);
  expect(i, greaterThan(-1), reason: 'an exercise-media upload: $p');
  return p.substring(i + marker.length);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('CustomExerciseService.exerciseMediaPath (pure)', () {
    test('an image name is new per upload and canonical', () {
      final a = CustomExerciseService.exerciseMediaPath(_id, 'image', 'jpg', 1);
      final b = CustomExerciseService.exerciseMediaPath(_id, 'image', 'jpg', 2);
      expect(a, 'exercises/$_id/image-1.jpg');
      expect(a, isNot(b), reason: 'a replacement never reuses a name');
      expect(_canonical.hasMatch(a), isTrue);
    });

    test('a video label with spaces and punctuation still gives a canonical name',
        () {
      for (final label in [
        'Tutorial',
        'Form Correction',
        'Warm-up',
        'Beginner (slow) / 2x',
        'Ünïcode café',
        '%2e%2e',
        '../../etc',
      ]) {
        final p = CustomExerciseService.exerciseMediaPath(
            _id, 'video_$label', 'mp4', 1733200000000);
        expect(_canonical.hasMatch(p), isTrue, reason: '$label -> $p');
        expect(p, isNot(contains('..')));
        expect(p.split('/'), hasLength(3), reason: 'no sub-folder: $p');
      }
      expect(
          CustomExerciseService.exerciseMediaPath(
              _id, 'video_Form Correction', 'mp4', 7),
          'exercises/$_id/video_form_correction-7.mp4');
    });

    test('an odd extension or an empty stem cannot break the name', () {
      expect(CustomExerciseService.exerciseMediaPath(_id, '', 'J/PG', 3),
          'exercises/$_id/media-3.jpg');
      expect(CustomExerciseService.exerciseMediaPath(_id, '__', '', 3),
          'exercises/$_id/media-3.bin');
    });
  });

  group('upload (real service, fake Storage)', () {
    setUpAll(() async {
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

    test('uploadImage creates a new object (no upsert) and returns its public URL',
        () async {
      final svc = CustomExerciseService();
      final url = await svc.uploadImage(Uint8List.fromList([1, 2]), 'jpg', _id);
      expect(svc.lastError, isNull);
      final req = _requests.single;
      final name = _objectName(req);
      expect(_canonical.hasMatch(name), isTrue, reason: name);
      expect(name, isNot('exercises/$_id/image.jpg'),
          reason: 'the fixed name is what 205 locks once published');
      expect(req.headers['x-upsert'], 'false',
          reason: 'never overwrite: the object behind a published URL is immutable');
      expect(url, endsWith('/exercise-media/$name'));
    });

    test('uploadVideo: new object, canonical name, no upsert', () async {
      final svc = CustomExerciseService();
      final url = await svc.uploadVideo(
          Uint8List.fromList([1]), 'mp4', _id, 'Form Correction');
      final req = _requests.single;
      final name = _objectName(req);
      expect(_canonical.hasMatch(name), isTrue, reason: name);
      expect(name, startsWith('exercises/$_id/video_form_correction-'));
      expect(req.headers['x-upsert'], 'false');
      expect(url, endsWith('/exercise-media/$name'));
    });
  });
}
