import 'dart:convert';

import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/exercise_media_ref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Migrations 210 / 224 (review 4 RV4-1, reviewer R2-1, owner item OD-43).
//
// The server refuses to STORE a reference into storage that is not the
// exercise's own canonical object; rows written before 210 are not rewritten,
// so the app must not SHOW one either. The cases mirror the SQL harness
// supabase/tests/local/storage_publish_210_replay.sql (RV4-2-*, R2-1*, R2-S10*,
// R2-S12) so client and server agree. The bind call is the app half of 224:
// a published exercise's media is a server copy no client can sign an upload
// for.

const _id = '0b5e0000-0000-4000-8000-0000000000e1';
const _other = '0b5e0000-0000-4000-8000-0000000000e2';
const _o = 'https://proj.supabase.co';
const _pub = '$_o/storage/v1/object/public/exercise-media';

final _requests = <http.BaseRequest>[];
String _fnBody = '{}';
int _fnStatus = 200;

class _FakeHttp extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    _requests.add(request);
    return http.StreamedResponse(
      Stream.value(utf8.encode(_fnBody)),
      _fnStatus,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ExerciseMediaRef.displayable (pure)', () {
    bool shown(String u) => ExerciseMediaRef.displayable(u, _id, origin: _o);

    test('the exercise\'s own upload and its own server copy are shown', () {
      expect(shown('$_pub/exercises/$_id/image-1.jpg'), isTrue);
      expect(shown('$_pub/exercises/$_id/image-1.jpg?t=1'), isTrue);
      expect(shown('$_pub/published/$_id/0f1e-v2/image-1.jpg'), isTrue);
      expect(
          shown('$_o/storage/v1/object/sign/exercise-media/exercises/$_id/a.mp4?token=x'),
          isTrue);
    });

    test('outside URLs are not judged here (OD-32 / OD-S7)', () {
      expect(shown('https://www.youtube.com/watch?v=abc'), isTrue);
      expect(shown('https://images.unsplash.com/photo-1?w=800'), isTrue);
    });

    test('THE defect: another exercise, bucket, project or host is never shown', () {
      for (final u in [
        '$_pub/exercises/$_other/image.jpg', // another exercise
        '$_o/storage/v1/object/public/avatars/$_id/a.jpg', // another bucket
        '$_o/storage/v1/object/public/coach-media/exercises/$_id/a.jpg', // S12
        'https://attacker-proj.supabase.co/storage/v1/object/public/exercise-media/exercises/$_id/a.jpg', // R2-1a
        'https://proj.supabase.co.evil.example/storage/v1/object/public/exercise-media/exercises/$_id/a.jpg', // R2-1b
        'https://proj.supabase.co@evil.example/storage/v1/object/public/exercise-media/exercises/$_id/a.jpg', // R2-1c
        'https://evil.example/sub/storage/v1/object/public/exercise-media/exercises/$_id/a.jpg', // R2-1k
        'http://proj.supabase.co/storage/v1/object/public/exercise-media/exercises/$_id/a.jpg', // R2-1e
        '$_pub/exercises/$_id/sub/a.jpg', // sub-folder
        '$_pub/published/$_id/a.jpg', // copy without a version
      ]) {
        expect(shown(u), isFalse, reason: u);
      }
    });

    test('spellings a URL consumer normalises are never shown (RV4-2, S10)', () {
      for (final u in [
        '$_o/storage/./v1/object/public/avatar%73/u/a.jpg',
        '$_o/%73torage/v1/object/public/exercise%2Dmedia/exercises/$_id/a.jpg',
        '$_o/foo/storage/x/../v1/object/public/avatars/u/a.jpg',
        '$_o/%2573torage/v1/object/public/avatars/u/a.jpg',
        '$_o/storage\\v1/object/public/avatars/u/a.jpg',
        '$_o/sto\nrage/v1/object/public/avatars/u/a.jpg',
        '$_o/STORAGE/V1/object/public/avatars/u/a.jpg',
        '$_o/storage/v1/object/public/EXERCISE-MEDIA/exercises/$_id/a.jpg',
      ]) {
        expect(shown(u), isFalse, reason: u);
      }
    });

    test('without a known origin only the path is checked', () {
      expect(
          ExerciseMediaRef.displayable(
              'https://x.example/storage/v1/object/public/exercise-media/exercises/$_id/a.jpg',
              _id),
          isTrue);
      expect(ExerciseMediaRef.originOf('https://proj.supabase.co/'), _o);
      expect(ExerciseMediaRef.originOf('https://proj.supabase.co/sub'), isNull);
      expect(ExerciseMediaRef.originOf(''), isNull);
    });

    test('bound copy and upload name helpers', () {
      expect(ExerciseMediaRef.isBoundCopy('$_pub/published/$_id/v1/a.jpg', _id), isTrue);
      expect(ExerciseMediaRef.isBoundCopy('$_pub/exercises/$_id/a.jpg', _id), isFalse);
      expect(ExerciseMediaRef.isBoundCopy('$_pub/published/$_other/v1/a.jpg', _id), isFalse);
      expect(ExerciseMediaRef.uploadedObjectName('$_pub/exercises/$_id/a-1.jpg?t=2', _id),
          'exercises/$_id/a-1.jpg');
      expect(ExerciseMediaRef.uploadedObjectName('$_pub/published/$_id/v1/a.jpg', _id), isNull);
      expect(ExerciseMediaRef.uploadedObjectName('$_pub/exercises/$_other/a.jpg', _id), isNull);
    });
  });

  group('ExerciseDetail.fromJson shows only displayable media', () {
    test('a legacy row pointing at another exercise\'s object shows no image, '
        'and only its own / outside videos', () {
      final d = ExerciseDetail.fromJson({
        'id': _id,
        'name': 'Squat',
        'image_url': '$_pub/exercises/$_other/image.jpg',
        'video_variants': [
          {'url': '$_pub/exercises/$_id/v.mp4', 'label': 'Tutorial', 'type': 'upload'},
          {'url': 'https://www.youtube.com/watch?v=abc', 'label': 'Beginner', 'type': 'youtube'},
          {'url': '$_o/storage/v1/object/public/avatars/u/a.mp4', 'label': 'X', 'type': 'upload'},
          {'url': '', 'label': 'Empty', 'type': 'upload'},
        ],
      });
      expect(d.imageUrl, isNull);
      expect(d.videoVariants.map((v) => v.label), ['Tutorial', 'Beginner']);
    });

    test('positive control: its own image is shown', () {
      final d = ExerciseDetail.fromJson(
          {'id': _id, 'name': 'Squat', 'image_url': '$_pub/exercises/$_id/image-1.jpg'});
      expect(d.imageUrl, '$_pub/exercises/$_id/image-1.jpg');
    });
  });

  group('CustomExerciseService.bindExerciseMedia (real service, fake server)', () {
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
    setUp(() {
      _requests.clear();
      _fnBody = '{}';
      _fnStatus = 200;
    });

    test('asks bind-exercise-media for its own upload and answers the copy', () async {
      final copy = '$_pub/published/$_id/v9/image-1.jpg';
      _fnBody = jsonEncode({'name': 'published/$_id/v9/image-1.jpg', 'url': copy});
      final r = await CustomExerciseService()
          .bindExerciseMedia(_id, '$_pub/exercises/$_id/image-1.jpg');
      expect(r, copy);
      final req = _requests.single as http.Request;
      expect(req.url.path, endsWith('/functions/v1/bind-exercise-media'));
      expect(jsonDecode(req.body),
          {'exercise_id': _id, 'source': 'exercises/$_id/image-1.jpg'});
    });

    test('not deployed / refused: null (the caller keeps its upload URL)', () async {
      _fnStatus = 404;
      _fnBody = '{"error":"not found"}';
      expect(
          await CustomExerciseService()
              .bindExerciseMedia(_id, '$_pub/exercises/$_id/image-1.jpg'),
          isNull);
    });

    test('an answer that is not a copy of THIS exercise\'s SAME file is not trusted', () async {
      for (final bad in [
        '$_pub/published/$_other/v9/image-1.jpg',
        '$_pub/published/$_id/v9/other.jpg',
        '$_pub/exercises/$_id/image-1.jpg',
        'https://evil.example/x.jpg',
      ]) {
        _fnBody = jsonEncode({'url': bad});
        expect(
            await CustomExerciseService()
                .bindExerciseMedia(_id, '$_pub/exercises/$_id/image-1.jpg'),
            isNull,
            reason: bad);
      }
    });

    test('something that is not an upload of this exercise is never sent', () async {
      for (final u in [
        '$_pub/exercises/$_other/a.jpg',
        'https://www.youtube.com/watch?v=abc',
        '$_pub/published/$_id/v1/a.jpg',
      ]) {
        expect(await CustomExerciseService().bindExerciseMedia(_id, u), isNull);
      }
      expect(_requests, isEmpty);
    });
  });
}
