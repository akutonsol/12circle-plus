import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/fake_image_picker.dart';
import '../support/pump_until.dart';
import '../support/row_checking_postgrest.dart';
import '../support/session_switch.dart';

// Mission 19 · SA-7 follow-on (b) · Personal Info left while a photo or the
// details are still being saved.
//
// Both `_pickAndUploadAvatar` and `_save` refreshed the profile with
// `ref.invalidate(currentUserProfileProvider)` AFTER awaiting the server. A
// member who went back meanwhile had disposed the screen, and Riverpod
// refuses `ref` then ("Cannot use "ref" after the widget was disposed"): the
// photo or details WERE stored, but the profile everywhere else (the screen
// underneath, coach views) kept the old ones, and a failure that did not
// happen was recorded. The provider container is now taken while the screen
// is there (the settings/goals pattern) and refreshed through it.
//
// MOCKED: the signed-in fake server (m18_avatar_failed_save_keeps_photo's)
// with the upload or the profile write held; FakeImagePicker. A base route
// watches the profile, as the Profile screen under this one does.
// HOW TO SEE IT FAIL: personal_info_screen.dart from
// cplus-run/mission19/before_copies/sa7b/.

const _uid = '00000000-0000-4000-8000-00000000a57b';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  final storage = <String>[];
  Completer<void>? uploadGate;

  @override
  void reset() {
    super.reset();
    uploadGate = null;
    storage.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/storage/v1/')) {
      storage.add('${request.method} ${request.url.path}');
      await uploadGate?.future;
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
  var profileReads = 0;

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
    profileReads = 0;
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  final nav = GlobalKey<NavigatorState>();

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(600, 3200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProfileProvider.overrideWith((ref) async {
          profileReads++;
          return {
            'id': _uid,
            'first_name': 'Ana',
            'last_name': 'Lee',
            'role': 'client',
          };
        }),
      ],
      child: MaterialApp(
          home: Navigator(
              key: nav,
              onGenerateInitialRoutes: (_, __) => [
                    MaterialPageRoute<void>(
                        builder: (_) => Scaffold(
                            body: Consumer(
                                builder: (_, ref, __) => Text(
                                    'BASE ${ref.watch(currentUserProfileProvider).valueOrNull?['id']}')))),
                    MaterialPageRoute<void>(
                        builder: (_) => const PersonalInfoScreen()),
                  ])),
    ));
    await t.pumpAndSettle();
    expect(profileReads, 1, reason: 'premise: read once');
  }

  /// The member goes back to the screen underneath.
  Future<void> leave(WidgetTester t) async {
    nav.currentState!.pop();
    await t.pumpAndSettle();
    expect(find.byType(PersonalInfoScreen), findsNothing,
        reason: 'premise: the screen is gone');
  }

  Iterable<AppFailure> screenFailures() => reported
      .where((f) => f.origin.startsWith('PersonalInfoScreen.'))
      .toList();

  testWidgets('a photo stored after the member left refreshes the profile',
      (t) async {
    await open(t);
    server.uploadGate = Completer<void>();
    await t.tap(find.byIcon(Icons.camera_alt));
    await pumpUntil(t, () => server.storage.isNotEmpty,
        what: 'the upload is out');
    await leave(t);
    server.uploadGate!.complete();
    await pumpUntil(
        t, () => server.writes.any((w) => w.contains('/rest/v1/user_profiles')),
        what: 'the photo is linked');
    await t.pumpAndSettle();
    expect(screenFailures(), isEmpty,
        reason: 'THE defect: a stored photo was recorded as a failure '
            '("Cannot use ref after the widget was disposed")');
    expect(profileReads, 2,
        reason: 'THE defect: the profile underneath kept the old photo');
    expect(server.storage.where((s) => s.startsWith('DELETE')), isEmpty,
        reason: 'the linked photo is kept');
  });

  testWidgets('details saved after the member left refresh the profile',
      (t) async {
    await open(t);
    server.gate = Completer<void>();
    await t.tap(find.text('Save').first);
    await pumpUntil(
        t, () => server.writes.any((w) => w.contains('/rest/v1/user_profiles')),
        what: 'the save is out');
    await leave(t);
    server.gate!.complete();
    await t.pumpAndSettle();
    expect(screenFailures(), isEmpty,
        reason: 'THE defect: saved details were recorded as a failure');
    expect(profileReads, 2,
        reason: 'THE defect: the profile underneath kept the old details');
  });

  testWidgets('control: saved while the screen is open, as before', (t) async {
    await open(t);
    await t.tap(find.text('Save').first);
    await t.pumpAndSettle();
    expect(find.text('BASE $_uid'), findsOneWidget,
        reason: 'the screen pops back on a save');
    expect(screenFailures(), isEmpty);
    expect(profileReads, 2);
  });
}
