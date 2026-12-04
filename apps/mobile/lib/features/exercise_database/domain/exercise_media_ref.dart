// Which exercise media URLs the app shows, and the server copy an exercise
// binds to (migrations 210 and 224; review 4 RV4-1, reviewer R2-1, owner item
// OD-43).
//
// The server (210 rule 1) refuses to STORE a reference into storage that is not
// the exercise's own canonical object -- but rows written before 210 are not
// rewritten, and the app must never show such a row's media either. The rule
// here mirrors 210 and 224 so the two agree:
//
//   * a URL that does not look like Supabase Storage (no "/storage/v1/" and no
//     "exercise-media/" anywhere, in the text as written or once decoded) is
//     an OUTSIDE URL. Whether those may be published is owner item OD-32/OD-S7,
//     so it is not judged here;
//   * a storage-looking URL is shown only when, character for character, it is
//     <origin>/storage/v1/(object|render/image)/(public|sign|authenticated)/
//     exercise-media/ followed by
//       exercises/<this exercise id>/<file>              (an upload), or
//       published/<this exercise id>/<version>/<file>    (a server copy, 224)
//     with file = [A-Za-z0-9][A-Za-z0-9._-]*, an optional query string, and --
//     when the project origin is known -- that exact origin. No other bucket,
//     exercise, host, sub-folder, %-escape, dot segment, backslash or case.
//
// Pure: no Supabase, no Flutter.

class ExerciseMediaRef {
  ExerciseMediaRef._();

  static const _file = r'[A-Za-z0-9][A-Za-z0-9._-]{0,254}';
  static const _route =
      r'/storage/v1/(?:object|render/image)/(?:public|sign|authenticated)/exercise-media/';
  static final _storageLike =
      RegExp(r'/storage/v1/|exercise-media/', caseSensitive: false);
  static final _uuid = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  static final _origin = RegExp(r'^https?://[^/\s"?#@\\]+$');

  /// The project origin (scheme + host) the app is built against, e.g.
  /// `https://<ref>.supabase.co`, or null when it is not a plain origin.
  static String? originOf(String? supabaseUrl) {
    if (supabaseUrl == null) return null;
    var o = supabaseUrl.trim();
    while (o.endsWith('/')) {
      o = o.substring(0, o.length - 1);
    }
    return _origin.hasMatch(o) ? o : null;
  }

  /// Whether [url] looks like Supabase Storage at all -- as written, or after
  /// the decoding a URL consumer applies (percent-escapes, backslash, tab/CR/LF).
  static bool looksLikeStorage(String url) {
    if (_storageLike.hasMatch(url)) return true;
    var t = url.replaceAll(RegExp(r'[\t\r\n]'), '').replaceAll(r'\', '/');
    for (var i = 0; i < 8; i++) {
      final d = _decodeOnce(t);
      if (d == t) break;
      t = d;
    }
    try {
      // Dot segments ("/./", "x/../") resolved as a URL consumer would.
      t = Uri.parse(t).normalizePath().toString();
    } catch (_) {
      return true; // cannot be read as a URL: never shown as an outside URL
    }
    t = t.replaceAllMapped(RegExp(r'([^:/])//+'), (m) => '${m[1]}/');
    return _storageLike.hasMatch(t);
  }

  static String _decodeOnce(String s) => s.replaceAllMapped(
      RegExp(r'%([0-9A-Fa-f]{2})'),
      (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)));

  static RegExp _canonical(String exerciseId, String? origin) {
    final o = origin == null ? r'https?://[^/\s"?#@\\]+' : RegExp.escape(origin);
    return RegExp('^$o$_route'
        '(?:exercises/$exerciseId/$_file|published/$exerciseId/[A-Za-z0-9-]{1,64}/$_file)'
        r'(?:\?[^#\s"]*)?$');
  }

  /// True when [url] may be shown as media of exercise [exerciseId].
  static bool displayable(String? url, String exerciseId, {String? origin}) {
    if (url == null || url.isEmpty) return false;
    if (!looksLikeStorage(url)) return true; // outside URL: OD-32/OD-S7
    if (!_uuid.hasMatch(exerciseId)) return false;
    return _canonical(exerciseId, origin).hasMatch(url);
  }

  /// True when [url] is a server-made, immutable copy of the exercise's own
  /// media (migration 224): `.../exercise-media/published/<id>/<version>/<file>`.
  static bool isBoundCopy(String? url, String exerciseId, {String? origin}) =>
      url != null &&
      _uuid.hasMatch(exerciseId) &&
      displayable(url, exerciseId, origin: origin) &&
      url.contains('/exercise-media/published/$exerciseId/');

  /// The object name `exercises/<id>/<file>` of an upload of exercise
  /// [exerciseId], or null when [url] is anything else (only an upload can be
  /// bound).
  static String? uploadedObjectName(String? url, String exerciseId,
      {String? origin}) {
    if (url == null || !displayable(url, exerciseId, origin: origin)) {
      return null;
    }
    final m = RegExp('exercise-media/(exercises/$exerciseId/$_file)(?:\\?|\$)')
        .firstMatch(url);
    return m?.group(1);
  }
}
