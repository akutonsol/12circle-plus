import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 27 · B7 · D-22 (M26 W5-6). The M26 after-await ratchet
// (`_afterAwait` in unit/m25_fix5_captured_container_refresh_guard_test.dart,
// :550-640) pins each refresh made through the widget's (or notifier's) own
// `ref` after an `await`, of the forms it lists. W5's notes (W5-6) name the
// forms it still misses. This guard sees them:
//   cascade        `ref..invalidate(p)` (and `widget.ref..` / `_ref..`)
//   widget.ref     `widget.ref.invalidate(p)`: a ref a State's widget keeps
//   named ref      `_reread(id, ref: ref)` to a function that refreshes it
//   a call before  `_reread(ids(x), ref)`: an argument with a call first
//   another file   a public function of another lib file that refreshes the
//                  ref it is given, called with `ref` after an await
//   catchError / onError / listen
//                  a refresh inside one of those callbacks: it runs after the
//                  future (or on each event), as after an await, though no
//                  `await` is written (`ref.listen(…)` itself is not one)
// Each form has a self-test below. The sites it finds in lib/ are pinned by
// file, declaration, form and line text, with how many times: a new one
// fails, and so does a fixed one until its row is removed. This guard
// reports; it fixes nothing in lib/ (B7 is not allowed to). The M26 guard is
// not changed.
//
// The brief named unit/mounted_after_await_guard_test.dart for this. That
// file is LIFE-G1 (setState after an await without `mounted`), which has no
// ref forms at all: W5-6 is about the M26 `_afterAwait` ratchet. Both were
// read; neither is changed (B7 notes, item G).
//
// "After an await" here is simpler than the M26 path rule: an `await`
// written earlier in the same declaration (not the refresh's own). It can
// over-count (an await in a callback closed before), never under-count
// against that rule. A ratchet over the forms it lists, not a proof.
//
// HOW TO SEE IT FAIL: the `g_*` mutants (B7 logs/mut_g_*.log): one new site
// of each of three forms added to lib/. The M26 guard passes them; this
// guard fails them.

/// Today's sites. One: the notification watcher's realtime listener re-reads
/// the notification's providers on each event (form: listen). It is the live
/// feed, not a write's re-read.
///
/// Verdict (B9 · REVIEW_B7 F3, Q6): NOT a defect. The callback returns unless
/// `mounted && _uid == uid && _signedIn == uid` (notification_watcher.dart
/// `_listen`), and an account switch disposes the watcher: it lives under
/// AccountScope's `UncontrolledProviderScope(key: ObjectKey(_container))`
/// (account_scope.dart), so the old tree unmounts and `dispose` cancels
/// `_sub`. Its `ref` is therefore always the current generation's; the class
/// this guard targets (a refresh after an await that misses A's new
/// generation after A -> B -> A) cannot occur here.
const _pinned = <String, int>{
  'lib/core/notifications/notification_watcher.dart · _listen · '
      'catchError / onError / listen · '
      "refreshForNotification(r[' '] as String?, ref.invalidate);": 1,
};

// ── the scan (B7 · G) ──────────────────────────────────────────────────────

