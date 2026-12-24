import 'package:circle_fitness/features/messaging/data/chat_media_path.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · FIX4b · F2 (REVIEW_FIX4 F2, P3): `ChatMediaPath.belongsTo`
// (PS-I4-18) checked the RAW path string. The chat signs one object at a time
// with storage_client 2.5.6's `createSignedUrl`, whose URL
// (`'$url/object/sign/$bucket/$path'`, storage_file_api.dart:362) goes through
// `Uri.parse` (fetch.dart:81): `%2e` becomes `.`, `\` becomes `/`, and dot
// segments are removed after that. So a message row naming
// `messages/<conv>/<sender>/..\..\<conv2>\<sender2>\<file>` had the right four
// `/`-segments and passed, and the recipient's app signed (and drew in this
// thread, as this sender's) a photo of ANOTHER conversation they are in.
//
// Now every segment must be made of characters a URL parse leaves exactly as
// they are (letters, digits, `_`, `-`, `.`) and must not start with `.`, as
// the coach page's rule (FIX4b · F1). Such a path is sent byte for byte. The
// app's only chat-photo writer (`ChatMediaPath.build`, chat_screen.dart
// `_sendPhoto`: `messages/<uuid>/<uuid>/<epoch ms>.<jpg|jpeg|png|heic|webp>`)
// passes. A refused path is not signed and shows the existing broken-image
// mark (chat_screen.dart `_refusedNotThisThread`, unchanged). No new text.
//
// Pure Dart. HOW TO SEE IT FAIL: chat_media_path.dart from
// cplus-run/mission25/impl/FIX4b/before/ (logs/F2_before.log).

const _conv = '7d3f6e8a-1b2c-4d5e-8f90-123456789abc';
const _uid = '3a1b2c3d-4e5f-4a6b-9c8d-0e1f2a3b4c5d';
const _conv2 = '9e8d7c6b-5a4f-4e3d-8c2b-1a0f9e8d7c6b';
const _uid2 = '0f1e2d3c-4b5a-4968-8776-655443322110';
const _signPrefix = '/storage/v1/object/sign/chat-media/';

/// The URL storage_client sends a single sign to, after its `Uri.parse`.
Uri _parsed(String path) =>
    Uri.parse('https://project.supabase.co$_signPrefix$path');

bool _ours(String path) =>
    ChatMediaPath.belongsTo(path, conversationId: _conv, senderId: _uid);

/// Attack strings that a URL parse moves OUT of `messages/<conv>/<uid>/`.
const _escapes = <String>[
  'messages/$_conv/$_uid/..\\..\\$_conv2\\$_uid2\\1757000000000.jpg',
  'messages/$_conv/$_uid/a\\..\\..\\..\\$_conv2\\$_uid2\\1.jpg',
  'messages/$_conv/$_uid/..\\1757000000000.jpg',
  'messages/$_conv/$_uid/%2e%2e',
  'messages/$_conv/$_uid/%2E%2E',
  'messages/$_conv/$_uid/.%2e',
  'messages/$_conv/$_uid/%2e.',
  'messages/$_conv/$_uid/..',
];

/// Refused too: encoded `/` and `\` (the server decodes them), case and
/// encoding look-alikes, and characters a parse encodes, cuts at or that are
/// not a plain name.
const _alsoRefused = <String>[
  'messages/$_conv/$_uid/..%2f..%2f$_conv2%2f$_uid2%2f1.jpg',
  'messages/$_conv/$_uid/..%5c..%5c$_conv2%5c$_uid2%5c1.jpg',
  'messages/$_conv/$_uid/%2e%2e%5c%2e%2e%5c$_conv2%5c$_uid2%5c1.jpg',
  'MESSAGES/$_conv/$_uid/1.jpg',
  '%6dessages/$_conv/$_uid/1.jpg',
  'messages/7D3F6E8A-1B2C-4D5E-8F90-123456789ABC/$_uid/1.jpg',
  'messages/$_conv/$_uid/1.jpg?x=1',
  'messages/$_conv/$_uid/1#.jpg',
  'messages/$_conv/$_uid/1;.jpg',
  'messages/$_conv/$_uid/ä1.jpg',
  'messages/$_conv/$_uid/1\t.jpg',
  'messages/$_conv/$_uid/1\n.jpg',
  'messages/$_conv/$_uid/1 .jpg',
  'messages/$_conv/$_uid/.1.jpg',
  'messages/$_conv/$_uid/.',
];

void main() {
  test(
      "the app's writer's every shape is this thread's photo, and is sent "
      'byte for byte under messages/<conv>/<sender>/', () {
    for (final ext in ['jpg', 'jpeg', 'png', 'heic', 'webp']) {
      final p = ChatMediaPath.build(
          conversationId: _conv,
          uploaderId: _uid,
          epochMillis: 1757000000000,
          extension: ext);
      expect(_ours(p), isTrue, reason: p);
      final u = _parsed(p);
      expect(u.path, '$_signPrefix$p', reason: 'not rewritten: $p');
      expect(u.pathSegments.sublist(5, 8), ['messages', _conv, _uid],
          reason: p);
      expect(u.pathSegments.sublist(5), p.split('/'), reason: p);
    }
  });

  test('premise: each attack string is sent for another object', () {
    for (final p in _escapes) {
      final s = _parsed(p).pathSegments.sublist(5);
      expect(s.length == 4 && s[1] == _conv && s[2] == _uid, isFalse,
          reason: '$p is sent as ${s.join('/')}');
    }
  });

  for (final p in _escapes) {
    test('THE defect: not this thread\'s photo: $p', () {
      expect(_ours(p), isFalse,
          reason:
              'THE defect: signed as ${_parsed(p).pathSegments.sublist(5).join('/')}');
    });
  }

  for (final p in _alsoRefused) {
    final name = p.replaceAll('\t', r'\t').replaceAll('\n', r'\n');
    test('not this thread\'s photo: $name', () {
      expect(_ours(p), isFalse);
    });
  }

  test('control: another conversation or sender is still refused', () {
    expect(_ours('messages/$_conv2/$_uid/1.jpg'), isFalse);
    expect(_ours('messages/$_conv/$_uid2/1.jpg'), isFalse);
  });
}
