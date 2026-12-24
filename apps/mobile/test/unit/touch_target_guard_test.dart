import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// TAP-G1 — tappables that wrap a fixed box under 44 dp must not multiply.
///
/// ── WHY THIS EXISTS, AND WHY IT IS ONLY A CANDIDATE COUNT ──────────────────
/// `A-G8` ratchets whether an icon control has a **name**. Nothing ratcheted
/// its **size**, and the design package keeps finding the same defect by hand:
///
///   * FIT-058 — *"Tapping the row is the whole interaction"*; the shipped tap
///     target was a 32 × 32 circle;
///   * FIT-100 — *"Toggle is 44px — **the source has 32**."*
///
/// Two anchors, independently, measuring the same 32 px.
///
/// ── WHAT IT DETECTS ────────────────────────────────────────────────────────
/// A `GestureDetector` / `InkWell` / `InkResponse` with an `onTap` whose
/// **immediate** child is a `Container` or `AnimatedContainer` with a fixed
/// `width`/`height` under 44 — which, with the default `deferToChild` hit
/// behaviour, IS the hit area.
///
/// The "immediate child" restriction matters. A looser first pass — any
/// `width:`/`height:` within 520 characters — reported **44** sites across 30
/// files, and most of the extra were decorative boxes **inside** a large
/// tappable: a 12 × 12 dot, an 18 × 18 icon. Tightening to the immediate child
/// gave **17**, and two spot-checks (`app_top_nav.dart`, `directory_screen`)
/// confirmed those are real hit areas.
///
/// ── WHAT IT STILL CANNOT DO ────────────────────────────────────────────────
/// **Source cannot measure a touch target.** A target sized by its parent, by
/// padding, or by an `IconButton`'s own 48 dp default is invisible here, and a
/// fixed box inside a larger `InkWell` can still be fine. F-6/F-6b are the
/// record of why runtime is authoritative: the password toggle *looked* correct
/// in source and measured **19.8 × 20.2 dp** on the device.
///
/// So this is a **candidate ratchet**, in the same spirit as A-G8's recorded
/// overstatement. It may fall. It may not rise.
void main() {
  /// Measured 2026-09-24, after lifting `app_top_nav.dart`'s avatar — a 42 dp
  /// hit area on the control that appears in **every** screen's top bar — to
  /// the floor.
  ///
  /// Mission 17 · UX-7 · 16 → 12: the coach's Coach Tools button (36) and
  /// Directory's avatar (40) became NamedIconButtons; the scan measured 14
  /// before that change and 12 after it. The two of slack already here are
  /// taken up too — a ratchet only moves down.
  const baseline = 12;

  final pattern = RegExp(
    r'(GestureDetector|InkWell|InkResponse)\(\s*(?:[^()]{0,120}?)?onTap:'
    r'[\s\S]{0,180}?child:\s*(?:Animated)?Container\(\s*(?:[\s\S]{0,60}?)'
    r'width:\s*(\d+)(?:\.\d+)?\s*,\s*height:\s*(\d+)(?:\.\d+)?',
  );

  List<({String file, int line, int w, int h})> scan() {
    final out = <({String file, int line, int w, int h})>[];
    for (final f in Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      // Comments quote sizes constantly in this codebase — five detectors
      // here have read their own prose as evidence.
      final src = f
          .readAsStringSync()
          .split('\n')
          .map((l) {
            final i = l.indexOf('//');
            return i < 0 ? l : l.substring(0, i);
          })
          .join('\n');

      for (final m in pattern.allMatches(src)) {
        final w = int.parse(m.group(2)!);
        final h = int.parse(m.group(3)!);
        if (w >= 44 && h >= 44) continue;
        final seg = src.substring(
            m.start, (m.start + 400).clamp(0, src.length));
        // Already lifted by an explicit floor.
        if (seg.contains('minWidth: 44') || seg.contains('minHeight: 44')) {
          continue;
        }
        out.add((
          file: f.path,
          line: src.substring(0, m.start).split('\n').length,
          w: w,
          h: h
        ));
      }
    }
    return out;
  }

  test('TAP-G1 the detector still finds the shape it counts', () {
    // An absent result must not read as "everything clears the floor" — the
    // H-D1 lesson, which this suite has been bitten by repeatedly.
    final found = scan();
    expect(found, isNotEmpty,
        reason: 'the scanner found nothing at all, which is false of this '
            'codebase — the detector is broken');

    // And it must still see known sites. When one is fixed, delete it here
    // and lower the baseline in the same change.
    final files = found.map((h) => h.file).toSet();
    // (directory_screen.dart was here: its 40 dp avatar was fixed in
    // Mission 17 · UX-7, and it has no other site.)
    for (final path in const [
      'lib/features/nutrition/presentation/meals_dashboard_screen.dart',
    ]) {
      expect(files, contains(path),
          reason: '$path is a recorded sub-44 site; the detector no longer '
              'sees it, so the count means nothing');
    }
  });

  test('TAP-G1 the high-traffic avatar keeps its 44 dp hit area', () {
    // `app_top_nav.dart` renders on every screen's top bar. Its avatar was
    // 42 x 42 — two dp under — and is the single most-shown touch target in
    // the app.
    final nav = File('lib/core/widgets/app_top_nav.dart').readAsStringSync();
    expect(nav, contains('minWidth: 44'));
    expect(nav, contains('minHeight: 44'));
    expect(nav, contains('HitTestBehavior.opaque'),
        reason: 'without it the lifted box is not itself tappable');
    // Mission 17 · UX-7 · the avatar is now a NamedIconButton (44 dp floor,
    // opaque, named), so the two strings above are another control's. Pin
    // the avatar itself; m17_named_avatar_controls_test.dart measures it.
    expect(nav, matches(RegExp(r"NamedIconButton\(\s*label: 'Profile'")),
        reason: "the avatar is no longer a NamedIconButton named 'Profile'");
  });

  test('TAP-G1 sub-44 tappables do not increase', () {
    final found = scan();
    final worst = (found.toList()
          ..sort((a, b) => (a.w * a.h).compareTo(b.w * b.h)))
        .take(8)
        .map((h) => '  ${h.w}x${h.h}  ${h.file}:${h.line}')
        .join('\n');

    expect(
      found.length,
      lessThanOrEqualTo(baseline),
      reason: 'A tappable was added whose hit area is a fixed box under 44 dp. '
          'The design package has now named this defect on two separate '
          'anchors (FIT-058, FIT-100), both measuring 32 px.\n'
          'Found ${found.length} (baseline $baseline). Smallest:\n$worst\n\n'
          'Wrap the child in `BoxConstraints(minWidth: 44, minHeight: 44)` '
          'with `HitTestBehavior.opaque`, or use `NamedIconButton`, which '
          'does both and carries a name.',
    );
  });


  // ── M25 · W8 · EA-I4-10 (item4/REVIEW_I4_ERRORS_A11Y §2 I4-10): TAP-G2 ──
  // TAP-G1 sees only a tappable whose immediate child is a Container with
  // `width:` then `height:` within 60 characters. Two shapes it cannot see
  // set a hit area under 44 dp just as surely:
  //
  //   (a) a Material button made SMALLER on purpose: `tapTargetSize:
  //       MaterialTapTargetSize.shrinkWrap` (which drops the 48 dp padded
  //       target) in the same argument list as a `minimumSize` under 44
  //       high (`Size.zero` included), or with no `minimumSize` at all (the
  //       button's own default minimum, 40 dp or less, then applies).
  //       Subscription Cancel, coach Stop and Read reviews are 32 dp this way
  //       (I4-10), and the coach's class Cancel is Size.zero (I4-05);
  //   (b) a fixed HEIGHT under 44 TAP-G1 does not read: a tappable whose
  //       immediate child box has a height under 44 that TAP-G1's pattern
  //       does not match (no width, the height first, or more than 60
  //       characters before the width), and a box with a height under 44
  //       whose child is the tappable (it clamps the button).
  //
  // Recorded, not fixed: raising these heights is visible at 1x, an owner
  // decision (I4-10's OWNER part). The same candidate ratchet as TAP-G1:
  // the counts may fall, they may not rise.

  /// `X.y` constants a `minimumSize` may name (`AdminDims.sizeControl`):
  /// their values, read from lib/ (`static const y = 44.0`).
  Map<String, double> constants(Iterable<String> sources) => {
        for (final src in sources)
          for (final m in RegExp(
                  r'static\s+const\s+(?:double\s+)?(\w+)\s*=\s*(\d+(?:\.\d+)?)\s*;')
              .allMatches(src))
            m.group(1)!: double.parse(m.group(2)!),
      };

  /// A height expression's value: a number, or a `X.y` constant; else null.
  double? valueOf(String expr, Map<String, double> consts) {
    final e = expr.trim();
    final n = double.tryParse(e);
    if (n != null) return n;
    final c = RegExp(r'^\w+\.(\w+)$').firstMatch(e);
    return c == null ? null : consts[c.group(1)!];
  }

  /// lib/'s code, comments cut as scan() cuts them, by path.
  Map<String, String> libCode() => {
        for (final f in Directory('lib')
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('.dart')))
          f.path: f
              .readAsStringSync()
              .split('\n')
              .map((l) {
                final i = l.indexOf('//');
                return i < 0 ? l : l.substring(0, i);
              })
              .join('\n'),
      };

  int lineAt(String src, int offset) =>
      '\n'.allMatches(src.substring(0, offset)).length + 1;

  /// (a): shrinkWrap with a minimumSize under 44 high, or none.
  List<String> shrinkWrapped() {
    final code = libCode();
    final consts = constants(code.values);
    final out = <String>[];
    for (final MapEntry(key: path, value: src) in code.entries) {
      for (final m in RegExp(r'tapTargetSize:\s*MaterialTapTargetSize\.shrinkWrap')
          .allMatches(src)) {
        // The argument list it is in: back to its unmatched '(' …
        var depth = 0, open = m.start - 1;
        for (; open >= 0; open--) {
          if (src[open] == ')') depth++;
          if (src[open] == '(' && depth-- == 0) break;
        }
        // … and on to the ')' that closes it.
        depth = 0;
        var close = open;
        for (; close < src.length; close++) {
          if (src[close] == '(') depth++;
          if (src[close] == ')' && --depth == 0) break;
        }
        final args = src.substring(open + 1, close);
        final size = RegExp(r'minimumSize:\s*(?:const\s+)?'
                r'(Size\.zero|Size\(\s*([^,()]+?)\s*,\s*([^,()]+?)\s*,?\s*\))')
            .firstMatch(args);
        final h = size == null
            ? null
            : size.group(1) == 'Size.zero'
                ? 0.0
                : valueOf(size.group(3)!, consts);
        if (size != null && h != null && h >= 44) continue;
        out.add('$path:${lineAt(src, m.start)} '
            '${size == null ? 'no minimumSize' : size.group(1)}');
      }
    }
    return out;
  }

  /// (b): a fixed height under 44 that TAP-G1 does not read.
  List<String> fixedHeights() {
    final code = libCode();
    final out = <String>[];
    final child = RegExp(
        r'(GestureDetector|InkWell|InkResponse)\(\s*(?:[^()]{0,120}?)?onTap:'
        r'[\s\S]{0,180}?child:\s*(?:const\s+)?(?:Animated)?(?:Container|SizedBox)\(\s*'
        r'((?:[^()]|\([^()]*\)){0,120}?)\bheight:\s*(\d+(?:\.\d+)?)');
    final parent = RegExp(
        r'\b(?:SizedBox|Container)\(\s*(?:[^()]{0,100}?)\bheight:\s*(\d+(?:\.\d+)?)\s*,'
        r'(?:[^()]{0,100}?)child:\s*(?:const\s+)?'
        r'(?:TextButton|ElevatedButton|OutlinedButton|FilledButton|IconButton|'
        r'InkWell|GestureDetector|InkResponse)\b');
    for (final MapEntry(key: path, value: src) in code.entries) {
      final g1 = {for (final m in pattern.allMatches(src)) m.start};
      for (final m in child.allMatches(src)) {
        if (double.parse(m.group(3)!) >= 44 || g1.contains(m.start)) continue;
        out.add('$path:${lineAt(src, m.start)} child height ${m.group(3)}');
      }
      for (final m in parent.allMatches(src)) {
        if (double.parse(m.group(1)!) >= 44) continue;
        out.add('$path:${lineAt(src, m.start)} parent height ${m.group(1)}');
      }
    }
    return out;
  }

  /// Measured 2026-12-11 (M25 · W8): (a) 4, (b) 4. Each a known site below.
  const shrinkWrapBaseline = 4;
  const fixedHeightBaseline = 4;

  test('TAP-G2 the detectors still find the shapes they count', () {
    final a = shrinkWrapped().map((s) => s.split(':').first).toList();
    final b = fixedHeights().map((s) => s.split(':').first).toList();
    // When one is fixed, drop it here and lower its baseline in the same
    // change.
    for (final (path, n) in const [
      ('lib/features/payments/presentation/manage_subscription_screen.dart', 2),
      ('lib/features/coach/presentation/coach_marketplace_screen.dart', 1),
      ('lib/features/classes/presentation/coach_classes_screen.dart', 1),
    ]) {
      expect(a.where((p) => p == path), hasLength(n),
          reason: '$path: its recorded shrinkWrap site(s) under 44 dp are no '
              'longer seen, so the count means nothing');
    }
    for (final path in const [
      'lib/features/dashboard/presentation/widgets/water_tracker_card.dart',
      'lib/features/onboarding/presentation/intake_flow_screen.dart',
      'lib/features/ai_nutrition/presentation/ai_nutrition_screen.dart',
      'lib/features/community/presentation/widgets/post_card.dart',
    ]) {
      expect(b, contains(path),
          reason: '$path is a recorded fixed-height site under 44 dp; the '
              'detector no longer sees it');
    }
    // The 44 dp admin buttons (AdminDims.sizeControl) are read as 44, not
    // counted: the constant is resolved, not guessed.
    expect(a.where((p) => p.contains('/admin/')), isEmpty);
  });

  test('TAP-G2 shrinkWrapped buttons under 44 dp do not increase', () {
    final found = shrinkWrapped();
    expect(found.length, lessThanOrEqualTo(shrinkWrapBaseline),
        reason: 'A button was made smaller than 44 dp with '
            'MaterialTapTargetSize.shrinkWrap and a minimumSize under 44 '
            '(or none). Found ${found.length} (baseline $shrinkWrapBaseline):'
            '\n  ${found.join('\n  ')}\n\nKeep minimumSize at 44 high, or '
            'drop shrinkWrap.');
  });

  test('TAP-G2 fixed heights under 44 dp on a tappable do not increase', () {
    final found = fixedHeights();
    expect(found.length, lessThanOrEqualTo(fixedHeightBaseline),
        reason: 'A tappable got a fixed height under 44 dp that TAP-G1 does '
            'not read. Found ${found.length} (baseline $fixedHeightBaseline):'
            '\n  ${found.join('\n  ')}\n\nUse a 44 dp minimum (BoxConstraints '
            'minHeight: 44) or NamedIconButton.');
  });
  // ── M25 · FIX4 · M25-A11Y-02 (item4 REVIEW_ITEM4_A11Y): TAP-G2 (c), (d) ──
  // Two more shapes that set a hit area under 44 dp and that neither TAP-G1
  // nor (a)/(b) read:
  //
  //   (c) a bare Icon as a tappable's whole child: a GestureDetector /
  //       InkWell / InkResponse with an `onTap`, or a PopupMenuButton, whose
  //       `child:` is `Icon(…, size: N)` with N under 44 (or not a number).
  //       With the default `deferToChild` the icon's box IS the hit area.
  //       Not seen: an Icon wrapped first (Padding, Center, SizedBox, …);
  //       create_exercise_screen.dart's Padding-wrapped 18 dp icon (about
  //       line 1480) is such a site, recorded here, not counted;
  //   (d) a chip strip under 44 dp tall: `ChipStrip(base: N)` with N under 44
  //       (or not a number; the strip is `base` tall at 1x and grows only at
  //       large text, chip_strip.dart), or a SizedBox / Container with a
  //       numeric height under 44 whose child is a horizontal ListView of
  //       chips with an onTap / onSelected / onPressed.
  //
  // Recorded, not fixed: raising them is visible at 1x, the owner's (as
  // I4-10's OWNER part). The same candidate ratchet: they may fall, they may
  // not rise. Arguments are read by bracket depth over ( [ {, so a nested
  // `size:` or `height:` is not taken for the outer widget's.

  /// The text inside the bracket opened at [open], to its matching close.
  String argsOf(String src, int open) {
    var depth = 0;
    for (var j = open; j < src.length; j++) {
      final c = src[j];
      if ('([{'.contains(c)) depth++;
      if (')]}'.contains(c) && --depth == 0) return src.substring(open + 1, j);
    }
    return src.substring(open + 1);
  }

  /// [args]' own `name: value` arguments (not those of nested calls); the
  /// first of each name.
  Map<String, String> namedArgs(String args) {
    final out = <String, String>{};
    final name = RegExp(r'(\w+)\s*:');
    final word = RegExp(r'\w');
    var depth = 0;
    var i = 0;
    while (i < args.length) {
      final c = args[i];
      if ('([{'.contains(c)) {
        depth++;
      } else if (')]}'.contains(c)) {
        depth--;
      } else if (depth == 0) {
        final m = name.matchAsPrefix(args, i);
        if (m != null && (i == 0 || !word.hasMatch(args[i - 1]))) {
          var d = 0, k = m.end;
          for (; k < args.length; k++) {
            final ch = args[k];
            if ('([{'.contains(ch)) d++;
            if (')]}'.contains(ch)) d--;
            if (ch == ',' && d == 0) break;
          }
          out.putIfAbsent(m.group(1)!, () => args.substring(m.end, k));
          i = k;
          continue;
        }
      }
      i++;
    }
    return out;
  }

  /// A size under 44, or not a number (an expression this cannot read).
  bool under44(String v) => (double.tryParse(v.trim()) ?? 0) < 44;

  /// (c): a bare Icon under 44 dp as a tappable's whole child.
  List<String> bareIcons() {
    final out = <String>[];
    final tappable = RegExp(
        r'\b(GestureDetector|InkWell|InkResponse|PopupMenuButton)\b'
        r'(?:<[^>()]*>)?\(');
    final icon = RegExp(r'\s*(?:const\s+)?Icon\(');
    for (final MapEntry(key: path, value: src) in libCode().entries) {
      for (final m in tappable.allMatches(src)) {
        final a = namedArgs(argsOf(src, m.end - 1));
        if (m.group(1) != 'PopupMenuButton' && !a.containsKey('onTap')) {
          continue;
        }
        final child = a['child'];
        final i = child == null ? null : icon.matchAsPrefix(child);
        if (i == null) continue;
        final size = namedArgs(argsOf(child!, i.end - 1))['size'];
        if (size == null || !under44(size)) continue;
        out.add('$path:${lineAt(src, m.start)} ${m.group(1)} Icon size '
            '${size.trim()}');
      }
    }
    return out;
  }

  /// (d): a chip strip under 44 dp tall.
  List<String> chipStrips() {
    final out = <String>[];
    final list = RegExp(r'\s*(?:const\s+)?ListView(?:\.\w+)?\(');
    for (final MapEntry(key: path, value: src) in libCode().entries) {
      for (final m in RegExp(r'\bChipStrip\(').allMatches(src)) {
        final base = namedArgs(argsOf(src, m.end - 1))['base'];
        if (base == null || !under44(base)) continue;
        out.add('$path:${lineAt(src, m.start)} ChipStrip base ${base.trim()}');
      }
      for (final m in RegExp(r'\b(?:SizedBox|Container)\(').allMatches(src)) {
        final a = namedArgs(argsOf(src, m.end - 1));
        final h = double.tryParse(a['height']?.trim() ?? '');
        final child = a['child'];
        if (h == null || h >= 44 || child == null) continue;
        final l = list.matchAsPrefix(child);
        if (l == null) continue;
        final items = argsOf(child, l.end - 1);
        if (!RegExp(r'scrollDirection:\s*Axis\.horizontal').hasMatch(items) ||
            !RegExp(r'\b(?:onTap|onSelected|onPressed):').hasMatch(items)) {
          continue;
        }
        out.add('$path:${lineAt(src, m.start)} strip height ${a['height']!.trim()}');
      }
    }
    return out;
  }

  /// Measured 2026-12-11 (M25 · FIX4): (c) 10, (d) 10. Each a known site
  /// below.
  const bareIconBaseline = 10;
  const chipStripBaseline = 10;

  test('TAP-G2 the (c) and (d) detectors still find the shapes they count',
      () {
    final c = bareIcons().map((s) => s.split(':').first).toList();
    final d = chipStrips().map((s) => s.split(':').first).toList();
    // When one is fixed, drop it here and lower its baseline in the same
    // change.
    for (final (path, n) in const [
      ('lib/features/progress/presentation/progress_screen.dart', 2),
      ('lib/features/coach/presentation/program_builder_screen.dart', 1),
      ('lib/features/exercise_database/presentation/create_exercise_screen.dart', 3),
      ('lib/features/nutrition/presentation/meals_dashboard_screen.dart', 1),
      ('lib/features/workout/presentation/active_workout_screen.dart', 3),
    ]) {
      expect(c.where((p) => p == path), hasLength(n),
          reason: '$path: its recorded bare-icon site(s) under 44 dp are no '
              'longer seen, so the count means nothing');
    }
    for (final (path, n) in const [
      ('lib/features/ai_nutrition/presentation/ai_nutrition_screen.dart', 1),
      ('lib/features/habits/presentation/habit_screen.dart', 1),
      ('lib/features/coach/presentation/coach_copilot_screen.dart', 1),
      ('lib/features/coach/presentation/coach_marketplace_screen.dart', 1),
      ('lib/features/exercise_database/presentation/widgets/exercise_filter_bar.dart', 2),
      ('lib/features/nutrition/presentation/meals_dashboard_screen.dart', 1),
      ('lib/features/nutrition/presentation/nutrition_screen.dart', 1),
      ('lib/features/workout/presentation/exercise_library_screen.dart', 1),
      ('lib/features/workout/presentation/workout_list_screen.dart', 1),
    ]) {
      expect(d.where((p) => p == path), hasLength(n),
          reason: '$path: its recorded chip strip(s) under 44 dp are no '
              'longer seen, so the count means nothing');
    }
    // The class itself is not a use of it.
    expect(d.where((p) => p.endsWith('/chip_strip.dart')), isEmpty);
  });

  test('TAP-G2 bare icons under 44 dp on a tappable do not increase', () {
    final found = bareIcons();
    expect(found.length, lessThanOrEqualTo(bareIconBaseline),
        reason: 'A tappable\'s whole child is an Icon under 44 dp: that icon '
            'is its hit area. Found ${found.length} (baseline '
            '$bareIconBaseline):\n  ${found.join('\n  ')}\n\nUse '
            'NamedIconButton, or a 44 dp box around the icon.');
  });

  test('TAP-G2 chip strips under 44 dp tall do not increase', () {
    final found = chipStrips();
    expect(found.length, lessThanOrEqualTo(chipStripBaseline),
        reason: 'A strip of tappable chips is under 44 dp tall. Found '
            '${found.length} (baseline $chipStripBaseline):\n  '
            '${found.join('\n  ')}\n\nGive the strip a 44 dp base.');
  });
}
