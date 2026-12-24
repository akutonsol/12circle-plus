import 'package:circle_fitness/features/messaging/data/chat_media_path.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 26 · W3 · M25-FIN-04 (REVIEW_FINAL_COMBINED): the URL-parse-stable
// path segment rule was copied in three places (coach_ecosystem_provider
// `_inClientFolder`, chat_media_path `ChatMediaPath.belongsTo`,
// custom_exercise_service `_signsAsChecked`). This file pins the shared
// contract for the chat caller, BEFORE the rule moves into one helper, so the
// move is shown to change nothing (it runs unchanged on BASE and after).
//
// The contract, per segment: only letters, digits, `_`, `-`, `.`; never
// empty; never starting with `.`. So `..`, `.`, `%2e%2e`, a backslash, an
// empty segment (`//`, a leading or trailing `/`), non-ASCII, `%`, space,
// `?`, `#`, `;`, `~` (RFC 3986 unreserved, but NOT allowed: the rule is not
// widened) and a trailing newline are refused; `-x`, `_x`, `x..y` pass.
// Chat's own shape rule stays local: exactly `messages/<c>/<s>/<file>`.
//
// The two sibling callers are pinned the same way, through their own
// requests: m26_w3_fin04_client_photo_segment_contract_test.dart and
// m26_w3_fin04_voice_segment_contract_test.dart.
// MOCKED: nothing (pure).

/// One segment the rule refuses, by class.
const refusedSegments = <String, String>{
  'dot-dot': '..',
  'dot': '.',
  'encoded dot-dot': '%2e%2e',
  'encoded dot-dot (upper)': '%2E%2E',
  'half-encoded dot-dot': '.%2e',
  'leading dot': '.hidden.jpg',
  'backslash': r'a\b.jpg',
  'backslash climb': r'..\x.jpg',
  'empty': '',
  'unicode': 'ä.jpg',
  'percent escape': '%41.jpg',
  'space': 'a b.jpg',
  'query': 'a?b.jpg',
  'fragment': 'a#b.jpg',
  'semicolon': 'a;b.jpg',
  'tilde (not widened)': 'a~b.jpg',
  'trailing newline': 'a.jpg\n',
  'tab': 'a\tb.jpg',
};

/// Segments the rule accepts.
const acceptedSegments = <String>[
  '1700000000000.jpg',
  '-1.jpg',
  '_x',
  'A-b_C.9',
  'x..y',
  'a.b.c',
  '1',
];

String _show(String s) => s.replaceAll('\n', r'\n').replaceAll('\t', r'\t');

void main() {
  const c = '3a1b2c3d-4e5f-4a6b-9c8d-0e1f2a3b4c5d';
  const s = '00000000-0000-4000-8000-00000000c5e1';
  bool belongs(String p) =>
      ChatMediaPath.belongsTo(p, conversationId: c, senderId: s);

  test(
      'premise: every accepted segment is left exactly as it is by a URL '
      'parse', () {
    for (final seg in acceptedSegments) {
      final u = Uri.parse('https://h/storage/v1/object/sign/b/x/$seg/y');
      expect(u.pathSegments.sublist(5), ['x', seg, 'y'], reason: seg);
      expect(u.path, '/storage/v1/object/sign/b/x/$seg/y', reason: seg);
    }
  });

  group('chat: the file segment', () {
    for (final seg in acceptedSegments) {
      test('accepted: ${_show(seg)}', () {
        expect(belongs('messages/$c/$s/$seg'), isTrue);
      });
    }
    refusedSegments.forEach((name, seg) {
      test('refused ($name): ${_show(seg)}', () {
        expect(belongs('messages/$c/$s/$seg'), isFalse);
      });
    });
  });

  group('chat: path shape (stays local)', () {
    test('control: what build() makes belongs', () {
      final p = ChatMediaPath.build(
          conversationId: c,
          uploaderId: s,
          epochMillis: 1700000000000,
          extension: 'jpg');
      expect(belongs(p), isTrue);
    });
    test('leading slash: refused', () {
      expect(belongs('/messages/$c/$s/1.jpg'), isFalse);
    });
    test('trailing slash: refused', () {
      expect(belongs('messages/$c/$s/1.jpg/'), isFalse);
      expect(belongs('messages/$c/$s/'), isFalse);
    });
    test('empty segment in the middle: refused', () {
      expect(belongs('messages/$c//$s/1.jpg'), isFalse);
    });
    test('exactly four segments: three or five are refused', () {
      expect(belongs('messages/$c/1.jpg'), isFalse);
      expect(belongs('messages/$c/$s/x/1.jpg'), isFalse);
    });
    test('first segment must be the namespace', () {
      expect(belongs('Messages/$c/$s/1.jpg'), isFalse);
      expect(belongs('other/$c/$s/1.jpg'), isFalse);
    });
    test('an id that is not URL-stable can match nothing (fail-closed)', () {
      for (final id in ['c%2e', '..', r'c\d', 'ä', '.c']) {
        expect(
            ChatMediaPath.belongsTo('messages/$id/$s/1.jpg',
                conversationId: id, senderId: s),
            isFalse,
            reason: 'conversation $id');
        expect(
            ChatMediaPath.belongsTo('messages/$c/$id/1.jpg',
                conversationId: c, senderId: id),
            isFalse,
            reason: 'sender $id');
      }
    });
    test('empty ids: refused', () {
      expect(
          ChatMediaPath.belongsTo('messages//$s/1.jpg',
              conversationId: '', senderId: s),
          isFalse);
      expect(
          ChatMediaPath.belongsTo('messages/$c//1.jpg',
              conversationId: c, senderId: ''),
          isFalse);
    });
  });
}
