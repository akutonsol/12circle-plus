import 'dart:io';

import 'package:circle_fitness/core/utils/photo_file_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

// Mission 26 · W3 · M25-FIN-01 residual (REVIEW_FIX6 F2): FIX6 kept a
// "plain" extension at the avatar and the exercise cover (and video) as the
// M25 start did, but defined plain as letters and digits only, so an
// extension with `-` or `_` (`a.x-png`, `pic.my_kind`) was treated as junk
// and fell back to jpg / image/jpeg, where the start kept `.x-png` /
// `image/x-png`. Which kinds are allowed is the owner's PS-X2-F3 (§F #8);
// until then the status quo is kept, so plain is now `[a-z0-9_-]+` on the
// lower-cased name (no dot, slash, `#`, `~`, `+`, `%`, space or non-ASCII).
//
// The matrix pins EVERY other input class to what M25 final sends: only the
// `-`/`_` rows differ from M25 final (and they equal the M25 start, proven
// with the start copies in logs/FIN01_status_quo_on_m25_start.log).
// `pickedPhotoExt` / `photoMimeOf` (gallery, chat, intake) are unchanged:
// an `-`/`_` extension is still junk there.
// MOCKED: nothing (an XFile's name is the last segment of its path).
// HOW TO SEE IT FAIL: photo_file_type.dart from
// cplus-run/mission26/impl/W3/before/ (logs/FIN01_before.log).

XFile _file(String name, [String? mime]) =>
    XFile('${Directory.systemTemp.path}/$name', mimeType: mime);

/// (name, picked type, ext kept, type sent) at the avatar and the cover.
const _matrix = <(String, String?, String, String)>[
  // known kinds: unchanged
  ('a.jpg', null, 'jpg', 'image/jpeg'),
  ('a.JPEG', null, 'jpeg', 'image/jpeg'),
  ('a.png', null, 'png', 'image/png'),
  ('a.webp', null, 'webp', 'image/webp'),
  ('a.heic', null, 'heic', 'image/heic'),
  // other plain letters/digits: kept (FIX6), unchanged
  ('a.gif', null, 'gif', 'image/gif'),
  ('scan.BMP', null, 'bmp', 'image/bmp'),
  ('a.svg', null, 'svg', 'image/svg'),
  ('a.x2', null, 'x2', 'image/x2'),
  ('a.x.png', null, 'png', 'image/png'),
  // junk: falls back by pickedPhotoExt, unchanged
  ('a.jpg#2', null, 'jpg', 'image/jpeg'),
  ('a.b c', null, 'jpg', 'image/jpeg'),
  ('a.ñ', null, 'jpg', 'image/jpeg'),
  ('a.', null, 'jpg', 'image/jpeg'),
  ('a.jpg.', null, 'jpg', 'image/jpeg'),
  ('a.x+png', null, 'jpg', 'image/jpeg'),
  ('a.x~png', null, 'jpg', 'image/jpeg'),
  ('a.x%2dpng', null, 'jpg', 'image/jpeg'),
  ('a.x#png', 'image/png', 'png', 'image/png'),
  // no extension: by type, unchanged
  ('IMG_0042', null, 'jpg', 'image/jpeg'),
  ('IMG_0042', 'image/png', 'png', 'image/png'),
  ('IMG_0042', 'image/webp', 'webp', 'image/webp'),
  ('IMG_0042', 'image/heic', 'heic', 'image/heic'),
  ('IMG_0042', 'image/gif', 'jpg', 'image/jpeg'),
];

/// THE residual: `-` / `_` extensions, kept as the M25 start kept them.
const _hyphenUnderscore = <(String, String?, String, String)>[
  ('a.x-png', null, 'x-png', 'image/x-png'),
  ('a.X-PNG', 'image/png', 'x-png', 'image/x-png'),
  ('pic.My_Kind', null, 'my_kind', 'image/my_kind'),
  ('a.-', null, '-', 'image/-'),
  ('a._', null, '_', 'image/_'),
];

void main() {
  group('every other input class: as M25 final', () {
    for (final (name, mime, ext, type) in _matrix) {
      test('"$name" (${mime ?? 'no type'}) -> .$ext, $type', () {
        final e = pickedPhotoExtKeepingPlain(_file(name, mime));
        expect(e, ext);
        expect(photoMimeKeepingPlain(e), type);
      });
    }
  });

  group('THE residual: an extension with - or _ is kept, as the start did', () {
    for (final (name, mime, ext, type) in _hyphenUnderscore) {
      test('"$name" (${mime ?? 'no type'}) -> .$ext, $type', () {
        final e = pickedPhotoExtKeepingPlain(_file(name, mime));
        expect(e, ext,
            reason: 'REVIEW_FIX6 F2: treated as junk, it became jpg');
        expect(photoMimeKeepingPlain(e), type,
            reason: 'REVIEW_FIX6 F2: sent as image/jpeg');
      });
    }
  });

  group('photoMimeKeepingPlain on its own', () {
    for (final (ext, type) in [
      ('x-png', 'image/x-png'),
      ('my_kind', 'image/my_kind'),
      ('bmp', 'image/bmp'),
      ('jpg', 'image/jpeg'),
      ('', 'image/jpeg'),
      ('jpg#2', 'image/jpeg'),
      ('x~png', 'image/jpeg'),
      ('a.b', 'image/jpeg'),
      ('BMP', 'image/jpeg'),
      ('X-PNG', 'image/jpeg'),
    ]) {
      test('"$ext" -> $type', () {
        expect(photoMimeKeepingPlain(ext), type);
      });
    }
  });

  group('unchanged: the gallery / chat / intake rule still folds - and _', () {
    for (final (name, mime, ext) in [
      ('a.x-png', null, 'jpg'),
      ('a.x-png', 'image/png', 'png'),
      ('pic.my_kind', null, 'jpg'),
      ('a.bmp', null, 'jpg'),
      ('a.PNG', null, 'png'),
    ]) {
      test('pickedPhotoExt("$name", ${mime ?? 'no type'}) -> $ext', () {
        expect(pickedPhotoExt(_file(name, mime)), ext);
        expect(photoMimeOf(ext), ext == 'png' ? 'image/png' : 'image/jpeg');
      });
    }
    test('photoMimeOf folds any other extension to image/jpeg', () {
      expect(photoMimeOf('x-png'), 'image/jpeg');
      expect(photoMimeOf('my_kind'), 'image/jpeg');
    });
  });
}
