import 'dart:convert';
import 'dart:typed_data';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/exercise_database/data/custom_exercise_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:circle_fitness/features/exercise_database/domain/custom_exercise_provider.dart';
import 'package:circle_fitness/features/exercise_database/presentation/create_exercise_screen.dart';
import 'package:circle_fitness/features/workout/data/models/video_variant_model.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 25 · W4 · PS-I4-16 (a) (REVIEW_I4_PAGINATION_STORAGE I4-16): Create
// / Edit Exercise. When a media step failed after the row was saved, "Save
// again" (or Save) uploaded EVERY picked file again, under a new timestamped
// name: each retry left the uploads that had already succeeded orphaned in
// the public exercise-media bucket.
//
// Now an upload that succeeded is kept with its pick, for that exercise, and
// a later Save of the same pick reuses its URL instead of uploading it again.
// A new pick (other bytes), another exercise or another account uploads anew;
// a failed upload is not kept, so it is retried. The rows written are the
// same as before. Nothing new is said or drawn.
//
// (b) of the finding (objects left after deleteExercise) is not here: it is
// remote deletion, routed to the owner.
//
// MOCKED: the exercise service per step; the gallery picker through
// `exerciseMediaPickerProvider` (as create_exercise_media_failures_test).
// HOW TO SEE IT FAIL: create_exercise_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/PS-I4-16_before.log).

final _user = User(
  id: '00000000-0000-0000-0000-0000000a4516',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-16T00:00:00Z',
);

const _saved = 'Exercise Saved!';

// A valid 1×1 PNG, so the Media tab's preview never trips an image error.
final _png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

/// The PKCE store in memory (the default one needs shared_preferences).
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

class _Picker extends ImagePicker {
  int videos = 0;

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async =>
      XFile.fromData(Uint8List.fromList(_png), name: 'cover.png');

  @override
  Future<XFile?> pickVideo({
    required ImageSource source,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    Duration? maxDuration,
  }) async =>
      XFile.fromData(Uint8List.fromList([0, 0, 0, ++videos]),
          name: 'form_$videos.mp4');
}

class _Svc extends CustomExerciseService {
  /// The video whose last byte is this fails to upload (once per arming).
  int? videoFails;
  bool syncFails = false;

  /// Each upload: `image` or `video:<n>` (n = the pick's last byte).
  final uploads = <String>[];
  final variantWrites = <List<String>>[];
  final imageWrites = <String>[];
  int _n = 0;

  @override
  Future<List<ExerciseDetail>> getMyExercises() async => const [];

  @override
  Future<String?> createExercise({
    required String name,
    required String category,
    required String muscleGroup,
    required List<String> secondaryMuscles,
    required String equipment,
    required String difficulty,
    required String description,
    required List<String> instructions,
    required List<String> coachingCues,
    required List<String> commonMistakes,
    required List<String> alternatives,
    String? beginnerModification,
    String? advancedProgression,
    required List<String> tags,
    required List<VideoVariant> videoVariants,
    String? imageUrl,
    String visibility = 'private',
    Map<String, dynamic>? extra,
  }) async {
    lastError = null;
    return 'ex-new';
  }

  @override
  Future<String?> uploadImage(Uint8List bytes, String ext, String id) async {
    uploads.add('image');
    return 'https://cdn.test/exercises/$id/image-${++_n}.$ext';
  }

  @override
  Future<String?> uploadVideo(
      Uint8List bytes, String ext, String id, String label) async {
    final which = bytes.last;
    uploads.add('video:$which');
    if (videoFails == which) {
      videoFails = null;
      lastError = StateError('storage refused');
      return null;
    }
    return 'https://cdn.test/exercises/$id/video$which-${++_n}.$ext';
  }

  @override
  Future<bool> updateExercise(String id, Map<String, dynamic> updates) async {
    lastError = null;
    if (updates['video_variants'] is List) {
      variantWrites.add(
          [for (final v in updates['video_variants'] as List) '${v['url']}']);
    }
    if (updates['image_url'] is String) {
      imageWrites.add(updates['image_url'] as String);
    }
    return true;
  }

