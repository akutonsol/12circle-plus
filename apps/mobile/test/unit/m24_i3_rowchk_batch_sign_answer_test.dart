import 'package:circle_fitness/core/data/storage_object_missing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 3 · M23-R2-ROWCHK (fixture fidelity): the shared
// RowCheckingPostgrest answered EVERY POST that did not ask for rows with an
// empty 204, including storage's batch sign (`createSignedUrlsResult`, one
// POST to `/storage/v1/object/sign/<bucket>` naming many paths). Storage never
// answers that so: it answers 200 with one entry per path, signed or
// "does not exist". So any screen that signs a batch through this fake (Body
// Progress, the coach's client page) ran on a failed request: a recorded
// failure and "Couldn't open" (the review's note on
// m23_profile_numbers_non_finite_test group 5).
//
// The fake now answers the batch as storage does: a path in
// [RowCheckingPostgrest.signable] is signed, any other is storage-api's
// missing answer ([storageObjectMissingError]). It holds no objects by
// default, so a screen sees "no photo yet", as for a member with none stored.
// The write is still logged, held by `gate`, and refused by the failing
// modes, exactly as before; only the success answer changed.
//
// HOW TO SEE IT FAIL: test/support/row_checking_postgrest.dart from
// mission24/impl/I3_GH/before/ (the batch throws on the empty 204).

const _uid = '00000000-0000-4000-8000-00000000c4c1';

void main() {
  final server = RowCheckingPostgrest(_uid);

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });
  setUp(server.reset);

  Future<List<SignedUrlResult>> sign(List<String> paths) =>
      Supabase.instance.client.storage
          .from('progress-photos')
          .createSignedUrlsResult(paths, 3600);

  test('a batch sign is answered per path: signed, or not there', () async {
    server.signable.add('$_uid/front.jpg');
    final results = await sign(['$_uid/front.jpg', '$_uid/side.jpg']);
    expect(results, hasLength(2));
    final front = results.singleWhere((r) => r.path == '$_uid/front.jpg');
    final side = results.singleWhere((r) => r.path == '$_uid/side.jpg');
    expect(front, isA<SignedUrlSuccess>());
    expect((front as SignedUrlSuccess).signedUrl,
        contains('progress-photos/$_uid/front.jpg'));
    expect(side, isA<SignedUrlFailure>());
    expect(isMissingSignedUrl(side as SignedUrlFailure), isTrue,
        reason: "storage-api's own missing answer");
    expect(server.writes.single,
        startsWith('POST /storage/v1/object/sign/progress-photos'),
        reason: 'still logged as a write, as before');
  });

  test('nothing stored (the default): every path is not there', () async {
    final results = await sign(['$_uid/front.jpg', '$_uid/back.png']);
    expect(results, hasLength(2));
    expect(results.every((r) => r is SignedUrlFailure && isMissingSignedUrl(r)),
        isTrue);
  });

  test('control: a failing mode still fails the request, as before', () async {
    server.mode = WriteMode.serverError;
    await expectLater(sign(['$_uid/front.jpg']), throwsA(anything));
    server.mode = WriteMode.network;
    await expectLater(sign(['$_uid/front.jpg']), throwsA(anything));
  });

  test('control: another write is answered exactly as before', () async {
    final res = await Supabase.instance.client
        .from('user_profiles')
        .update({'first_name': 'A'}).eq('id', _uid);
    expect(res, isNull, reason: '204, no rows asked for');
    expect(server.writes, hasLength(1));
  });
}
