import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 24 · Item 3 · M23-NU-FU-1 (= R2-10): a body photo that is there but
// could not be opened says "Couldn't open" on the member's Progress screen
// and on the coach's client page. The words were two copies: a private
// constant in progress_screen.dart and a repeated literal in
// client_detail_screen.dart, so a change to one would silently leave the
// other behind. They are now one public constant, defined next to
// `progressPhotoMissingMessage` and used by both screens; the text itself is
// unchanged.
//
// A source guard: it reads the two files, so it needs no screen. HOW TO SEE
// IT FAIL: the two files from mission24/impl/I3_GH/before/.
//
// M24 · REVIEW_I3_GH GH-5: the literal check reads only the two photo files
// (it read all of lib/, so another screen that rightly says "Couldn't open"
// about something else failed it), and it also sees the single-quoted form.

/// The words as a literal: double-quoted, and single-quoted (escaped).
const _literals = ['"Couldn\'t open"', r"'Couldn\'t open'"];

/// M25 · W8 · REVIEW_I3_GH2 GH2-R5: the same words with the typographic
/// apostrophe (U+2019), typed as the character or escaped (`\u2019`,
/// `\u{2019}`), in either quote; and the plain apostrophe in either quote,
/// escaped or not. Added to [_literals], which stay as they were.
final _anyApostrophe =
    RegExp(r"""(["'])Couldn(?:'|\\'|\u2019|\\u2019|\\u\{2019\})t open\1""");
const _definition = 'const progressPhotoCouldntOpenMessage = "Couldn\'t open";';
const _progress = 'lib/features/progress/presentation/progress_screen.dart';
const _clientPage =
    'lib/features/dashboard/presentation/client_detail_screen.dart';

/// [path]'s lines that are code (a whole-line comment is not).
List<String> _code(String path) => [
      for (final l in File(path).readAsLinesSync())
        if (!l.trimLeft().startsWith('//')) l,
    ];

void main() {
  test('the words are defined once, public, and unchanged', () {
    final defs = _code(_progress).where((l) => l.trim() == _definition);
    expect(defs, hasLength(1),
        reason: 'THE defect (FU-1): a private copy per screen; one public '
            'definition next to progressPhotoMissingMessage');
  });

  test('neither photo screen repeats the words as a literal', () {
    final copies = <String>[];
    for (final path in const [_progress, _clientPage]) {
      final lines = _code(path);
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        if ((_literals.any(l.contains) || _anyApostrophe.hasMatch(l)) &&
            l.trim() != _definition) {
          copies.add('$path: ${l.trim()}');
        }
      }
    }
    expect(copies, isEmpty,
        reason: 'THE defect (FU-1): the coach tile repeated the literal');
  });

  test('M25 GH2-R5: the literal check sees every apostrophe and escape', () {
    for (final copy in const [
      r"""'Couldn\'t open'""",
      r'''"Couldn't open"''',
      r'''"Couldn\'t open"''',
      "'Couldn\u2019t open'",
      '"Couldn\u2019t open"',
      r"""'Couldn\u2019t open'""",
      r'''"Couldn\u{2019}t open"''',
    ]) {
      expect(_anyApostrophe.hasMatch("  Text($copy),"), isTrue,
          reason: 'not seen: $copy');
    }
    expect(_anyApostrophe.hasMatch("'Couldn\u2019t open your photo'"), isFalse,
        reason: 'other wording that starts the same is not this text');
  });

  test("the coach's photo tile uses the shared words", () {
    final uses = _code(_clientPage).where((l) =>
        l.contains('progressPhotoCouldntOpenMessage') &&
        !l.trimLeft().startsWith('show ') &&
        !l.trimLeft().startsWith('import '));
    expect(uses.length, greaterThanOrEqualTo(2),
        reason: 'the failed-sign tile and the failed-load tile');
    expect(_code(_progress).join('\n'), isNot(contains('_couldntOpen')),
        reason: 'no private copy left');
  });
}
