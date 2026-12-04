import '../../workout/domain/library_match.dart' show normalizeExerciseName;
import '../data/models/exercise_detail_model.dart';

/// What the exercise lists do with a built-in (bundled Dart) exercise that the
/// database library also has. OD-34 -- retiring or merging the 46-item built-in
/// list is an OWNER decision, so this is a variant, not a choice:
///
///  * [showBoth] (today's behaviour, the default until the owner decides):
///    both are listed. 34 of the 46 built-in entries have a library row with
///    the same name (docs/exercise_content/builtin_library_mapping.csv), so
///    those 34 appear twice.
///  * [preferLibrary]: the library row is listed and the built-in twin is
///    hidden. The built-in entry's text (instructions, cues -- shipped in code,
///    never reviewed in the content pipeline) is then not shown; the library
///    row's own content is (601 of 621 library rows have none).
///  * [preferBuiltIn]: the built-in entry is listed and the library twin is
///    hidden -- its media, coach focus and review state are then not reachable
///    from the list.
enum BuiltInDuplicatePolicy { showBoth, preferLibrary, preferBuiltIn }

/// OD-34 default: unchanged behaviour. Change only on the owner's decision.
const kBuiltInDuplicatePolicy = BuiltInDuplicatePolicy.showBoth;

/// Built-in and library exercises in one list, de-duplicated by id (as both
/// screens always did) and, unless [policy] is [BuiltInDuplicatePolicy.showBoth],
/// by name -- the app's exact-after-normalising rule ([normalizeExerciseName]),
/// nothing looser. [first] is listed before [second], as each screen chose.
List<ExerciseDetail> mergeExerciseLists({
  required List<ExerciseDetail> first,
  required List<ExerciseDetail> second,
  required Set<String> builtInIds,
  BuiltInDuplicatePolicy policy = kBuiltInDuplicatePolicy,
}) {
  final libraryNames = <String>{};
  final builtInNames = <String>{};
  for (final e in [...first, ...second]) {
    (builtInIds.contains(e.id) ? builtInNames : libraryNames)
        .add(normalizeExerciseName(e.name));
  }
  final seen = <String>{};
  final out = <ExerciseDetail>[];
  for (final e in [...first, ...second]) {
    if (!seen.add(e.id)) continue;
    final key = normalizeExerciseName(e.name);
    final isBuiltIn = builtInIds.contains(e.id);
    if (policy == BuiltInDuplicatePolicy.preferLibrary &&
        isBuiltIn && libraryNames.contains(key)) {
      continue;
    }
    if (policy == BuiltInDuplicatePolicy.preferBuiltIn &&
        !isBuiltIn && builtInNames.contains(key)) {
      continue;
    }
    out.add(e);
  }
  return out;
}
