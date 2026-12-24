import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 25 · W8 · REVIEW_W45c N3 / N4: a source guard over lib/.
//
// W45c (F1) made every write that re-reads a coach's client page go through
// `rereadClientPageAfterWrite(container, clientId)`
// (coach_ecosystem_provider.dart), which MARKS the re-read as the write's
// before it invalidates `clientDetailProvider`. The build reads that mark to
// tell a write's re-read from a return's. A write site that calls
// `container.invalidate(clientDetailProvider(…))` directly again re-reads
// unmarked: the "back after a long background" rule then treats the write's
// re-read as a return's and can keep the PRE-WRITE page (W45c's route (a)).
// Only the Nutrition site is driven by a widget test (REVIEW_W45c N3); this
// guard covers every site, including ones added later.
//
// N4: the mark is keyed by the ProviderContainer. That is sound while lib/
// has exactly one scope, AccountScope's UncontrolledProviderScope over a ROOT
// container (account_scope.dart). A nested `ProviderScope(overrides: …)`, or
// a container with a `parent:`, would key the write's mark by the child while
// the page's build reads the root's: the fix would go inert, silently.
//
// What it reads: every .dart file under lib/, comments removed (`//` to the
// end of the line, and `/* … */`; since M25 · FIX6 · M25-FIN-10 never inside
// a string literal). It imports nothing from lib/. HOW TO SEE IT
// FAIL: impl/W8/logs/GUARD_before.log and mut_GUARD_*.log (a site put back to
// a direct invalidate; a nested scope; an invalidate outside the helper).

const _provider = 'lib/features/coach/domain/coach_ecosystem_provider.dart';
const _helper = 'rereadClientPageAfterWrite';

/// [source] without comments, line breaks kept. M25 · FIX6 · M25-FIN-10:
/// string literals are read as Dart reads them (single, double and triple
/// quotes, raw strings, escapes, and `${…}` interpolations, which may hold
/// strings of their own), so a `//` or `/*` inside one is not taken for a
/// comment and the code after it on the line is still scanned. Block
/// comments nest, as in Dart. The literals themselves are kept.
String _code(String source) {
  final out = StringBuffer();
  final n = source.length;
  var i = 0;

  bool ident(int at) =>
      at >= 0 && RegExp(r'[A-Za-z0-9_$]').hasMatch(source[at]);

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

  // Code, up to the `}` that closes an interpolation when [nested].
  late final void Function(bool nested) code;

  void literal() {
    final raw = i > 0 && 'rR'.contains(source[i - 1]) && !ident(i - 2);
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
        out.write(source.substring(i, i + 2));
        i += 2;
      } else if (!raw && source.startsWith(r'${', i)) {
        out.write(r'${');
        i += 2;
        code(true);
      } else if (close.length == 1 && source[i] == '\n') {
        return; // not closed on its line: not a literal after all
      } else {
        out.write(source[i]);
        i++;
      }
    }
  }

  code = (nested) {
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

  code(false);
  return out.toString();
}

/// A direct invalidate or refresh of the client page in [code], as offsets.
/// M25 · FIX6 · M25-FIN-10: also of the provider held in a local first
/// (`final p = clientDetailProvider(id); c.invalidate(p);`).
Iterable<int> _direct(String code) sync* {
  for (final m in RegExp(r'\.(invalidate|refresh)\(\s*clientDetailProvider\b')
      .allMatches(code)) {
    yield m.start;
  }
  final held = {
    for (final m
        in RegExp(r'\b(\w+)\s*=\s*clientDetailProvider\b').allMatches(code))
      m.group(1)!
  };
  if (held.isEmpty) return;
  final alt = held.map(RegExp.escape).join('|');
  for (final m
      in RegExp('\\.(invalidate|refresh)\\(\\s*(?:$alt)\\b').allMatches(code)) {
    yield m.start;
  }
}

/// Every lib/ file's code, by path.
Map<String, String> _lib() => {
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart')))
        f.path: _code(f.readAsStringSync()),
    };

int _lineOf(String code, int offset) =>
    '\n'.allMatches(code.substring(0, offset)).length + 1;

/// The span of [name]'s body in [code]: from its declaration's `{` to the
/// brace that closes it.
(int, int) _bodySpan(String code, String name) {
  final decl = RegExp('void\\s+$name\\s*\\(').firstMatch(code);
  expect(decl, isNotNull, reason: 'premise: $name is declared in $_provider');
  final open = code.indexOf('{', decl!.end);
  var depth = 0;
  for (var i = open; i < code.length; i++) {
    if (code[i] == '{') depth++;
    if (code[i] == '}' && --depth == 0) return (open, i + 1);
  }
  fail('premise: $name has a closing brace');
}

