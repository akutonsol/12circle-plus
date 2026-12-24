import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 27 · B7 · D-19 (M26-TIA-5, W4 F4). The EA-I4-08 ratchet
// (unit/m26_w4_ea08_selectable_semantics_ratchet_test.dart:135) pins a COUNT
// (`lessThanOrEqualTo(24)`): one site fixed and a new one added in the same
// change keeps the count and passes. This pins the LIST: every current hit,
// by file and by the declaration that encloses it (class, mixin, extension,
// enum or top-level function; not by line, so an edit above a site does not
// move it). A new hit anywhere, or a hit moved to another declaration, fails
// here; so does a fixed one, until its row is removed below (then lower the
// M26 pin too). The M26 ratchet is not changed.
//
// The scan is the M26 ratchet's, as it is (its regexes and windows copied
// here; the self-test at the end checks they still agree with that file).
//
// HOW TO SEE IT FAIL: the `d_fix_one_add_one` mutant (B7
// logs/mut_d_fix_one_add_one.log): in nutrition_screen.dart one
// _NutritionScreenState hit is flagged (`selected:`) and the
// _AddMealSheetState meal-type chip's `selected:` dropped. 24 stays 24: the
// M26 ratchet passes it; this test fails. (B9 · REVIEW_B7 F2: this named
// home_screen.dart's _HomeTile, where no mutant was run.)

final _selection = RegExp(
    r"\b(\w*[sS]elected|active|isActive|sel|on|chosen|picked|isOn|checked|"
    r"current|isCurrent|selectedNow|isPicked|isChosen|isDone|done|answer|yes)"
    r"\b\s*\?|(==\s*[_\w\.']+\s*\?)");
final _control = RegExp(r'\b(GestureDetector|InkWell)\(');
final _flagged = RegExp(r'\b(selected|checked|toggled)\s*:');

final _type = RegExp(r'^(?:abstract |final |sealed |base |interface )*'
    r'(?:class|mixin|extension|enum)\s+(\w+)');
final _function = RegExp(
    r'^(?!import|export|part|library|typedef)[A-Za-z_][\w<>?, \[\]]*?\b(\w+)\s*[(<]');

/// The declaration at column 0 that encloses line [i] of [lines].
String enclosing(List<String> lines, int i) {
  for (var j = i; j >= 0; j--) {
    final type = _type.firstMatch(lines[j]);
    if (type != null) return type.group(1)!;
    final fn = _function.firstMatch(lines[j]);
    if (fn != null) return '${fn.group(1)}()';
  }
  return '?';
}

/// Every hit in [source], as the declaration that encloses it.
List<String> sites(String source) {
  final lines = source.split('\n');
  final hits = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (!_control.hasMatch(lines[i])) continue;
    final end = i + 22 > lines.length ? lines.length : i + 22;
    final span = lines.sublist(i, end).join('\n');
    final pre = lines.sublist(i - 8 < 0 ? 0 : i - 8, i).join('\n');
    if (!_selection.hasMatch(span)) continue;
    if (_flagged.hasMatch('$span\n$pre')) continue;
    hits.add(enclosing(lines, i));
  }
  return hits;
}

const _f = 'lib/features';

/// The 24 hits after M26 · W4 and M27 (the lead's `usable` rename in intake
/// removed a false positive). One row per hit: a declaration with two hits
/// is listed twice.
const _pinned = <String>[
  '$_f/action_items/presentation/assign_action_item_sheet.dart :: _AssignSheetState',
  '$_f/activity/presentation/activity_screen.dart :: _WaterTrackerCard',
  '$_f/challenges/presentation/widgets/challenge_card.dart :: ChallengeCard',
  '$_f/checkins/presentation/checkin_screen.dart :: _ApptCard',
  '$_f/checkins/presentation/daily_checkin_screen.dart :: _GradientBtn',
  '$_f/coach/presentation/coach_video_response_screen.dart :: _ActionBtn',
  '$_f/coach/presentation/continuous_coaching_screen.dart :: _State',
  '$_f/dashboard/presentation/widgets/water_tracker_card.dart :: WaterTrackerCard',
  '$_f/exercise_database/presentation/exercise_content_center_screen.dart :: _State',
  '$_f/exercise_database/presentation/exercise_content_center_screen.dart :: _State',
  '$_f/exercise_database/presentation/widgets/exercise_category_card.dart :: ExerciseCategoryCard',
  '$_f/exercise_database/presentation/widgets/exercise_filter_bar.dart :: ExerciseFilterBar',
  '$_f/exercise_database/presentation/widgets/exercise_filter_bar.dart :: ExerciseFilterBar',
  '$_f/home/presentation/home_screen.dart :: _HomeTile',
  '$_f/home/presentation/home_screen.dart :: _AIInsightCard',
  '$_f/nutrition/presentation/nutrition_screen.dart :: _NutritionScreenState',
  '$_f/nutrition/presentation/nutrition_screen.dart :: _NutritionScreenState',
  '$_f/nutrition/presentation/widgets/ai_scan_view.dart :: _ResultButton',
  '$_f/profile/presentation/integrations_screen.dart :: _IntegrationsScreenState',
  '$_f/progress/presentation/progress_screen.dart :: _ProgressGalleryState',
  '$_f/progress/presentation/widgets/log_weight_sheet.dart :: _LogWeightSheetState',
  '$_f/qa/presentation/qa_center_screen.dart :: _QaCenterScreenState',
  '$_f/vendor/presentation/event_agenda_screen.dart :: _SessionEditorSheetState',
  '$_f/workout/presentation/widgets/week_row_tile.dart :: WeekRowTile',
];

