import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/fake_image_picker.dart';
import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// M18 · SA-7. A new photo was uploaded over the member's one fixed object
// (`<uid>/avatar.<ext>`, upsert) BEFORE the profile was pointed at it. When
// that second step failed, the member was told "Couldn't update your photo"
// — but the object the profile still points at had already been replaced:
// Profile, coach views and chat avatars showed the new photo, and the old
// one was gone. Each photo is now a new object; one that is not linked is
// removed again (as the chat photo send does).
//
// The harness is avatar_photo_picker_failure_test's.
// HOW TO SEE IT FAIL: restore personal_info_screen.dart from
// cplus-run/mission18/before_copies/sa7/.

const _uid = '00000000-0000-4000-8000-00000000a56a';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  final storage = <String>[];
  final removeBodies = <String>[];
  Completer<void>? uploadGate;

  @override
  void reset() {
    super.reset();
    uploadGate = null;
    storage.clear();
    removeBodies.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/storage/v1/')) {
      storage.add('${request.method} ${request.url.path}');
      if (request.method == 'DELETE' && request is http.Request) {
        removeBodies.add(request.body);
      }
      await uploadGate?.future;
      // A remove answers with the objects removed (a list), as Storage does.
      final answer = request.method == 'DELETE'
          ? [
              {'name': 'removed'}
            ]
          : {'Key': 'k'};
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(answer))), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

void main() {
  late _Server server;
  final picker = FakeImagePicker();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
    picker.install();
  });
  tearDownAll(picker.dispose);

  setUp(() async {
    await signInAs(_uid);
    server.reset();
    picker.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Iterable<String> links() =>
      server.writes.where((w) => w.contains('/rest/v1/user_profiles'));

  // The stored photo is the app's own object, as the app writes it.
  String storedUrl() => Supabase.instance.client.storage
      .from('avatars')
      .getPublicUrl('$_uid/avatar.png');

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(600, 3200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider.overrideWith((ref) async => {
              'id': _uid,
              'first_name': 'Ana',
              'last_name': 'Lee',
              'role': 'client',
              'avatar_url': storedUrl(),
            }),
      ],
      child: const MaterialApp(home: PersonalInfoScreen()),
    ));
    await t.pumpAndSettle();
  }

  Future<void> pickAPhoto(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.camera_alt));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await pumpUntil(t, () => find.byType(SnackBar).evaluate().isNotEmpty,
        what: 'the outcome');
  }

  testWidgets('a photo whose link fails does not replace the stored one',
      (t) async {
    server.mode = WriteMode.zeroRows; // the profile update matches no row
    await open(t);
    await pickAPhoto(t);
    expect(find.textContaining("Couldn't update your photo"), findsOneWidget,
        reason: 'premise: the failure is said');
    final uploads = server.storage.where((s) => s.startsWith('POST')).toList();
    expect(uploads, hasLength(1), reason: 'premise: one upload');
    expect(uploads.single, isNot(endsWith('/avatars/$_uid/avatar.png')),
        reason: 'THE defect: the stored photo was overwritten before the '
            'profile pointed at the new one');
    expect(uploads.single, contains('/avatars/$_uid/'),
        reason: "in the member's own folder");
    expect(server.storage.where((s) => s.startsWith('DELETE')), hasLength(1),
        reason: 'the photo nobody points at is removed again');
    final uploaded = uploads.single.split('/avatars/').last;
    expect(server.removeBodies.single, contains(uploaded),
        reason: 'what is removed is the photo just uploaded');
    expect(server.removeBodies.single, isNot(contains('avatar.png')),
        reason: "never the member's stored photo");
    expect(reported.map((f) => f.origin),
        ['PersonalInfoScreen._pickAndUploadAvatar'],
        reason: 'one failure reported; the removal itself went through');
  });

  testWidgets('a link whose answer never came keeps the photo (review F1)',
      (t) async {
    // A connection failure on the link: it may have been stored, with only
    // the answer lost, so the profile may point at the new photo.
    server.mode = WriteMode.network;
    await open(t);
    await pickAPhoto(t);
    expect(links(), hasLength(1), reason: 'premise: the link was sent');
    expect(find.textContaining("Couldn't update your photo"), findsOneWidget,
        reason: 'premise: the failure is said');
    expect(server.storage.where((s) => s.startsWith('DELETE')), isEmpty,
        reason: 'THE defect: a photo the profile may point at was removed');
  });

  testWidgets('a photo linked while the screen was closed is not removed',
      (t) async {
    // The screen is closed while the link is on its way; the link then
    // succeeds. What follows the link (refreshing the profile) can no longer
    // run on a closed screen — and must not take the profile's new photo
    // with it.
    await open(t);
    server.gate = Completer<void>();
    await t.tap(find.byIcon(Icons.camera_alt));
    await t.pump();
    await pumpUntil(t, () => links().isNotEmpty, what: 'the link');
    await t.pumpWidget(const MaterialApp(home: SizedBox()));
    server.gate!.complete();
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(links(), hasLength(1), reason: 'premise: the link was sent');
    expect(server.storage.where((s) => s.startsWith('DELETE')), isEmpty,
        reason: 'the photo the profile now points at was removed');
  });

  testWidgets('control: a photo linked is kept (nothing removed)', (t) async {
    await open(t);
    await t.tap(find.byIcon(Icons.camera_alt));
    await t.pump();
    await pumpUntil(t, () => links().isNotEmpty, what: 'the link');
    await t.pump(const Duration(milliseconds: 300));
    expect(server.storage.where((s) => s.startsWith('DELETE')), isEmpty);
    expect(reported, isEmpty);
  });
}