void main() {
  late Map<String, String> lib;

  setUpAll(() => lib = _lib());

  test('premise: the scan read the app', () {
    expect(lib.length, greaterThan(200),
        reason: 'the file walk found almost nothing; every check below '
            'would be vacuous');
    expect(lib.keys, contains(_provider));
  });

  test(
      'N3: clientDetailProvider is invalidated or refreshed only inside '
      '$_helper', () {
    final (start, end) = _bodySpan(lib[_provider]!, _helper);
    final outside = <String>[];
    var inside = 0;
    for (final MapEntry(key: path, value: code) in lib.entries) {
      for (final at in _direct(code)) {
        if (path == _provider && at >= start && at < end) {
          inside++;
          continue;
        }
        outside.add('$path:${_lineOf(code, at)}');
      }
    }
    expect(inside, 1,
        reason: 'premise: the helper itself invalidates the page once');
    expect(outside, isEmpty,
        reason: 'a write re-reads a client page without marking the read '
            "as the write's (REVIEW_W45b F1 route (a)): call "
            '$_helper(container, clientId) instead.\n  '
            '${outside.join('\n  ')}');
  });

  test(
      'N3 premise: the four write sites call $_helper (Assign Program, '
      'Nutrition, Habits on the client page; the Copilot)', () {
    int calls(String path) =>
        RegExp('\\b$_helper\\(').allMatches(lib[path]!).length;
    expect(
        calls('lib/features/dashboard/presentation/client_detail_screen.dart'),
        3,
        reason: 'Assign Program, Nutrition, Habits');
    expect(
        calls('lib/features/coach/presentation/coach_copilot_screen.dart'), 1,
        reason: 'the Copilot');
  });

  test(
      'N4: lib/ has one provider scope, AccountScope\'s '
      'UncontrolledProviderScope over a root container', () {
    final scopes = <String>[];
    final uncontrolled = <String>[];
    final parented = <String>[];
    for (final MapEntry(key: path, value: code) in lib.entries) {
      for (final m in RegExp(r'\bProviderScope\s*\(').allMatches(code)) {
        scopes.add('$path:${_lineOf(code, m.start)}');
      }
      for (final m
          in RegExp(r'\bUncontrolledProviderScope\s*\(').allMatches(code)) {
        uncontrolled.add('$path:${_lineOf(code, m.start)}');
      }
      for (final m in RegExp(r'\bProviderContainer\s*\(').allMatches(code)) {
        // The argument list, to its closing parenthesis.
        var depth = 0, i = m.end - 1;
        for (; i < code.length; i++) {
          if (code[i] == '(') depth++;
          if (code[i] == ')' && --depth == 0) break;
        }
        if (code.substring(m.end, i).contains(RegExp(r'\bparent\s*:'))) {
          parented.add('$path:${_lineOf(code, m.start)}');
        }
      }
    }
    expect(scopes, isEmpty,
        reason: 'a ProviderScope in lib/: a nested scope keys the write mark '
            "by its own container while the page's build reads the root's "
            '(REVIEW_W45c N4).\n  ${scopes.join('\n  ')}');
    expect(parented, isEmpty,
        reason: 'a child ProviderContainer (parent:) in lib/ (N4).\n  '
            '${parented.join('\n  ')}');
    expect(uncontrolled, hasLength(1), reason: 'one scope: $uncontrolled');
    expect(uncontrolled.single,
        startsWith('lib/core/identity/account_scope.dart:'),
        reason: "AccountScope's");
  });

  test('the detectors still see what they look for', () {
    final direct = RegExp(r'\.(invalidate|refresh)\(\s*clientDetailProvider\b');
    expect(direct.hasMatch('container.invalidate(clientDetailProvider(id));'),
        isTrue);
    expect(direct.hasMatch('ref.refresh(clientDetailProvider(id))'), isTrue);
    expect(direct.hasMatch('ref.watch(clientDetailProvider(id))'), isFalse);
    expect(
        RegExp(r'\bProviderScope\s*\(')
            .hasMatch('child: ProviderScope(overrides: [], child: x)'),
        isTrue);
    expect(
        RegExp(r'\bProviderScope\s*\(').hasMatch('UncontrolledProviderScope('),
        isFalse);
    expect(
        RegExp(r'\bProviderScope\s*\(')
            .hasMatch('ProviderScope.containerOf(context)'),
        isFalse);
    expect(_code('a // invalidate(clientDetailProvider\nb'), 'a \nb');
    expect(_code('a /* x\ny */ b'), 'a \n b');
    // M25 · FIX6 · M25-FIN-10: the provider held in a local, and a site on
    // a line after a URL in a string.
    expect(_direct('final p = clientDetailProvider(id);\nc.invalidate(p);'),
        hasLength(1));
    expect(_direct('final p = clientDetailProvider(id);\nref.refresh(p);'),
        hasLength(1));
    expect(
        _direct('final p = clientDetailProvider(id);\nref.watch(p);'), isEmpty);
    expect(
        _direct(_code("log('https://x'); "
            'c.invalidate(clientDetailProvider(id));')),
        hasLength(1));
  });

  // M25 · FIX6 · M25-FIN-10: a `//` or `/*` inside a string literal is not
  // a comment: the code after it on the line is still read.
  test('comments are removed, never a string that holds // or /*', () {
    expect(_code("f('http://x'); c.invalidate(p); // note"),
        "f('http://x'); c.invalidate(p); ");
    expect(_code('s = "a /* b"; c(); /* x */ d'), 's = "a /* b"; c();  d');
    expect(_code(r"r'\'; e(); // x"), r"r'\'; e(); ");
    expect(_code("'''a\n// b\n'''; c(); // d"), "'''a\n// b\n'''; c(); ");
    expect(_code("'\${f('//')}'; g(); // h"), "'\${f('//')}'; g(); ");
    expect(_code(r"'it\'s // x'; y(); // z"), r"'it\'s // x'; y(); ");
    expect(_code('a /* x /* y */ z */ b'), 'a  b',
        reason: 'Dart block comments nest');
  });
}
