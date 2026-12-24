import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'network_failure.dart';

/// The database answered and refused: nothing was written. Anything else —
/// no answer, one with no error code of its own (postgrest then gives the
/// bare HTTP status, e.g. a gateway's 408 or 504), or a code that says the
/// connection or the server went away or broke (PGRST00x, PGRSTX; SQLSTATE
/// 08, 57P, 58, XX, 40003) — says nothing about the write.
///
/// The transformation upload's rule (`CoachBusinessScreen._refused`), shared
/// in M24 · X2b unchanged so the coach voice note uses the same one: an
/// uploaded file is removed after a failed write only when this is true.
bool writeRefused(Object e) =>
    !isNetworkFailure(e) &&
    e is PostgrestException &&
    e.code != null &&
    !_saysNothingAboutTheWrite.hasMatch(e.code!);
final _saysNothingAboutTheWrite = RegExp(r'^(\d{3}|PGRST00\w|'
    r'PGRSTX\w\w|08\w{3}|57P\w{2}|58\w{3}|XX\w{3}|40003)$');