/// [source] with comments removed and every string literal's text blanked
/// (its quotes kept; an interpolation's code kept). Line breaks are kept.
String code(String source) {
  final out = StringBuffer();
  final n = source.length;
  var i = 0;

  void comment() {
    final from = i;
    var depth = 0;
    while (i < n) {
      if (source.startsWith('/*', i)) {
        depth++;
        i += 2;
      } else if (source.startsWith('*/', i)) {
        i += 2;
        if (--depth == 0) break;
      } else {
        i++;
      }
    }
    out.write('\n' * '\n'.allMatches(source.substring(from, i)).length);
  }

  late final void Function(bool nested) body;

  void literal() {
    final raw = i > 0 &&
        'rR'.contains(source[i - 1]) &&
        (i < 2 || !RegExp(r'[\w$]').hasMatch(source[i - 2]));
    final quote = source[i];
    final close = source.startsWith(quote * 3, i) ? quote * 3 : quote;
    out.write(close);
    i += close.length;
    while (i < n) {
      if (source.startsWith(close, i)) {
        out.write(close);
        i += close.length;
        return;
      }
      if (!raw && source[i] == r'\' && i + 1 < n) {
        out.write('  ');
        i += 2;
      } else if (!raw && source.startsWith(r'${', i)) {
        out.write(r'${');
        i += 2;
        body(true);
      } else if (close.length == 1 && source[i] == '\n') {
        return;
      } else {
        out.write(source[i] == '\n' ? '\n' : ' ');
        i++;
      }
    }
  }

  body = (nested) {
    var depth = 0;
    while (i < n) {
      final ch = source[i];
      if (source.startsWith('/*', i)) {
        comment();
      } else if (source.startsWith('//', i)) {
        final end = source.indexOf('\n', i);
        i = end < 0 ? n : end;
      } else if (ch == "'" || ch == '"') {
        literal();
      } else {
        out.write(ch);
        i++;
        if (nested && ch == '{') depth++;
        if (nested && ch == '}' && depth-- == 0) return;
      }
    }
  };

  body(false);
  return out.toString();
}

/// The index of the bracket that closes the one at [open] (literals are
/// already blank).
int closing(String c, int open) {
  var depth = 0;
  for (var i = open; i < c.length; i++) {
    if ('({['.contains(c[i])) depth++;
    if (')}]'.contains(c[i]) && --depth == 0) return i;
  }
  return c.length;
}

/// The top-level declarations and the members of types, as (start, name).
List<(int, String)> declarations(String c) {
  final out = <(int, String)>[];
  var depth = 0;
  var typeBody = false;
  var offset = 0;
  for (final line in c.split('\n')) {
    final top = depth == 0 && RegExp(r'^[A-Za-z_$]').hasMatch(line);
    final member =
        depth == 1 && typeBody && RegExp(r'^  [A-Za-z_$]').hasMatch(line);
    if (top) {
      typeBody = RegExp(r'\b(?:class|mixin|extension|enum)\b').hasMatch(line);
    }
    if (top || member) {
      final type =
          RegExp(r'\b(?:class|mixin|extension|enum)\s+(\w+)').firstMatch(line);
      final name = type?.group(1) ??
          RegExp(r'([A-Za-z_$][\w$]*)\s*(?:<[^()=]*>)?\s*(?:\(|=(?!=))')
              .firstMatch(line)
              ?.group(1);
      if (name != null) out.add((offset, name));
    }
    for (final ch in line.split('')) {
      if (ch == '{') depth++;
      if (ch == '}') depth--;
    }
    offset += line.length + 1;
  }
  return out;
}

/// The functions of [c] that refresh a Ref / WidgetRef parameter they are
/// given (`p.invalidate(…)`, `p.refresh(…)`, `p..invalidate(…)`).
Set<String> refreshing(String c) {
  final found = <String>{};
  final declaration = RegExp(r'\b([A-Za-z_$][\w$]*)\s*\([^()]*?'
      r'\b(?:Ref|WidgetRef)\??\s+(\w+)\s*[,)\]}=]');
  for (final m in declaration.allMatches(c)) {
    final open = m.start + m.group(0)!.indexOf('(');
    final shut = closing(c, open);
    final rest =
        RegExp(r'\s*(?:async\*?|sync\*)?\s*(\{|=>)').matchAsPrefix(c, shut + 1);
    if (rest == null) continue;
    final from = rest.end - rest.group(1)!.length;
    final to = rest.group(1) == '{'
        ? closing(c, from)
        : (c.indexOf(';', from) < 0 ? c.length : c.indexOf(';', from));
    final p = RegExp.escape(m.group(2)!);
    // `build(context, ref)` is the framework's to call.
    if (m.group(1) == 'build') continue;
    if (RegExp('(?<![\\w\$.])$p\\s*\\.\\.?\\s*(?:invalidate|refresh)\\b')
        .hasMatch(c.substring(from, to))) {
      found.add(m.group(1)!);
    }
  }
  return found;
}

