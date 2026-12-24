import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 26 · W4 · EA-I4-08 ratchet (REVIEW_W1 F8; TRIAGE_M26 §2 "a ratchet
// test (baseline = remaining heuristic count, may only go down)").
//
// A selectable control drawn as a bare GestureDetector / InkWell says to a
// screen reader neither that it is a button nor whether it is chosen. W1 and
// W4 fixed their sites one by one (each with its own widget test); this
// stops a NEW one from shipping unseen.
//
// The scan is TRIAGE_M26's heuristic, as it was run (scratchpad
// sel_scan.py), ported as is: in lib/**/presentation and lib/**/widgets, a
// GestureDetector( or InkWell( whose next 22 lines branch on a selection
// (`sel ?`, `isSelected ?`, `active ?`, `== x ?` …) and where neither those
// lines nor the 8 above say `selected:`, `checked:` or `toggled:`. It
// over-counts (a `== null ?` in a plain button is a hit) and cannot see a
// Semantics a caller puts around the control, so the number is a ceiling,
// not a list of defects: it may only go down.
//
// Pinned at the count after M26 · W4 (TRIAGE counted 61 at M26 start; 49
// after W1; W4 fixed 25 member and intake sites). Fixing one: lower the pin
// to the new count. Never raise it: give the new control its flags instead
// (MergeSemantics(Semantics(button: true, selected: …, child: …)), as the
// W4 sites do).
//
// HOW TO SEE IT FAIL: the W4 lib files from cplus-run/mission26/impl/W4/
// before/ (logs/EA08_ratchet_before.log: 49 > 24).

const _pinned = 24;

final _selection = RegExp(
    r"\b(\w*[sS]elected|active|isActive|sel|on|chosen|picked|isOn|checked|"
    r"current|isCurrent|selectedNow|isPicked|isChosen|isDone|done|answer|yes)"
    r"\b\s*\?|(==\s*[_\w\.']+\s*\?)");
final _control = RegExp(r'\b(GestureDetector|InkWell)\(');
final _flagged = RegExp(r'\b(selected|checked|toggled)\s*:');

/// Every hit in [source] (1-based line numbers).
List<int> scan(String source) {
  final lines = source.split('\n');
  final hits = <int>[];
  for (var i = 0; i < lines.length; i++) {
    if (!_control.hasMatch(lines[i])) continue;
    final end = i + 22 > lines.length ? lines.length : i + 22;
    final span = lines.sublist(i, end).join('\n');
    final pre = lines.sublist(i - 8 < 0 ? 0 : i - 8, i).join('\n');
    if (!_selection.hasMatch(span)) continue;
    if (_flagged.hasMatch('$span\n$pre')) continue;
    hits.add(i + 1);
  }
  return hits;
}

void main() {
  group('the scan itself', () {
    test('a choice with no flags is a hit', () {
      expect(scan('''
final sel = _type == t;
return GestureDetector(
  onTap: () => setState(() => _type = t),
  child: Container(color: sel ? a : b),
);'''), [2]);
    });

    test('an InkWell branching on `== x ?` is a hit', () {
      expect(scan('''
InkWell(
  onTap: go,
  child: Text(x, style: s == mode ? a : b),
)'''), [1]);
    });

    test('the same choice given `selected:` above it is not', () {
      expect(scan('''
final sel = _type == t;
return MergeSemantics(child: Semantics(button: true, selected: sel,
  child: GestureDetector(
  onTap: () => setState(() => _type = t),
  child: Container(color: sel ? a : b),
)));'''), isEmpty);
    });

    test('a check box given `checked:` is not', () {
      expect(scan('''
return Semantics(checked: checked, child: GestureDetector(
  onTap: () => onChanged(!checked),
  child: Icon(checked ? on : off),
));'''), isEmpty);
    });

    test('a control that draws no selection is not', () {
      expect(scan('''
return GestureDetector(
  onTap: go,
  child: const Text('Go'),
);'''), isEmpty);
    });

    test('a flag further than 8 lines above does not count', () {
      expect(scan('''
Semantics(selected: x, child: a);
1
2
3
4
5
6
7
8
return GestureDetector(onTap: go, child: Container(color: sel ? a : b));'''),
          [10]);
    });
  });

  test(
      'EA-I4-08 ratchet: unflagged selectable controls in lib never exceed '
      'the pin ($_pinned)', () {
    final hits = <String>[];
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
      for (final line in scan(f.readAsStringSync())) {
        hits.add('${f.path}:$line');
      }
    }
    expect(hits.length, lessThanOrEqualTo(_pinned),
        reason: 'A selectable control without `selected:` / `checked:` was '
            'added (EA-I4-08). Give it MergeSemantics(Semantics(button: '
            'true, selected: …)) as the W4 sites do; never raise the pin. '
            'Hits now:\n${hits.join('\n')}');
  });
}
