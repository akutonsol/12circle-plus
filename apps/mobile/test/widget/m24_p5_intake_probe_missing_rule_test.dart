import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 24 · REVIEW_P P-5 · intake's photo step, finding a member's stored
// photos by asking for a signed URL at each extension.
//
// It kept its own rule for "not at this extension": any StorageException whose
// statusCode was "400" or "404". storage-api sends "not found" as HTTP 400
// with a body statusCode "404" (so the body is the signal), and a 400 is just
// as much a refused token ("InvalidJWT") or key: those were taken for "no
// photo here" and recorded nowhere. It now uses the one shared definition
// (core/data/storage_object_missing.dart, M23-NF-12: 404 / not_found), so such
// a failure is recorded, once per load (M18 OA-6). Only what is recorded
// changes: the probe goes on to the next extension either way, and the slots
// look as before (what a slot says for an unknown read is OD-M18-06).
//
// Harness: m18_intake_photo_probe_failure_recorded_test.dart's (the real
// intake flow resumed at the photo step, on a fake server whose storage
// answers as configured). MOCKED.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from mission24/impl/P2/before/:
// the refused token is recorded nowhere.

const _uid = '00000000-0000-4000-8000-0000000000b7';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  int status = 400;
  Map<String, Object?> body = const {};
  int probes = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!request.url.path.startsWith('/storage/')) return super.send(request);
    probes++;
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))), status,
        request: request, headers: {'content-type': 'application/json'});
  }
}

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.probes = 0;
    server.reads['user_profiles'] = {
      'id': _uid,
      'onboarding_step': 21, // the photo step's page index
      'first_name': 'Ana',
      'last_name': 'Lee',
    };
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> openPhotos(
      WidgetTester t, int status, Map<String, Object?> body) async {
    server
      ..status = status
      ..body = body;
    await t.binding.setSurfaceSize(const Size(430, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const ProviderScope(
      child: MaterialApp(home: IntakeFlowScreen()),
    ));
    for (var i = 0; i < 30; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 2)));
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(find.text('Front Photo'), findsWidgets,
        reason: 'premise: resumed at the photo step');
    expect(server.probes, 15,
        reason: 'every extension of every side is asked for: a refused '
            'probe goes on to the next extension, as a missing one does');
    expect(find.byType(Image), findsNothing,
        reason: 'no slot shows a photo, as before');
  }

  Iterable<AppFailure> probeRecords() =>
      reported.where((f) => f.origin == 'intake.photos.loadExisting');

  testWidgets(
      'not found (HTTP 400, body statusCode 404 / not_found): not recorded',
      (t) async {
    await openPhotos(t, 400, {
      'statusCode': '404',
      'error': 'not_found',
      'message': 'Object not found'
    });
    expect(probeRecords(), isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('not found named only by its error (not_found): not recorded',
      (t) async {
    await openPhotos(
        t, 400, {'error': 'not_found', 'message': 'Object not found'});
    expect(probeRecords(), isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
      'not found as an HTTP 404 with no code in the body: not '
      'recorded', (t) async {
    await openPhotos(t, 404, {'message': 'Object not found'});
    expect(probeRecords(), isEmpty);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a refused token (a real 400, InvalidJWT) is recorded, once',
      (t) async {
    await openPhotos(t, 400, {
      'statusCode': '400',
      'error': 'InvalidJWT',
      'message': '"exp" claim timestamp check failed'
    });
    expect(probeRecords(), hasLength(1),
        reason: 'THE defect: a body statusCode of "400" was taken for "no '
            'photo at this extension", and a refused token was recorded '
            'nowhere');
    await t.pumpWidget(const SizedBox());
  });
}