/// The argument list at [open] split at its top-level commas.
List<String> arguments(String c, int open) {
  final shut = closing(c, open);
  final out = <String>[];
  var depth = 0, from = open + 1;
  for (var i = open + 1; i < shut; i++) {
    if ('({['.contains(c[i])) depth++;
    if (')}]'.contains(c[i])) depth--;
    if (c[i] == ',' && depth == 0) {
      out.add(c.substring(from, i));
      from = i + 1;
    }
  }
  out.add(c.substring(from, shut));
  return out;
}

const forms = [
  'cascade',
  'widget.ref',
  'named ref',
  'a call before the ref',
  'another file',
  'catchError / onError / listen',
];

/// Every refresh of the forms the M26 after-await guard does not see, in
/// [c], as (offset, form). [local]: the functions of this file that refresh
/// the ref they are given; [elsewhere]: those of other lib files.
List<(int, String)> scan(String c, Set<String> local, Set<String> elsewhere) {
  final hits = <(int, String, bool)>[]; // (offset, form, needs an await)
  final ref = r'(?:\b(?:widget|this)\s*\.\s*)?\b_?ref\b';
  for (final m
      in RegExp('$ref\\s*\\.\\.\\s*(?:invalidate|refresh)\\b').allMatches(c)) {
    hits.add((m.start, 'cascade', true));
  }
  for (final m in RegExp(r'\bwidget\s*\.\s*ref\s*\.\s*(?:invalidate|refresh)\b')
      .allMatches(c)) {
    hits.add((m.start, 'widget.ref', true));
  }
  final calls = {...local, ...elsewhere}.map(RegExp.escape).join('|');
  if (calls.isNotEmpty) {
    for (final m in RegExp('(?<![\\w\$.])($calls)\\s*\\(').allMatches(c)) {
      final open = m.end - 1;
      // its own declaration is not a call
      final after = c.substring(closing(c, open) + 1).trimLeft();
      if (after.startsWith('{') ||
          after.startsWith('=>') ||
          after.startsWith('async')) {
        continue;
      }
      final args = arguments(c, open);
      final isLocal = local.contains(m.group(1));
      for (var k = 0; k < args.length; k++) {
        final a = args[k].trim();
        final named = RegExp('^\\w+\\s*:\\s*$ref\$').hasMatch(a);
        final positional = RegExp('^$ref\$').hasMatch(a);
        if (!named && !positional) continue;
        final String form;
        if (!isLocal) {
          form = 'another file';
        } else if (named) {
          form = 'named ref';
        } else if (args.take(k).any((b) => b.contains('('))) {
          form = 'a call before the ref';
        } else {
          break; // the M26 guard sees `_f(ref)` and `_f(x, ref)`
        }
        hits.add((m.start, form, true));
        break;
      }
    }
  }
  // Callbacks that run after a future: a refresh in one needs no await.
  final callbacks = <(int, int)>[
    for (final m in RegExp(r'\.\s*(?:catchError|listen)\s*\(').allMatches(c))
      if (!RegExp('$ref\\s*\$').hasMatch(c.substring(0, m.start)))
        (m.end - 1, closing(c, m.end - 1)),
    for (final m in RegExp(r'\bonError\s*:').allMatches(c))
      (m.end, _argumentEnd(c, m.end)),
  ];
  for (final m
      in RegExp('$ref\\s*\\.\\.?\\s*(?:invalidate|refresh)\\b').allMatches(c)) {
    if (callbacks.any((s) => s.$1 < m.start && m.start < s.$2)) {
      hits.add((m.start, 'catchError / onError / listen', false));
    }
  }
  // After an await: one written before it in the same declaration, not the
  // await of the refresh's own expression.
  final decls = declarations(c);
  final out = <(int, String)>{};
  for (final (at, form, needsAwait) in hits) {
    var from = 0;
    for (final (start, _) in decls) {
      if (start > at) break;
      from = start;
    }
    final before = c.substring(from, at);
    final awaits = RegExp(r'(?<![\w$])await\b').allMatches(before).toList();
    final own =
        awaits.isNotEmpty && before.substring(awaits.last.end).trim().isEmpty;
    final awaited = awaits.length > (own ? 1 : 0);
    if (!needsAwait || awaited) out.add((at, form));
  }
  return out.toList()..sort((a, b) => a.$1.compareTo(b.$1));
}

