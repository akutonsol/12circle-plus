import 'dart:convert';
import 'dart:io';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/onboarding/presentation/intake_flow_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 18 · OA-6 (completeness sweep), the decision-free half: intake's
// photo step finds a member's stored photos by asking storage for a signed
// URL at each extension, and took EVERY failure as "not at this extension"
// (`catch (_) {}`). A storage outage then looked exactly like having no
// photos, and nothing was recorded (docs/SILENT_ERROR_INVENTORY.md: a
// swallowed failure is recorded). Now "not found" (400/404) is still a miss,
// and any other failure is recorded, once per load. What the slot SAYS for an
// unknown read is copy, for the owner (OWNER_DECISIONS_M18, OD-M18-06); the
// slots look as before.
//
// Harness: the real intake flow, resumed at the photo step (page index 21;
// the source's "20 — Progress Photos" comment is one off), on a
// fake server whose storage answers "not found" or fails. MOCKED.
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission18/before_copies/oa6/ (failfirst/m18_oa6_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000000b6';

enum _Storage { notFound, outage, refused }

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  _Storage storage = _Storage.notFound;
  int probes = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!request.url.path.startsWith('/storage/')) return super.send(request);
    probes++;
    switch (storage) {
      case _Storage.notFound:
        return _json({
          'statusCode': '404',
          'error': 'not_found',
          'message': 'Object not found'
        }, 400, request);
      case _Storage.outage:
        return _json({'message': 'upstream unavailable'}, 503, request);
      case _Storage.refused:
        throw http.ClientException('Connection refused', request.url);
    }
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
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

  Future<void> openPhotos(WidgetTester t, _Storage storage) async {
    server.storage = storage;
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
        reason: 'premise: resumed at the photo step; on screen: '
            '${find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().take(12).join(' | ')}');
    expect(server.probes, 15, reason: 'premise: 3 sides x 5 extensions probed');
  }

  Iterable<String> origins() => reported.map((f) => f.origin);

  for (final storage in [_Storage.outage, _Storage.refused]) {
    testWidgets('storage ${storage.name}: the failed read is recorded, once',
        (t) async {
      await openPhotos(t, storage);
      expect(origins(), ['intake.photos.loadExisting'],
          reason: 'THE defect: a failed read of stored photos was taken as '
              '"no photo" and recorded nowhere');
      await t.pumpWidget(const SizedBox());
    });
  }

  // M18 · review_post PL-7: a probe that failed after the member signed out
  // (or another signed in) was recorded as an outage. The account is checked
  // first in the catch, as it is after a probe that answered. Source order,
  // not behaviour: this file's one signed-in session is shared by every case,
  // and signing it out here would make the file order-dependent (PT-6). The
  // same ordering is proved by behaviour on the coach page
  // (m18_coach_photo_sign_failure_recorded_test.dart, "another account").
  // Not mocked. HOW TO SEE IT FAIL: failfirst/m18_post_pl7_intake_prefix.log.
  test('a failed probe checks the account before it is recorded', () {
    final src =
        File('lib/features/onboarding/presentation/intake_flow_screen.dart')
            .readAsStringSync();
    final load = src.indexOf('Future<void> _loadExistingPhotos()');
    expect(load, isNot(-1), reason: 'premise');
    final catchAt = src.indexOf('} catch (e, st) {', load);
    final report =
        src.indexOf("reportError('intake.photos.loadExisting'", load);
    expect(catchAt, greaterThan(load), reason: 'premise: the probe catch');
    expect(report, greaterThan(catchAt), reason: 'premise: it reports');
    expect(
        src
            .substring(catchAt, report)
            .contains('auth.currentUser?.id != uid) return;'),
        isTrue,
        reason: 'the account check comes before the report');
  });

  testWidgets('control: no photo stored ("not found") records nothing',
      (t) async {
    await openPhotos(t, _Storage.notFound);
    expect(origins(), isNot(contains('intake.photos.loadExisting')));
    await t.pumpWidget(const SizedBox());
  });
}
