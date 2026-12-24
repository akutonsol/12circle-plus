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

// Mission 25 · W4 · PS-I4-17 (REVIEW_I4_PAGINATION_STORAGE I4-17), the
// Create / Edit Exercise half: the cover image's extension was the raw end of
// the picked name (`a.JPG#2` gave `jpg#2`; a name with no extension gave jpg
// whatever its type), and it went into the storage key and the type sent.
// Now it is the shared photo rule (`pickedPhotoExt`: the name, then the type,
// else jpg), as the chat and progress photos (M17 · CN-7, M24 · PS-I4-02).
// The service sends the matching real type (unit test
// m25_w4_ps17_exercise_media_types_test.dart). Nothing visible changes.
//
// MOCKED: the exercise service (records the extension it is given) and the
// gallery picker through `exerciseMediaPickerProvider`.
// HOW TO SEE IT FAIL: create_exercise_screen.dart from
// cplus-run/mission25/impl/W4/before/ (logs/PS-I4-17_before.log).

final _user = User(
  id: '00000000-0000-0000-0000-0000000a4517',
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  createdAt: '2026-11-16T00:00:00Z',
);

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
  _Picker(this.name, [this.mimeType]);
  final String name;
  final String? mimeType;

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async =>
      // On IO an XFile's name is the end of its path (`name:` is ignored).
      XFile.fromData(Uint8List.fromList(_png),
          path: '/picked/$name', mimeType: mimeType);
}

class _Svc extends CustomExerciseService {
  final exts = <String>[];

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
    exts.add(ext);
    return 'https://cdn.test/exercises/$id/image.$ext';
  }

  @override
  Future<bool> updateExercise(String id, Map<String, dynamic> updates) async {
    lastError = null;
    return true;
  }

  @override
  Future<bool> syncRelations(String exerciseId, Map<String, dynamic> j) async =>
      true;
}

void main() {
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
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Picks a cover image named [name] (of [mimeType]) and saves: the
  /// extension the upload was given.
  Future<String> saveWithImage(WidgetTester t, String name,
      [String? mimeType]) async {
    final svc = _Svc();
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
        exerciseMediaPickerProvider.overrideWithValue(_Picker(name, mimeType)),
      ],
      child: const MaterialApp(home: CreateExerciseScreen()),
    ));
    await settle(t);
    await t.enterText(
        find.widgetWithText(TextFormField, 'Exercise Name *'), 'Goblet Squat');
    await t.tap(find.text('MEDIA'));
    await settle(t);
    await t.tap(find.text('Tap to add image'));
    await settle(t);
    await t.tap(find.text('Save'));
    await settle(t);
    expect(svc.exts, hasLength(1), reason: 'premise: the image was uploaded');
    return svc.exts.single;
  }

  testWidgets('a name with a suffix after the extension: jpg, not "jpg#2"',
      (t) async {
    expect(await saveWithImage(t, 'a.JPG#2'), 'jpg',
        reason: 'THE defect: the raw end of the name became the extension '
            'of the stored key and of the type sent');
  });

  testWidgets('a name with no extension: the picked type decides', (t) async {
    expect(await saveWithImage(t, 'IMG_0042', 'image/png'), 'png',
        reason: 'THE defect: a png with no extension in its name was stored '
            'as .jpg, typed image/jpeg');
  });

  testWidgets('control: an ordinary name keeps its (lower-cased) extension',
      (t) async {
    expect(await saveWithImage(t, 'cover.PNG'), 'png');
    expect(reported, isEmpty);
  });

  // M25 · W45b · A1 (REVIEW_W4 F1): a GIF cover keeps BASE's extension, gif
  // (the service then sends image/gif), pending the owner's PS-X2-F3. A
  // status-quo control, not a correction.
  testWidgets('status quo pending PS-X2-F3: a .GIF cover keeps gif', (t) async {
    expect(await saveWithImage(t, 'loop.GIF'), 'gif',
        reason: 'BASE kept gif; W4 relabelled the GIF jpg');
    expect(reported, isEmpty);
  });

  // M25 · FIX6 · M25-FIN-01 (REVIEW_FINAL_COMBINED; REVIEW_W4 F1): a plain
  // extension outside the known photo kinds keeps the M25 start's extension
  // (start copy: impl/W4/before/lib/features/exercise_database/presentation/
  // create_exercise_screen.dart, sha 1b4d7f34…), pending the owner's
  // PS-X2-F3; the service then sends `image/<ext>`, as the start did. W4 gave
  // each jpg. Status-quo controls.
  for (final (name, ext) in [
    ('cover.BMP', 'bmp'),
    ('cover.avif', 'avif'),
    ('cover.HEIF', 'heif'),
    ('cover.tiff', 'tiff'),
    // M26 · W3 · M25-FIN-01 residual (REVIEW_FIX6 F2): `-` and `_` too.
    ('a.x-png', 'x-png'),
    ('cover.My_Kind', 'my_kind'),
    // M26 · W5 · REVIEW_W3 F4: a `-` or `_` alone too (REVIEW_W3 F5's
    // table: the upload is given `-` / `_`), so a start swap covers them.
    ('a.-', '-'),
    ('a._', '_'),
  ]) {
    testWidgets('status quo pending PS-X2-F3: a "$name" cover keeps $ext',
        (t) async {
      expect(await saveWithImage(t, name), ext,
          reason: 'the start kept $ext; W4 relabelled it jpg');
      expect(reported, isEmpty);
    });
  }
}