int _argumentEnd(String c, int from) {
  var depth = 0;
  for (var i = from; i < c.length; i++) {
    if ('({['.contains(c[i])) depth++;
    if (')}]'.contains(c[i])) {
      if (depth == 0) return i;
      depth--;
    }
    if (c[i] == ',' && depth == 0) return i;
  }
  return c.length;
}

String nameAt(List<(int, String)> decls, int offset) {
  var name = '?';
  for (final (start, n) in decls) {
    if (start > offset) break;
    name = n;
  }
  return name;
}

String lineAt(String c, int offset) {
  final start = c.lastIndexOf('\n', offset) + 1;
  final end = c.indexOf('\n', offset);
  return c
      .substring(start, end < 0 ? c.length : end)
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');
}

/// Every site in [lib] (path -> source), pinned as
/// `file · declaration · form · line`, with how many times.
Map<String, int> sites(Map<String, String> lib) {
  final codes = {for (final e in lib.entries) e.key: code(e.value)};
  final mine = {for (final e in codes.entries) e.key: refreshing(e.value)};
  final out = <String, int>{};
  for (final MapEntry(key: path, value: c) in codes.entries) {
    final local = mine[path]!;
    final elsewhere = <String>{
      for (final MapEntry(key: other, value: names) in mine.entries)
        if (other != path)
          for (final n in names)
            if (!n.startsWith('_') && !local.contains(n)) n,
    };
    final decls = declarations(c);
    for (final (at, form) in scan(c, local, elsewhere)) {
      final key = '$path · ${nameAt(decls, at)} · $form · ${lineAt(c, at)}';
      out[key] = (out[key] ?? 0) + 1;
    }
  }
  return out;
}

// ── the guard ──────────────────────────────────────────────────────────────

Map<String, String> _lib() => {
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart')))
        f.path: f.readAsStringSync(),
    };

String _listed(Map<String, int> s) {
  final keys = s.keys.toList()..sort();
  return keys.map((k) => '$k: ${s[k]}').join('\n  ');
}