  @override
  Future<bool> syncRelations(String exerciseId, Map<String, dynamic> j) async {
    if (!syncFails) return true;
    syncFails = false;
    lastError = StateError('sync refused');
    return false;
  }
}

void main() {
  late _Svc svc;
  late _Picker picker;
  final reported = <AppFailure>[];

  setUpAll(() async {
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    svc = _Svc();
    picker = _Picker();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    t.view.physicalSize = const Size(1200, 2600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider.overrideWithValue(_user),
        customExerciseSvcProvider.overrideWithValue(svc),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _user.id, 'role': 'coach'}),
        editingExerciseProvider.overrideWith((ref) => null),
        exerciseMediaPickerProvider.overrideWithValue(picker),
      ],
      child: const MaterialApp(home: CreateExerciseScreen()),
    ));
    await settle(t);
    await t.enterText(
        find.widgetWithText(TextFormField, 'Exercise Name *'), 'Goblet Squat');
    await t.tap(find.text('MEDIA'));
    await settle(t);
  }

  Future<void> pickVideos(WidgetTester t, int n) async {
    for (var i = 0; i < n; i++) {
      await t.tap(find.byIcon(Icons.add_circle_outline));
      await settle(t);
    }
    for (var i = 0; i < n; i++) {
      await t.tap(find.text('Upload from device').first);
      await settle(t);
    }
    expect(find.text('Video selected'), findsNWidgets(n), reason: 'premise');
  }

  Future<void> save(WidgetTester t) async {
    await t.tap(find.text('Save'));
    await settle(t);
  }

  testWidgets(
      'the second of two videos failed: Save again uploads that one only, '
      'and attaches both', (t) async {
    await open(t);
    await pickVideos(t, 2);
    svc.videoFails = 2;
    await save(t);
    expect(svc.uploads, ['video:1', 'video:2'], reason: 'premise');
    expect(find.text(_saved), findsNothing, reason: 'premise: not saved');
    final first = svc.variantWrites.single;
    expect(first, hasLength(1), reason: 'premise: video 1 attached');

    await save(t);
    expect(svc.uploads.skip(2), ['video:2'],
        reason: 'THE defect: Save again uploaded video 1 again, under a new '
            'name, and the object stored the first time was left orphaned');
    expect(svc.variantWrites.last, hasLength(2));
    expect(svc.variantWrites.last.first, first.single,
        reason: 'video 1 is attached with the URL of its first upload');
    expect(find.text(_saved), findsOneWidget);
  });

  testWidgets(
      'a later step failed (relations): Save again uploads neither the image '
      'nor the video again', (t) async {
    await open(t);
    await t.tap(find.text('Tap to add image'));
    await settle(t);
    await pickVideos(t, 1);
    svc.syncFails = true;
    await save(t);
    expect(svc.uploads, ['image', 'video:1'], reason: 'premise');
    expect(find.text(_saved), findsNothing, reason: 'premise: not saved');

    await save(t);
    expect(svc.uploads, ['image', 'video:1'],
        reason: 'THE defect: every pick was uploaded again on the retry');
    expect(svc.imageWrites, hasLength(2));
    expect(svc.imageWrites.last, svc.imageWrites.first,
        reason: 'the same image URL is attached again');
    expect(svc.variantWrites.last, svc.variantWrites.first);
    expect(find.text(_saved), findsOneWidget);
  });

  testWidgets('control: a new pick after a save is uploaded', (t) async {
    await open(t);
    await pickVideos(t, 1);
    svc.syncFails = true;
    await save(t);
    expect(svc.uploads, ['video:1'], reason: 'premise');
    // The coach picks another file for the same entry.
    await t.tap(find.text('Video selected'));
    await settle(t);
    await save(t);
    expect(svc.uploads, ['video:1', 'video:2'],
        reason: 'other bytes: a new upload');
    expect(svc.variantWrites.last.single, contains('video2-'));
  });

  testWidgets('control: a failed upload is not kept; it is retried', (t) async {
    await open(t);
    await pickVideos(t, 1);
    svc.videoFails = 1;
    await save(t);
    await save(t);
    expect(svc.uploads, ['video:1', 'video:1']);
    expect(find.text(_saved), findsOneWidget);
  });
}
