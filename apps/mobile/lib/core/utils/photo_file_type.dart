import 'package:image_picker/image_picker.dart';

/// A picked photo's extension: from its name, else its type, else jpg.
///
/// M17 · CN-7 (as `ProgressScreen._photoExt`, was `_baselineExt`); shared in
/// M24 · PS-I4-02 so the chat photo send uses the same rule. Never from
/// `XFile.path`: on web that is a `blob:` URL, and a path with no extension
/// made the path itself the "extension" -- the type did not parse and the
/// photo was not stored.
String pickedPhotoExt(XFile f) {
  const known = ['jpg', 'jpeg', 'png', 'heic', 'webp'];
  final name = f.name.toLowerCase();
  if (name.contains('.')) {
    final e = name.split('.').last;
    if (known.contains(e)) return e;
  }
  final m = (f.mimeType ?? '').toLowerCase();
  if (m.contains('png')) return 'png';
  if (m.contains('webp')) return 'webp';
  if (m.contains('heic')) return 'heic';
  return 'jpg';
}

/// The MIME type of an extension from [pickedPhotoExt]. (`image/$ext` sent a
/// .jpg as `image/jpg`, which is not a type.)
String photoMimeOf(String ext) => ext == 'png'
    ? 'image/png'
    : ext == 'webp'
        ? 'image/webp'
        : ext == 'heic'
            ? 'image/heic'
            : 'image/jpeg';

/// A picked photo's extension where which kinds are allowed is still the
/// owner's question (PS-X2-F3: the avatar and the exercise cover). A plain
/// extension at the end of the name (letters, digits, `-` and `_`) is kept,
/// lower-cased, as these uploads always did, whether or not it is a known
/// photo kind (a .bmp, .avif, .heif, .gif or .x-png stays itself, not .jpg);
/// anything else (`a.jpg#2`, or no extension at all) is decided by
/// [pickedPhotoExt]. The gallery, chat and intake keep [pickedPhotoExt]
/// itself (M25 · FIX6 · M25-FIN-01). M26 · W3 (REVIEW_FIX6 F2): `-` and `_`
/// count as plain, as the M25 start kept them (FIX6 had folded them to jpg).
String pickedPhotoExtKeepingPlain(XFile f) {
  final name = f.name.toLowerCase();
  if (name.contains('.')) {
    final e = name.split('.').last;
    if (isPlainExt(e)) return e;
  }
  return pickedPhotoExt(f);
}

/// A plain extension, as [pickedPhotoExtKeepingPlain] takes it from a
/// lower-cased name: letters, digits, `-`, `_` (no `.`, `/`, `#`, `~`, `+`,
/// `%`, space or non-ASCII character).
final _plainExt = RegExp(r'^[a-z0-9_-]+$');

/// Whether [ext] is a plain extension ([_plainExt]; lower-case only, so pass
/// it lower-cased). M27 · B5 · D-16: the one definition, also used by the
/// exercise video upload (`CustomExerciseService.uploadVideo`), which spelled
/// the same pattern a second time.
bool isPlainExt(String ext) => _plainExt.hasMatch(ext);

/// The MIME type sent for an extension from [pickedPhotoExtKeepingPlain]: a
/// known photo kind's real type ([photoMimeOf]; `image/jpg` is not one), any
/// other plain extension `image/<ext>`, as these uploads always sent it
/// (M25 · FIX6 · M25-FIN-01, pending PS-X2-F3).
String photoMimeKeepingPlain(String ext) =>
    const ['jpg', 'jpeg', 'png', 'webp', 'heic'].contains(ext) ||
            !isPlainExt(ext)
        ? photoMimeOf(ext)
        : 'image/$ext';
