import '../../../core/utils/finite_number.dart';

/// Which exercise a logged set is, for records, progress and the logged-exercise
/// list (OD-34 foundation, migration 227).
///
/// A `workout_set_logs` row names its exercise in free text (`exercise_name`)
/// and, from migration 227 on, also carries `library_exercise_id` -- the
/// library row the database resolved it to (exact name, or the same
/// normalisation as `normalizeExerciseName`; an ambiguous or unknown name gets
/// none). Grouping by name alone split one exercise in two ("Push Up" and
/// "Push-Up" were two records) and could not tell apart two exercises that
/// happen to share a name.
///
/// The rule, applied to the rows of ONE member:
///  * a row with a key belongs to that key;
///  * a row without one (written before 227, or by a database without it)
///    joins the key its exact name is logged under elsewhere -- but only when
///    that name maps to exactly ONE key in these rows;
///  * otherwise it is grouped by its exact name, as before.
/// Every row lands in exactly one group, so nothing is counted twice.
const kLibraryExerciseId = 'library_exercise_id';

final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false);

/// True when [s] is shaped like a library row id (a uuid). The app's
/// `Exercise.id` can also be a bundled id ('ch1') or an instance id.
bool isLibraryId(String? s) => s != null && _uuid.hasMatch(s.trim());

String? libraryKeyOf(Map row) {
  final v = row[kLibraryExerciseId];
  return (v is String && v.trim().isNotEmpty) ? v.trim() : null;
}

/// The group each row belongs to, by the rule above. Keys are either
/// `key:<uuid>` or `name:<exact name>`.
List<String> exerciseGroupKeys(List<Map> rows) {
  final keysByName = <String, Set<String>>{};
  for (final r in rows) {
    final k = libraryKeyOf(r);
    final n = r['exercise_name'] as String? ?? '';
    if (k != null) keysByName.putIfAbsent(n, () => {}).add(k);
  }
  return [
    for (final r in rows)
      () {
        final k = libraryKeyOf(r);
        if (k != null) return 'key:$k';
        final n = r['exercise_name'] as String? ?? '';
        final ks = keysByName[n];
        if (ks != null && ks.length == 1) return 'key:${ks.first}';
        return 'name:$n';
      }(),
  ];
}

/// One entry per exercise: the heaviest confirmed set. `exercise_name` is the
/// name on that set (what the member wrote when they lifted it);
/// `library_exercise_id` is the key, or null for a name-only group.
/// Sorted heaviest first, as the screens show them.
List<Map<String, dynamic>> personalRecordsByIdentity(List<Map> rows) {
  final groups = exerciseGroupKeys(rows);
  final best = <String, Map<String, dynamic>>{};
  for (var i = 0; i < rows.length; i++) {
    final r = rows[i];
    // M24 · M23-NF-04: NaN/+Infinity pass the read's `weight_kg > 0` and
    // arrive as strings; `as num?` threw and every record was lost. A weight
    // that is not a finite number is skipped, as a missing one.
    final w = finiteNumberOrNull(
        r['weight_kg'], 'workout_set_logs.weight_kg ${r['id']}');
    if (w == null) continue;
    final g = groups[i];
    final cur = best[g];
    if (cur == null || w > (cur['weight_kg'] as double)) {
      best[g] = {
        'exercise_name': r['exercise_name'] as String? ?? '',
        'weight_kg': w,
        'reps': r['reps'],
        kLibraryExerciseId: g.startsWith('key:') ? g.substring(4) : null,
      };
    }
  }
  return best.values.toList()
    ..sort((a, b) => (b['weight_kg'] as double).compareTo(a['weight_kg'] as double));
}

/// One display name per exercise the member has logged: the name used on the
/// most rows of that exercise (ties: alphabetical), sorted A to Z. Two
/// spellings of one keyed exercise are listed once.
List<String> loggedExerciseNamesByIdentity(List<Map> rows) {
  final groups = exerciseGroupKeys(rows);
  final counts = <String, Map<String, int>>{};
  for (var i = 0; i < rows.length; i++) {
    final n = rows[i]['exercise_name'] as String? ?? '';
    final c = counts.putIfAbsent(groups[i], () => {});
    c[n] = (c[n] ?? 0) + 1;
  }
  final names = [
    for (final c in counts.values)
      (c.entries.toList()
            ..sort((a, b) => b.value != a.value
                ? b.value.compareTo(a.value)
                : a.key.compareTo(b.key)))
          .first
          .key,
  ]..sort();
  return names;
}

/// The rows of [rows] that are the same exercise as [exerciseName]: its key's
/// group when the name belongs to a keyed group, else its exact name.
List<Map> rowsOfExercise(List<Map> rows, String exerciseName) {
  final groups = exerciseGroupKeys(rows);
  final mine = <String>{
    for (var i = 0; i < rows.length; i++)
      if ((rows[i]['exercise_name'] as String? ?? '') == exerciseName) groups[i],
  };
  if (mine.isEmpty) return const [];
  return [
    for (var i = 0; i < rows.length; i++)
      if (mine.contains(groups[i])) rows[i],
  ];
}
