import 'dart:io';

import 'package:circle_fitness/core/utils/storage_path_segment.dart';
import 'package:flutter_test/flutter_test.dart';

import 'm26_w3_fin04_chat_segment_contract_test.dart'
    show acceptedSegments, refusedSegments;

// Mission 26 · W3 · M25-FIN-04: the one URL-parse-stable segment rule
// (lib/core/utils/storage_path_segment.dart), shared by the coach's client
// page, the chat bubble and the coach voice signer, and the one re-sign age
// for 3600 s signed URLs. The callers' own path shapes stay in their files
// (pinned by m26_w3_fin04_{chat,client_photo,voice}_segment_contract_test,
// which ran unchanged before and after the move).
// MOCKED: nothing (pure; plus a source read for "one copy only").

void main() {
  group('isUrlStableSegment: the shared contract', () {
    for (final seg in acceptedSegments) {
      test('accepted: $seg', () {
        expect(isUrlStableSegment(seg), isTrue);
      });
    }
    refusedSegments.forEach((name, seg) {
      test('refused ($name)', () {
        expect(isUrlStableSegment(seg), isFalse);
      });
    });
    test('every printable ASCII character, alone and after a letter', () {
      const allowed = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'
          '0123456789_-';
      for (var c = 0x20; c < 0x7f; c++) {
        final ch = String.fromCharCode(c);
        expect(isUrlStableSegment(ch), allowed.contains(ch),
            reason: 'alone: "$ch"');
        expect(isUrlStableSegment('a$ch'), allowed.contains(ch) || ch == '.',
            reason: 'after a letter: "$ch"');
      }
    });
    test('control characters and a trailing newline are refused', () {
      for (final s in ['a\n', 'a\r', '\u0000', 'a\u007f', 'a ']) {
        expect(isUrlStableSegment(s), isFalse, reason: s.codeUnits.join(','));
      }
    });
    test('premise: an accepted segment is left as it is by a URL parse', () {
      for (final seg in [...acceptedSegments, 'a.', 'a..', '_', '-']) {
        expect(isUrlStableSegment(seg), isTrue, reason: seg);
        final u = Uri.parse('https://h/storage/v1/object/sign/b/x/$seg/y');
        expect(u.path, '/storage/v1/object/sign/b/x/$seg/y', reason: seg);
      }
    });
  });

  group('signedUrlReSignAfter', () {
    test('is 50 minutes: below the 3600 s the URLs are signed for', () {
      expect(signedUrlReSignAfter, const Duration(minutes: 50));
      expect(signedUrlReSignAfter < const Duration(seconds: 3600), isTrue);
    });
  });

  group('one copy only', () {
    final lib = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();

    test('the segment regex is spelled once in lib', () {
      final spellers = [
        for (final f in lib)
          if (f
              .readAsStringSync()
              .contains(r"RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]*$')"))
            f.path,
      ];
      expect(spellers, ['lib/core/utils/storage_path_segment.dart']);
    });

    test('each caller uses the shared rule', () {
      String read(String p) => File(p).readAsStringSync();
      expect(read('lib/features/coach/domain/coach_ecosystem_provider.dart'),
          contains('segments.every(isUrlStableSegment)'));
      expect(read('lib/features/messaging/data/chat_media_path.dart'),
          contains('s.every(isUrlStableSegment)'));
      expect(
          read('lib/features/exercise_database/data/'
              'custom_exercise_service.dart'),
          contains('s.every(isUrlStableSegment)'));
    });

    test('the chat and the client page re-sign with the shared age', () {
      expect(
          File('lib/features/messaging/presentation/chat_screen.dart')
              .readAsStringSync(),
          contains('_resignAfter = signedUrlReSignAfter;'));
      expect(
          File('lib/features/coach/domain/coach_ecosystem_provider.dart')
              .readAsStringSync(),
          contains('_clientPhotosResignAfter = signedUrlReSignAfter;'));
    });

    // M26 · W4 (REVIEW_W3 F6): Body Progress and intake re-sign with the
    // shared age too, and no other 50-minute duration is left in lib.
    // M26 · FOLLOW2 (REVIEW_W4 F5): that sees the same age spelled again. It
    // cannot see a copy of a DIFFERENT age (45 minutes): what keeps the known
    // holders together is that each is pinned to the shared name.
    test('Body Progress and intake re-sign with the shared age', () {
      expect(
          File('lib/features/progress/presentation/progress_screen.dart')
              .readAsStringSync(),
          contains('_resignAfter = signedUrlReSignAfter;'));
      expect(
          File('lib/features/onboarding/presentation/intake_flow_screen.dart')
              .readAsStringSync(),
          contains('_lookAgainAfter = signedUrlReSignAfter;'));
    });

    // M26 · FOLLOW2 (REVIEW_W4 F5): the same age in another unit, with a
    // zero unit before it, or with a trailing comma.
    final fifty = RegExp(r'Duration\(\s*(?:(?:days|hours)\s*:\s*0\s*,\s*)*'
        r'(?:minutes\s*:\s*50|seconds\s*:\s*3000|milliseconds\s*:\s*3000000|'
        r'microseconds\s*:\s*3000000000)\s*,?\s*\)');

    test('every spelling of the 50 minutes is one the check below sees', () {
      for (final s in const [
        'Duration(minutes: 50)',
        'Duration(minutes: 50,)',
        'Duration(\n  minutes: 50,\n)',
        'Duration(seconds: 3000)',
        'Duration(hours: 0, minutes: 50)',
        'Duration(days: 0, hours: 0, seconds: 3000)',
        'Duration(milliseconds: 3000000)',
        'Duration(microseconds: 3000000000)',
      ]) {
        expect(fifty.hasMatch(s), isTrue, reason: s);
      }
      for (final s in const [
        'Duration(minutes: 5)',
        'Duration(minutes: 500)',
        'Duration(seconds: 30000)',
        'Duration(hours: 1, minutes: 50)',
        'Duration(seconds: 3600)',
      ]) {
        expect(fifty.hasMatch(s), isFalse, reason: s);
      }
    });

    test('no other Duration(minutes: 50) is spelled in lib', () {
      final spellers = [
        for (final f in lib)
          if (fifty.hasMatch(f.readAsStringSync())) f.path,
      ];
      expect(spellers, ['lib/core/utils/storage_path_segment.dart']);
    });
  });
}
