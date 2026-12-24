// Storage path rules shared by the app's single-object signers.
//
// Pure Dart on purpose (no Supabase or Flutter import): chat_media_path.dart
// uses it and must stay a pure, directly parsable contract.

/// M26 · W3 · M25-FIN-04: true when [segment] is one storage path segment
/// that a URL parse leaves exactly as it is: only letters, digits, `_`, `-`
/// and `.` (RFC 3986 unreserved characters, `~` left out; no `%`, `\`, `?`,
/// `#`, `;`, space, control or non-ASCII character), never empty, and not
/// starting with `.` (so never `.` or `..`).
///
/// Why: storage_client signs one object at `'$url/object/sign/$bucket/$path'`
/// through `Uri.parse`, which decodes `%2e` to `.`, turns `\` into `/` and
/// then removes dot segments; so a path checked as a string could sign
/// another object (M25 · FIX4b F1/F2, TIDY3). A path whose every segment
/// passes is sent byte for byte: the object signed is the path checked.
///
/// Only the segment rule is shared. Each caller keeps its own path shape
/// (the coach's client page `_inClientFolder`, `ChatMediaPath.belongsTo`,
/// the coach voice signer `_signsAsChecked`). Do not widen the rule (for
/// example to `~`) without re-checking every caller.
bool isUrlStableSegment(String segment) => _urlStable.hasMatch(segment);

final _urlStable = RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]*$');

/// M26 · FOLLOW3 · M26-W3R-F1: true when [text], inside an object key, can
/// change which object the upload names: `\` and `/` are separators once
/// parsed, `?` and `#` end the path, and `%` starts an escape (`%2e%2e` is
/// `..`). [Uri.parse] only percent-encodes every other character (control
/// characters, tab, newline and space included), which the server decodes back
/// to the key as given. m26_follow3_upload_key_path_test.dart checks every
/// code point against storage_client's public URL (the same `Uri.parse` of the
/// same string as its upload): up to U+2FFF in several places, above that mid
/// string only. The upload request itself is checked for U+0000 to U+02FF and
/// a set of look-alikes, mid string.
///
/// Narrower than [isUrlStableSegment] on purpose: for an upload whose key may
/// keep other characters (the coach's transformation photo, `.j^g`).
bool changesUploadPath(String text) => _pathChanging.hasMatch(text);

final _pathChanging = RegExp(r'[\\/%#?]');

/// M26 · W3 · M25-FIN-04: how long a storage URL the app signs for 3600 s is
/// shown before it is signed again: ten minutes before the hour is up
/// (M23 · D-09, the chat's `_resignAfter`; M25 · PS-I4-14, Body Progress,
/// intake and the coach's client page). Must stay below the 3600 s the URLs
/// are signed for.
const signedUrlReSignAfter = Duration(minutes: 50);
