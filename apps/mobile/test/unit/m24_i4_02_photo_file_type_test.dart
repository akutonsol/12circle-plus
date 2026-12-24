import 'package:circle_fitness/core/utils/photo_file_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

// Mission 24 · Item 4 · PS-I4-02: the picked-photo extension and MIME rule
// the progress gallery has used since M17 CN-7, now shared with the chat
// photo send (core/utils/photo_file_type.dart).
//
// On web `XFile.path` is a `blob:` URL; `name` and `mimeType` are the file's.
// LIMIT: on the VM test runner cross_file's XFile takes its `name` from the
// path's last segment (the `name:` argument is not kept), so a web pick's
// "name differs from path" cannot be built here; the name arm is exercised
// with real file names by test/widget/m24_i4_02_chat_photo_type_test.dart.
// What can be built is a `blob:` path whose type decides.
//
// NOT FAIL-FIRST: the shared functions are new in this change (before it the
// rule was private to ProgressScreen). The fail-first evidence is
// test/widget/m24_i4_02_chat_photo_type_test.dart.

void main() {
  const blob =
      'blob:http://localhost:5000/0d3f9a2c-7b1e-4e43-9d0b-1f2e3a4b5c6d';

  test('a blob: path with no extension: the type decides', () {
    expect(pickedPhotoExt(XFile(blob, mimeType: 'image/png')), 'png');
    expect(pickedPhotoExt(XFile(blob, mimeType: 'image/webp')), 'webp');
    expect(pickedPhotoExt(XFile(blob, mimeType: 'image/heic')), 'heic');
    expect(photoMimeOf(pickedPhotoExt(XFile(blob, mimeType: 'image/png'))),
        'image/png');
  });

  test('neither name nor type known: jpg, image/jpeg', () {
    final f = XFile(blob);
    expect(pickedPhotoExt(f), 'jpg');
    expect(photoMimeOf('jpg'), 'image/jpeg');
  });

  test('a known extension in the name comes before the type', () {
    expect(
        pickedPhotoExt(XFile('/x/IMG_1.HEIC', mimeType: 'image/png')), 'heic');
  });

  test('an unknown extension in the name is not trusted', () {
    expect(pickedPhotoExt(XFile('/x/a.jpg#2')), 'jpg');
    expect(pickedPhotoExt(XFile('/x/a.gif')), 'jpg');
  });

  test('every extension it gives has a real MIME type', () {
    expect({
      for (final e in ['jpg', 'jpeg', 'png', 'heic', 'webp']) e: photoMimeOf(e)
    }, {
      'jpg': 'image/jpeg',
      'jpeg': 'image/jpeg',
      'png': 'image/png',
      'heic': 'image/heic',
      'webp': 'image/webp',
    });
  });
}