void main() {
  /// The sites of [files] (path -> source), as `declaration · form`.
  List<String> found(Map<String, String> files) => [
        for (final e in sites(files).entries)
          for (var i = 0; i < e.value; i++)
            e.key.split(' · ').sublist(1, 3).join(' · ')
      ]..sort();
  List<String> one(String src) => found({'f.dart': src});

  group('each form is seen', () {
    test('a cascade after an await', () {
      expect(
          one('class _S extends ConsumerState<X> {\n'
              '  Future<void> _save() async {\n'
              '    await svc.save();\n'
              '    if (!mounted) return;\n'
              '    ref..invalidate(a)..invalidate(b);\n'
              '  }\n'
              '}\n'),
          ['_save · cascade']);
    });

    test("the widget's ref after an await", () {
      expect(
          one('class _S extends State<X> {\n'
              '  Future<void> _save() async {\n'
              '    await svc.save();\n'
              '    widget.ref.invalidate(listProvider);\n'
              '  }\n'
              '}\n'),
          ['_save · widget.ref']);
    });

    test('a named ref handed to a function that refreshes it', () {
      expect(
          one('void _reread(String id, {required WidgetRef ref}) {\n'
              '  ref.invalidate(listProvider(id));\n'
              '}\n'
              'class _S extends ConsumerState<X> {\n'
              '  Future<void> _save() async {\n'
              '    await svc.save();\n'
              '    _reread(id, ref: ref);\n'
              '  }\n'
              '}\n'),
          ['_save · named ref']);
    });

    test('an argument with a call before the ref', () {
      expect(
          one('void _reread(String id, WidgetRef ref) {\n'
              '  ref.invalidate(listProvider(id));\n'
              '}\n'
              'class _S extends ConsumerState<X> {\n'
              '  Future<void> _save() async {\n'
              '    await svc.save();\n'
              '    _reread(idOf(widget.client), ref);\n'
              '  }\n'
              '}\n'),
          ['_save · a call before the ref']);
    });

    test('a function of another file that refreshes the ref', () {
      final s = found({
        'a.dart': 'void rereadClient(WidgetRef ref, String id) {\n'
            '  ref.invalidate(clientProvider(id));\n'
            '}\n',
        'b.dart': 'class _S extends ConsumerState<X> {\n'
            '  Future<void> _save() async {\n'
            '    await svc.save();\n'
            '    rereadClient(ref, id);\n'
            '  }\n'
            '}\n',
      });
      expect(s, ['_save · another file']);
    });

    test('catchError, onError and a stream listen, no await written', () {
      expect(
          one('class _S extends ConsumerState<X> {\n'
              '  void _save() {\n'
              '    svc.save().catchError((Object _) {\n'
              '      ref.invalidate(listProvider);\n'
              '    });\n'
              '    svc.save().then((_) {}, onError: (Object _) =>\n'
              '        ref.refresh(listProvider));\n'
              '    changes.listen((_) => ref.invalidate(listProvider));\n'
              '  }\n'
              '}\n'),
          [
            '_save · catchError / onError / listen',
            '_save · catchError / onError / listen',
            '_save · catchError / onError / listen',
          ]);
    });
  });

  group('what is not a site', () {
    test('the same refreshes with no await before them', () {
      expect(
          one('void _reread(String id, {required WidgetRef ref}) {\n'
              '  ref.invalidate(listProvider(id));\n'
              '}\n'
              'class _S extends ConsumerState<X> {\n'
              '  void _tap() {\n'
              '    ref..invalidate(a)..invalidate(b);\n'
              '    widget.ref.invalidate(a);\n'
              '    _reread(idOf(x), ref: ref);\n'
              '  }\n'
              '}\n'),
          isEmpty);
    });

    test("the M26 guard's own forms are left to it", () {
      expect(
          one('void _reread(WidgetRef ref) { ref.invalidate(p); }\n'
              'class _S extends ConsumerState<X> {\n'
              '  Future<void> _save() async {\n'
              '    await svc.save();\n'
              '    ref.invalidate(listProvider);\n'
              '    _reread(ref);\n'
              '    _reread2(id, ref);\n'
              '  }\n'
              '}\n'),
          isEmpty);
    });

    test("ref.listen's callback, a comment and a string are not", () {
      expect(
          one('class _S extends ConsumerState<X> {\n'
              '  Future<void> _save() async {\n'
              '    await svc.save();\n'
              '    ref.listen(p, (_, __) => ref.invalidate(q));\n'
              '    // ref..invalidate(a);\n'
              "    log('widget.ref.invalidate(a)');\n"
              '  }\n'
              '}\n'),
          isEmpty);
    });

    test('the await of the refresh itself is not one before it', () {
      expect(
          one('Future<void> rereadAll({required WidgetRef ref}) async {\n'
              '  ref.invalidate(p);\n'
              '}\n'
              'class _S extends ConsumerState<X> {\n'
              '  Future<void> _go() async {\n'
              '    await rereadAll(ref: ref);\n'
              '  }\n'
              '}\n'),
          isEmpty);
    });
  });

  test(
      'M27 · B7 · the forms the M26 after-await ratchet misses (pinned by '
      'line)', () {
    final lib = _lib();
    expect(lib.length, greaterThanOrEqualTo(401),
        reason: 'premise: run from apps/mobile (the walk found almost '
            'nothing; the check would be vacuous)');
    final now = sites(lib);
    expect(now, _pinned,
        reason: 'a refresh through the widget\'s (or a passed) ref after an '
            'await, or in a catchError / onError / listen callback, of a form '
            "the M26 ratchet misses: after A -> B -> A it never reaches A's "
            'new generation. Use refreshForAccount(container, owner, (c) => '
            '…) with the container taken before the await; a deliberate site '
            'is listed in _pinned with its reason. Found:\n  ${_listed(now)}');
  });
}