void main() {
  group('the site list itself', () {
    test('a hit is named by the class that encloses it', () {
      expect(sites('''
class _Chip extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final sel = _type == t;
    return GestureDetector(
      onTap: go,
      child: Container(color: sel ? a : b),
    );
  }
}'''), ['_Chip']);
    });

    test('two hits in one class are two rows', () {
      expect(sites('''
class _Bar extends StatelessWidget {
  Widget a() => GestureDetector(onTap: go, child: Text(x, style: on ? s : t));
  Widget b() => InkWell(onTap: go, child: Text(x, style: on ? s : t));
}'''), ['_Bar', '_Bar']);
    });

    test('a hit in a top-level function is named by the function', () {
      expect(sites('''
class _Card {}

Future<void> _showRate(BuildContext context) async {
  await showDialog(builder: (_) => GestureDetector(
    onTap: go,
    child: Icon(i < stars ? a : b, color: active ? c : d),
  ));
}'''), ['_showRate()']);
    });

    test('a flagged control is not a row', () {
      expect(sites('''
class _Chip {
  Widget build() => Semantics(selected: sel, child: GestureDetector(
    onTap: go, child: Container(color: sel ? a : b)));
}'''), isEmpty);
    });

    test('the scan is the M26 ratchet\'s (its patterns, unchanged)', () {
      final m26 =
          File('test/unit/m26_w4_ea08_selectable_semantics_ratchet_test.dart')
              .readAsStringSync();
      final mine = File('test/unit/m27_b7_d19_ea08_site_list_test.dart')
          .readAsStringSync();
      final patterns = mine.substring(mine.indexOf('final _selection = '),
          mine.indexOf("final _flagged = RegExp(r'"));
      expect(patterns, contains('final _control'), reason: 'premise');
      expect(m26, contains(patterns),
          reason: 'the selection and control patterns are the M26 ones');
      expect(
          m26,
          contains(
              r"final _flagged = RegExp(r'\b(selected|checked|toggled)\s*:');"));
      expect(m26, contains('i + 22 > lines.length ? lines.length : i + 22'));
      expect(m26, contains('lines.sublist(i - 8 < 0 ? 0 : i - 8, i)'));
      expect(
          m26,
          contains("f.path.contains('/presentation/') || "
              "f.path.contains('/widgets/')"));
    });
  });

  test(
      'EA-I4-08 site list: the unflagged selectable controls in lib are '
      'exactly the ${_pinned.length} pinned (by file and declaration)', () {
    final now = <String>[];
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) =>
            f.path.endsWith('.dart') &&
            (f.path.contains('/presentation/') || f.path.contains('/widgets/')))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files, isNotEmpty, reason: 'premise: run from apps/mobile');
    for (final f in files) {
      for (final site in sites(f.readAsStringSync())) {
        now.add('${f.path} :: $site');
      }
    }
    final added = [...now];
    for (final p in _pinned) {
      added.remove(p);
    }
    final gone = [..._pinned];
    for (final p in now) {
      gone.remove(p);
    }
    final why = 'a selectable control without `selected:` / `checked:`: '
        'give it MergeSemantics(Semantics(button: true, selected: …)) as the '
        'W4 sites do. Now:\n${now.join('\n')}';
    expect(added, isEmpty, reason: 'ADDED: $why');
    expect(gone, isEmpty,
        reason: 'GONE (fixed, or moved): remove its row here and lower the '
            'M26 pin. Now:\n${now.join('\n')}');
    expect(now.length, _pinned.length);
  });
}
