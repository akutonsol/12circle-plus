import 'package:circle_fitness/core/utils/photo_file_type.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

// Mission 24 · X2b · REVIEW_I4_X2 F4: the chat photo send (and the progress
// gallery) take a picked photo's extension from `XFile.name`, never from
// `XFile.path` (`pickedPhotoExt`, core/utils/photo_file_type.dart). On web
// image_picker_for_web builds `XFile(<blob: URL>, name: file.name, mimeType:
// file.type)`: the path is a `blob:` URL and only the name carries the
// extension.
//
// On the VM, cross_file's io XFile drops the `name:` argument and derives
// `name` from the path, so I4_X2's mutant "reads the path, not the name"
// survived there. A subclass whose `name` differs from its path -- the web
// shape -- tells the two apart without a web runner.
//
// NOT FAIL-FIRST: tests only; the rule is already right (I4_X2). The
// evidence is the mutant run: logs/mut_I4-X2b-F4_helper_reads_path.log.
//
// MOCKED: nothing; a hand-built XFile subclass stands in for a web pick.

/// A picked file as image_picker_for_web hands it over: its `name` is the
/// file's own, its path a `blob:` URL (or anything else).
class _WebPick extends XFile {
  _WebPick(super.path, {required this.fileName, super.mimeType});

  final String fileName;

  @override
  String get name => fileName;
}

void main() {
  const blob =
      'blob:http://localhost:5000/0d3f9a2c-7b1e-4e43-9d0b-1f2e3a4b5c6d';

  test('premise: the subclass keeps its own name; a plain VM XFile does not',
      () {
    expect(_WebPick(blob, fileName: 'p.png').name, 'p.png');
    expect(XFile(blob, name: 'p.png').name, isNot('p.png'),
        reason: 'why the subclass is needed on the VM');
  });

  test('a blob: path: the extension comes from the name, with no type', () {
    final f = _WebPick(blob, fileName: 'IMG_0001.PNG');
    expect(pickedPhotoExt(f), 'png');
    expect(photoMimeOf(pickedPhotoExt(f)), 'image/png');
  });

  test('a blob: path: a known extension in the name beats the type', () {
    expect(
        pickedPhotoExt(
            _WebPick(blob, fileName: 'IMG_2.heic', mimeType: 'image/png')),
        'heic');
  });

  test('a path with its own extension: the name still decides', () {
    expect(
        pickedPhotoExt(_WebPick('/cache/scaled_123.jpg', fileName: 'a.webp')),
        'webp');
    expect(
        pickedPhotoExt(_WebPick('/cache/scaled_123.png', fileName: 'b.jpeg')),
        'jpeg');
  });

  test('control: a name with no extension falls back to the type, else jpg',
      () {
    expect(
        pickedPhotoExt(
            _WebPick('/x/y.png', fileName: 'photo', mimeType: 'image/webp')),
        'webp');
    expect(pickedPhotoExt(_WebPick('/x/y.png', fileName: 'photo')), 'jpg');
  });
}
