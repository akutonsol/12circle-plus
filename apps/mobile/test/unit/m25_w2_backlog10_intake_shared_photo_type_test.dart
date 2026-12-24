import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 25 · W2 · BACKLOG_ADD#10 (M24 results.json _backlog_add[10];
// REVIEW_M24_COMBINED §6/§10 carry-over).
//
// The intake's Progress Photos step kept its own copy of the picked-photo
// extension rule (`_photoExt`) and an inline extension → MIME map, beside the
// shared ones in core/utils/photo_file_type.dart (`pickedPhotoExt`,
// `photoMimeOf`) that Body Progress and the chat photo send use. The bodies
// were the same, so nothing a member sees or sends changes; what changes is
// that a later fix to the rule reaches the intake too (the two copies could
// drift, and a baseline photo stored under one extension is read by the
// others in a fixed order — PS-I4-01).
//
// Behaviour is pinned by the existing intake photo tests (m24 PS-I4-01, m18
// probe); this guard pins the source: one rule, the shared one.
//
// HOW TO SEE IT FAIL: intake_flow_screen.dart from
// cplus-run/mission25/impl/W2/before/.

const _intake = 'lib/features/onboarding/presentation/intake_flow_screen.dart';

/// An inline copy of `photoMimeOf`'s types, as a string literal, in single
/// or (M25 · FIX6 · M25-FIN-10) double quotes.
final _inlineMime = RegExp(r'''(['"])image/(heic|png|webp|jpeg)\1''');

void main() {
  final src = File(_intake).readAsStringSync();

  test('premise: the intake stores baseline photos', () {
    expect(src, contains('replaceBaselinePhoto('));
  });

  test('no private copy of the extension rule', () {
    expect(RegExp(r'String\s+_photoExt\s*\(').hasMatch(src), isFalse,
        reason: 'THE defect: intake declared its own _photoExt');
  });

  test('the upload takes its extension and MIME type from the shared helper',
      () {
    expect(src, contains("import '../../../core/utils/photo_file_type.dart';"));
    expect(src, contains('pickedPhotoExt(file)'));
    expect(src, contains('photoMimeOf(ext)'));
  });

  test('no inline extension -> MIME map is left', () {
    expect(_inlineMime.hasMatch(src), isFalse,
        reason: 'THE defect: an inline copy of photoMimeOf');
  });

  // M25 · FIX6 · M25-FIN-10: the detector sees a double-quoted literal too.
  test('the inline-MIME detector sees what it looks for', () {
    expect(_inlineMime.hasMatch("'image/png'"), isTrue);
    expect(_inlineMime.hasMatch('"image/png"'), isTrue);
    expect(_inlineMime.hasMatch('"image/jpeg"'), isTrue);
    expect(_inlineMime.hasMatch('photoMimeOf(ext)'), isFalse);
  });
}
