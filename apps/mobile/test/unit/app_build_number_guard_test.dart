// CN-4 / WP3-C4 · the x-app-build header must equal the build number the
// binary was actually built with (migration 236's minimum-build gate).
//
// kAppBuild comes from --dart-define=APP_BUILD (default: a literal 1 that
// app_build_gate_test.dart holds equal to pubspec's +N). `flutter build
// --build-number=N` changes the binary's real build number but NOT that
// define, so a build that passes one without the other reports the wrong
// build once enforcement (OD-78) is on.
//
// This guard reads every build command in the repository's docs, scripts,
// workflows and package.json (see [buildCommandSources] for what is scanned
// and why the rest is not) and fails when --build-number and APP_BUILD are not
// passed together with the same value. It then runs the wrapper
// (apps/mobile/scripts/flutter_build.sh) in dry-run mode (no flutter, no
// network) and checks that the command it would execute carries the two with
// one value. Source-shape reading is the point here: the subject is the build
// commands, not Dart code.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const wrapperPath = 'scripts/flutter_build.sh';
const dryRunVar = 'FLUTTER_BUILD_SH_DRY_RUN';

/// Repository root, relative to apps/mobile (the test's working directory).
const repoRoot = '../..';

/// Files that must be among the scanned sources: if one goes missing or the
/// walk stops reaching it, the guard is no longer looking where builds live.
const mustScan = [
  '$repoRoot/apps/mobile/dart_defines/README.md',
  '$repoRoot/apps/mobile/$wrapperPath',
  '$repoRoot/docs/release-beta-v1.md',
  '$repoRoot/package.json',
  '$repoRoot/.github/workflows/ci.yml',
  '$repoRoot/apps/mobile/tool/check_web_build_secrets.sh',
];

/// Directory names never descended into. Generated or vendored trees
/// (.git, node_modules, build, .dart_tool, Pods, .gradle, .idea) hold no
/// authored build command. `.claude` is agent tooling and run logs, not build
/// documentation; its quoted commands are not instructions to builders.
const _skipDirs = {'.git', 'node_modules', 'build', '.dart_tool', 'Pods', '.gradle', '.idea', '.claude'};

/// Every file in the repository that can hold a build command a person or CI
/// runs: Markdown docs, shell scripts, YAML workflows, HTML and package.json.
///
/// Not scanned, on purpose:
/// - `*.dart` (lib/, test/, tool/): doc comments name `flutter build
///   --build-number` in prose to explain the hazard, and this file holds
///   deliberately divergent negative controls. Dart code runs no builds.
/// - other `*.json` (package-lock.json, define files, fixtures): data, not
///   commands. Define files are checked for APP_BUILD separately below.
/// - `*.sql`, `*.csv`, `*.ts`, images: no flutter command can be run from them.
List<File> buildCommandSources() {
  final out = <File>[];
  void walk(Directory d) {
    for (final e in d.listSync(followLinks: false)) {
      final name = e.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (e is Directory) {
        if (!_skipDirs.contains(name)) walk(e);
      } else if (e is File) {
        if (name == 'package.json' ||
            RegExp(r'\.(md|sh|ya?ml|html)$').hasMatch(name)) {
          out.add(e);
        }
      }
    }
  }

  walk(Directory(repoRoot));
  return out;
}

int _indent(String line) => line.length - line.trimLeft().length;

/// Folds the lines of a YAML folded block scalar (`key: >`): lines at the
/// block's base indentation join with a space; blank lines and more-indented
/// lines keep their line breaks.
List<String> _foldBlock(List<String> block) {
  final out = <String>[];
  final base = _indent(block.firstWhere((l) => l.trim().isNotEmpty, orElse: () => ''));
  var joinable = false;
  for (final l in block) {
    if (l.trim().isEmpty) {
      out.add('');
      joinable = false;
    } else if (_indent(l) == base && joinable) {
      out[out.length - 1] = '${out.last} ${l.trim()}';
    } else {
      out.add(l);
      joinable = _indent(l) == base;
    }
  }
  return out;
}

final _yamlKey = RegExp(r'^(\s*(?:-\s+)*)([^\s#\-][^:#]*):(?:\s+(.*))?$');

/// Rewrites YAML so that each scalar that spans several source lines (a
/// folded `>` block, or a plain/quoted multi-line value such as
/// `run: flutter build ipa` continued on the next, more-indented line) sits on
/// one line, the way the shell will see it. Literal `|` blocks are kept line
/// by line (each line is its own shell line there).
String foldYaml(String text) {
  final lines = text.split(RegExp(r'\r?\n'));
  final out = <String>[];
  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    final m = _yamlKey.firstMatch(line);
    if (m == null) {
      out.add(line);
      i++;
      continue;
    }
    final keyCol = m.group(1)!.length;
    final value = (m.group(3) ?? '').trim();
    var j = i + 1;
    while (j < lines.length && (lines[j].trim().isEmpty || _indent(lines[j]) > keyCol)) {
      j++;
    }
    while (j > i + 1 && lines[j - 1].trim().isEmpty) {
      j--; // trailing blank lines belong to what follows
    }
    final cont = lines.sublist(i + 1, j);
    if (RegExp(r'^>[-+0-9]*(\s+#.*)?$').hasMatch(value)) {
      out
        ..add(line)
        ..addAll(_foldBlock(cont));
      i = j;
    } else if (RegExp(r'^\|[-+0-9]*(\s+#.*)?$').hasMatch(value)) {
      out
        ..add(line)
        ..addAll(cont);
      i = j;
    } else if (value.isNotEmpty && cont.isNotEmpty) {
      out.add([line.trimRight(), ...cont.where((c) => c.trim().isNotEmpty).map((c) => c.trim())].join(' '));
      i = j;
    } else {
      out.add(line);
      i++;
    }
  }
  return out.join('\n');
}

String _unquote(String v) {
  var s = v.replaceAll('`', '');
  while (s.length >= 2 &&
      ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'")))) {
    s = s.substring(1, s.length - 1);
  }
  return s;
}

/// Cleans one shell word as it appears in docs, JSON strings and YAML:
/// backticks, JSON-escaped quotes, trailing punctuation, an unbalanced quote
/// left over from the surrounding string.
String _word(String t) {
  var s = t.replaceAll('`', '').replaceAll(r'\"', '"').replaceAll(RegExp(r'[),;]+$'), '');
  if (s.startsWith('(')) s = s.substring(1);
  for (final q in ['"', "'"]) {
    if (q.allMatches(s).length.isOdd) {
      if (s.endsWith(q)) {
        s = s.substring(0, s.length - 1);
      } else if (s.startsWith(q)) {
        s = s.substring(1);
      }
    }
  }
  return s;
}

/// The long spellings Flutter (or a plausible typo of it) takes for a define:
/// `--dart-define` and its registered alias `--DartDefines`
/// (flutter_command.dart, usesDartDefineOption). `--dart-defines` is not
/// accepted by Flutter today; it is recognised so that the guard fails closed.
const _longDefine = {'--dart-define', '--DartDefines', '--dart-defines'};

/// `flutter build`, allowing Flutter's global options (`-v`, `--verbose`,
/// `--suppress-analytics`, ...) between the two words (M33 PK-6, CN-4 R2-1).
/// Only option-shaped words may sit between them, so prose such as "flutter is
/// used to build" is still not a command. `flutter` may be closed by `)` and/or
/// a quote, as in `"$FLUTTER_ROOT/bin/flutter" build` or `"$(which flutter)"
/// build` (M34 R3-1). The quote may be JSON-escaped (`\"`), as it is in the raw
/// text of package.json (M34 R3-1 round 2).
final _buildCommand = RegExp(r'''\bflutter\)?\\?["']?\s+(?:-\S*\s+)*build\b''');

/// The single `flutter build` commands in [text]: shell continuations joined,
/// YAML multi-line scalars folded (when [yaml]), and lines split at `&&`, `||`,
/// `;` and `|` so that two commands on one line are judged separately.
List<String> buildCommands(String text, {bool yaml = false}) {
  final src = yaml ? foldYaml(text) : text;
  final joined = src.replaceAll(RegExp(r'\\\r?\n'), ' ');
  return [
    for (final line in joined.split(RegExp(r'\r?\n')))
      for (final seg in line.split(RegExp(r'&&|\|\||;|\|')))
        if (_buildCommand.hasMatch(seg)) seg.trim(),
  ];
}

/// One problem per offending `flutter build` command found in [text].
List<String> buildNumberViolations(String text, {String source = '<text>', bool yaml = false}) {
  final out = <String>[];
  for (final cmd in buildCommands(text, yaml: yaml)) {
    // Each word is unquoted before any check: to flutter, "-DAPP_BUILD=9" and
    // '--build-number=7' are the bare words (M33 PK-6, CN-4 R2-1).
    final tokens =
        cmd.split(RegExp(r'\s+')).map((w) => _unquote(_word(w))).where((t) => t.isNotEmpty).toList();
    final buildNumbers = <String>[];
    final appBuilds = <String>[];
    final unknown = <String>[];
    void define(String raw) {
      final v = _unquote(raw);
      if (v.startsWith('APP_BUILD=')) {
        appBuilds.add(_unquote(v.substring('APP_BUILD='.length)));
      } else if (v.contains('APP_BUILD')) {
        unknown.add(raw);
      }
    }

    for (var j = 0; j < tokens.length; j++) {
      final t = tokens[j];
      final next = j + 1 < tokens.length ? tokens[j + 1] : null;
      final eq = t.indexOf('=');
      final name = eq < 0 ? t : t.substring(0, eq);
      if (t.startsWith('--build-number=')) {
        buildNumbers.add(_unquote(t.substring('--build-number='.length)));
      } else if (t == '--build-number' && next != null) {
        buildNumbers.add(_unquote(next));
        j++;
      } else if (_longDefine.contains(name) && eq >= 0) {
        define(t.substring(eq + 1)); // --dart-define=K=V, --DartDefines=K=V
      } else if ((_longDefine.contains(t) || t == '-D') && next != null) {
        define(next); // --dart-define K=V, -D K=V
        j++;
      } else if (t.startsWith('-D') && !t.startsWith('--')) {
        define(t.substring(2)); // -DK=V
      } else if (t.contains('APP_BUILD') && (t.startsWith('-') || _unquote(t).startsWith('APP_BUILD'))) {
        unknown.add(t); // e.g. -vDAPP_BUILD=9: an APP_BUILD this checker cannot place
      }
    }
    if (buildNumbers.isEmpty && appBuilds.isEmpty && unknown.isEmpty) continue; // pubspec +N on both sides
    final where = '$source: $cmd';
    if (unknown.isNotEmpty) {
      out.add('$where -- APP_BUILD in a spelling this guard cannot read: ${unknown.join(' ')}');
    } else if (buildNumbers.length != 1 || appBuilds.length != 1) {
      out.add('$where -- needs exactly one --build-number and one '
          '--dart-define=APP_BUILD (found ${buildNumbers.length} / ${appBuilds.length})');
    } else if (buildNumbers.single != appBuilds.single) {
      out.add('$where -- --build-number=${buildNumbers.single} but APP_BUILD=${appBuilds.single}');
    } else if (buildNumbers.single.isEmpty) {
      out.add('$where -- empty build number');
    }
  }
  return out;
}

bool _isYaml(String path) => RegExp(r'\.ya?ml$').hasMatch(path);

/// A directory holding a stub `flutter` that only echoes its arguments. Every
/// wrapper call in this file puts it first on PATH, so a wrapper that stops
/// honouring the dry-run switch reaches the stub (and the test fails on the
/// missing marker) instead of starting a real build.
late final Directory _stubDir;

void _makeStub() {
  _stubDir = Directory.systemTemp.createTempSync('cn4_stub_');
  final stub = File('${_stubDir.path}/flutter')
    ..writeAsStringSync('#!/usr/bin/env bash\necho "STUB_FLUTTER \$*"\n');
  final chmod = Process.runSync('chmod', ['755', stub.path]);
  expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
}

Map<String, String> _stubPath() => {'PATH': '${_stubDir.path}:${Platform.environment['PATH']}'};

Future<ProcessResult> _dryRun(List<String> args, {Map<String, String>? env}) => Process.run(
      'bash',
      [wrapperPath, ...args],
      environment: {dryRunVar: '1', ..._stubPath(), ...?env},
    );

/// The flutter argv the wrapper printed (one argument per line after the
/// `DRY_RUN:` marker).
List<String> _argv(ProcessResult r) {
  final lines = (r.stdout as String).split('\n');
  final at = lines.indexOf('DRY_RUN:');
  expect(at, greaterThanOrEqualTo(0), reason: 'no DRY_RUN marker in: ${r.stdout}\n${r.stderr}');
  return lines.skip(at + 1).where((l) => l.isNotEmpty).toList();
}

String? _value(List<String> argv, String prefix) {
  final hits = argv.where((a) => a.startsWith(prefix)).toList();
  expect(hits.length, 1, reason: 'expected one $prefix in $argv');
  return hits.single.substring(prefix.length);
}

int _pubspecBuild() {
  final m = RegExp(r'^version:\s*[^+\s]+\+(\d+)', multiLine: true)
      .firstMatch(File('pubspec.yaml').readAsStringSync());
  expect(m, isNotNull, reason: 'pubspec.yaml has no +build number');
  return int.parse(m!.group(1)!);
}

/// Every spelling of a caller-supplied APP_BUILD that Flutter would accept
/// (plus `--dart-defines`, which it would reject; refused anyway).
const callerAppBuildSpellings = [
  ['--dart-define=APP_BUILD=9'],
  ['--dart-define', 'APP_BUILD=9'],
  ['--dart-define="APP_BUILD=9"'],
  ['-DAPP_BUILD=9'],
  ['-D', 'APP_BUILD=9'],
  ['--DartDefines=APP_BUILD=9'],
  ['--DartDefines', 'APP_BUILD=9'],
  ['--dart-defines=APP_BUILD=9'],
  ['--dart-defines', 'APP_BUILD=9'],
];

void main() {
  setUpAll(_makeStub);
  tearDownAll(() => _stubDir.deleteSync(recursive: true));

  group('the checker itself (negative controls)', () {
    test('flags --build-number without APP_BUILD', () {
      expect(buildNumberViolations('flutter build ipa --build-number=7'), hasLength(1));
      expect(buildNumberViolations('flutter build apk --build-number 7 --release'), hasLength(1));
    });
    test('flags APP_BUILD without --build-number', () {
      expect(buildNumberViolations('flutter build web --dart-define=APP_BUILD=7'), hasLength(1));
    });
    test('flags divergent values, in every spelling', () {
      expect(buildNumberViolations('flutter build ipa --build-number=8 --dart-define=APP_BUILD=7'), hasLength(1));
      expect(buildNumberViolations('flutter build ipa --build-number "\$N" --dart-define APP_BUILD=\$M'), hasLength(1));
      expect(
          buildNumberViolations('flutter build appbundle \\\n  --build-number=9 \\\n  --dart-define="APP_BUILD=7"'),
          hasLength(1));
      expect(buildNumberViolations('`flutter build ipa --build-number=8 --dart-define=APP_BUILD=7`'), hasLength(1));
    });
    test('flags a second, conflicting APP_BUILD', () {
      expect(
          buildNumberViolations(
              'flutter build ipa --build-number=7 --dart-define=APP_BUILD=7 --dart-define=APP_BUILD=8'),
          hasLength(1));
    });

    // S-2: Flutter's -D abbreviation and --DartDefines alias.
    test('flags APP_BUILD given through -D or --DartDefines alone', () {
      for (final c in [
        'flutter build web -DAPP_BUILD=9',
        'flutter build web -D APP_BUILD=9',
        'flutter build web --DartDefines=APP_BUILD=9',
        'flutter build web --DartDefines APP_BUILD=9',
        'flutter build web --dart-defines=APP_BUILD=9',
        "flutter build web -D'APP_BUILD=9'",
      ]) {
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
    });
    test('flags a matching pair plus an extra -D / --DartDefines APP_BUILD', () {
      for (final extra in ['-DAPP_BUILD=8', '-D APP_BUILD=8', '--DartDefines=APP_BUILD=8', '--DartDefines APP_BUILD=8']) {
        final c = 'flutter build ipa --build-number=7 --dart-define=APP_BUILD=7 $extra';
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
    });
    test('flags -D / --DartDefines values that diverge from --build-number', () {
      for (final c in [
        'flutter build ipa --build-number=7 -DAPP_BUILD=8',
        'flutter build ipa --build-number=7 -D APP_BUILD=8',
        'flutter build ipa --build-number=7 --DartDefines=APP_BUILD=8',
      ]) {
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
    });
    test('flags an APP_BUILD it cannot place (fails closed)', () {
      // A grouped short option, or a bare APP_BUILD=… word after some other
      // option, is not a spelling this checker reads: it must fail, not pass.
      for (final c in [
        'flutter build ipa --build-number=7 --dart-define=APP_BUILD=7 -vDAPP_BUILD=8',
        'flutter build ipa --build-number=7 --dart-define=APP_BUILD=7 --some-flag APP_BUILD=8',
      ]) {
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
    });
    // M33 PK-6 / CN-4 R2-1: a whole shell word in quotes is the same argument
    // to flutter as the bare word, so it must be judged the same way.
    test('flags whole-word quoted spellings', () {
      for (final c in [
        'flutter build web "-DAPP_BUILD=9"',
        "flutter build web '--dart-define=APP_BUILD=9'",
        'flutter build web "--DartDefines=APP_BUILD=9"',
        'flutter build web -D "APP_BUILD=9"',
        'flutter build ipa "--build-number=7"',
        "flutter build ipa '--build-number' 7",
        'flutter build ipa --build-number=7 --dart-define=APP_BUILD=7 \'-DAPP_BUILD=8\'',
        'flutter build ipa "--build-number=7" "--dart-define=APP_BUILD=8"',
        'flutter build ipa --build-number=7 --dart-define=APP_BUILD=7 "-vDAPP_BUILD=8"',
      ]) {
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
    });
    test('accepts whole-word quoted spellings with equal values', () {
      for (final c in [
        'flutter build ipa "--build-number=7" "--dart-define=APP_BUILD=7"',
        "flutter build ipa '--build-number' 7 '-DAPP_BUILD=7'",
      ]) {
        expect(buildNumberViolations(c), isEmpty, reason: c);
      }
    });

    // M33 PK-6 / CN-4 R2-1: Flutter's global options (-v, --verbose,
    // --suppress-analytics, --no-color, ...) may come before `build`.
    test('reads commands with global options before build', () {
      for (final c in [
        'flutter --verbose build ipa --build-number=7',
        'flutter -v build web --dart-define=APP_BUILD=9',
        'flutter --suppress-analytics --no-color build apk --build-number 7',
        'cd apps/mobile && flutter -v build ipa --build-number=7 --dart-define=APP_BUILD=8',
      ]) {
        expect(buildCommands(c), hasLength(1), reason: c);
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
      expect(buildNumberViolations('flutter -v build ipa --build-number=7 --dart-define=APP_BUILD=7'), isEmpty);
      // Prose and other subcommands are still not build commands.
      for (final c in ['flutter --version', 'flutter is used to build the app', 'flutter -v test --build-number=7']) {
        expect(buildCommands(c), isEmpty, reason: c);
      }
    });

    // M34 R3-1: a quoted path to flutter (or a command substitution that
    // yields it) puts a quote or `)` between `flutter` and the whitespace.
    test('reads commands whose flutter path is quoted or substituted', () {
      for (final c in [
        '"\$FLUTTER_ROOT/bin/flutter" build ipa --build-number=7 --dart-define=APP_BUILD=8',
        "'\$FLUTTER_ROOT/bin/flutter' build ipa --build-number=7 --dart-define=APP_BUILD=8",
        '"\$(which flutter)" build ipa --build-number=7 --dart-define=APP_BUILD=8',
        "'/opt/flutter/bin/flutter' build apk --build-number 7",
        '\$(which flutter) build web --dart-define=APP_BUILD=9',
        '"\$FLUTTER_ROOT/bin/flutter" -v build ipa --build-number=7',
        'cd apps/mobile && "\$(which flutter)" build ipa --build-number=7 --dart-define=APP_BUILD=8',
      ]) {
        expect(buildCommands(c), hasLength(1), reason: c);
        expect(buildNumberViolations(c), hasLength(1), reason: c);
      }
      for (final c in [
        '"\$FLUTTER_ROOT/bin/flutter" build ipa --build-number=7 --dart-define=APP_BUILD=7',
        "'\$FLUTTER_ROOT/bin/flutter' build ipa",
        '"\$(which flutter)" build ipa --build-number=7 -DAPP_BUILD=7',
      ]) {
        expect(buildCommands(c), hasLength(1), reason: c);
        expect(buildNumberViolations(c), isEmpty, reason: c);
      }
      // Quoted prose and other subcommands are still not build commands.
      for (final c in ['"flutter" is used to build the app', '"\$(which flutter)" test --build-number=7']) {
        expect(buildCommands(c), isEmpty, reason: c);
      }
    });

    test('accepts equal values in the -D / --DartDefines spellings', () {
      for (final c in [
        'flutter build ipa --build-number=7 -DAPP_BUILD=7',
        'flutter build ipa --build-number=7 -D APP_BUILD=7',
        'flutter build ipa --build-number=7 --DartDefines=APP_BUILD=7',
      ]) {
        expect(buildNumberViolations(c), isEmpty, reason: c);
      }
    });

    // S-3: commands that are not one-per-line shell text.
    test('reads a YAML folded command written without backslashes', () {
      const folded = 'jobs:\n  b:\n    steps:\n      - name: build\n        run: >\n'
          '          flutter build ipa\n          --build-number=7\n      - name: next\n        run: echo hi\n';
      expect(buildNumberViolations(folded, yaml: true), hasLength(1));
      const plain = 'steps:\n  - run: flutter build ipa\n      --build-number=7\n  - run: echo ok\n';
      expect(buildNumberViolations(plain, yaml: true), hasLength(1));
      const ok = 'steps:\n  - run: >-\n      flutter build ipa\n      --build-number=7\n'
          '      --dart-define=APP_BUILD=7\n';
      expect(buildNumberViolations(ok, yaml: true), isEmpty);
    });
    test('judges two commands on one line separately', () {
      expect(
          buildNumberViolations(
              'flutter build apk --build-number=7 && flutter build ipa --dart-define=APP_BUILD=7'),
          hasLength(2));
      expect(
          buildNumberViolations(
              'flutter build apk --build-number=7 --dart-define=APP_BUILD=7; flutter build ipa --build-number=8'),
          hasLength(1));
    });
    test('reads package.json scripts (JSON-quoted, &&-chained)', () {
      const pkg = '{"scripts": {\n'
          '  "a": "cd apps/mobile && flutter build ipa --build-number=7",\n'
          '  "b": "cd apps/mobile && flutter build ipa --build-number=7 --dart-define=APP_BUILD=\\"7\\""\n'
          '}}';
      expect(buildNumberViolations(pkg), hasLength(1));
      // A quoted flutter path is JSON-escaped in the raw text, so `flutter` is
      // followed by a backslash before the quote (M34 R3-1 round 2).
      const quoted = '{"scripts": {\n'
          '  "c": "cd apps/mobile && \\"\$FLUTTER_ROOT/bin/flutter\\" build ipa --build-number=7",\n'
          '  "d": "cd apps/mobile && \\"\$FLUTTER_ROOT/bin/flutter\\" build ipa --build-number=7 -DAPP_BUILD=7"\n'
          '}}';
      expect(buildCommands(quoted), hasLength(2));
      expect(buildNumberViolations(quoted), hasLength(1));
    });

    test('accepts equal values and commands that set neither', () {
      expect(buildNumberViolations('flutter build ipa --build-number=7 --dart-define=APP_BUILD=7'), isEmpty);
      expect(
          buildNumberViolations('flutter build appbundle \\\n  --build-number "\$N" \\\n  --dart-define=APP_BUILD="\$N"'),
          isEmpty);
      expect(buildNumberViolations('flutter build web --dart-define-from-file=dart_defines/qa.json'), isEmpty);
      expect(buildNumberViolations('flutter build web -DAPP_ENV=qa --DartDefines=FOO=1'), isEmpty);
    });
  });

  group('documented build commands', () {
    test('every build doc/script/workflow keeps --build-number and APP_BUILD equal', () {
      final files = buildCommandSources();
      final paths = {for (final f in files) File(f.path).absolute.uri.normalizePath().toFilePath()};
      for (final p in mustScan) {
        final abs = File(p).absolute.uri.normalizePath().toFilePath();
        expect(File(p).existsSync(), isTrue, reason: '$p is missing');
        expect(paths, contains(abs), reason: '$p is not reached by the scan');
      }
      final problems = <String>[];
      var commands = 0;
      final perFile = <String, int>{};
      for (final f in files) {
        final text = f.readAsStringSync();
        final yaml = _isYaml(f.path);
        final n = buildCommands(text, yaml: yaml).length;
        commands += n;
        perFile[File(f.path).absolute.uri.normalizePath().toFilePath()] = n;
        problems.addAll(buildNumberViolations(text, source: f.path, yaml: yaml));
      }
      // Reachability: the scan really reads the commands it claims to cover.
      expect(perFile[File('$repoRoot/package.json').absolute.uri.normalizePath().toFilePath()],
          greaterThanOrEqualTo(3));
      expect(perFile[File('$repoRoot/.github/workflows/ci.yml').absolute.uri.normalizePath().toFilePath()],
          greaterThanOrEqualTo(1));
      expect(perFile[File(wrapperPath).absolute.uri.normalizePath().toFilePath()], greaterThanOrEqualTo(1));
      expect(commands, greaterThan(10));
      expect(problems, isEmpty, reason: problems.join('\n'));
    });

    test('no define file sets APP_BUILD (it would fight --build-number)', () {
      final files = Directory('dart_defines').listSync().whereType<File>().where((f) => f.path.endsWith('.json'));
      expect(files, isNotEmpty);
      for (final f in files) {
        expect(f.readAsStringSync().contains('APP_BUILD'), isFalse, reason: '${f.path} sets APP_BUILD');
      }
    });

    test('dart_defines/README.md tells builders to use the wrapper', () {
      expect(File('dart_defines/README.md').readAsStringSync(), contains(wrapperPath));
    });
  });

  group('the wrapper keeps the two equal', () {
    test('default: both are pubspec.yaml\'s +N', () async {
      final r = await _dryRun(['web', '--dart-define-from-file=dart_defines/qa.json']);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final argv = _argv(r);
      final n = '${_pubspecBuild()}';
      expect(argv.take(3), ['flutter', 'build', 'web']);
      expect(_value(argv, '--build-number='), n);
      expect(_value(argv, '--dart-define=APP_BUILD='), n);
      expect(argv, contains('--dart-define-from-file=dart_defines/qa.json'));
    });

    test('an explicit build number reaches both, in either spelling', () async {
      for (final args in [
        ['ipa', '--build-number=42', '--release'],
        ['ipa', '--build-number', '42', '--release'],
      ]) {
        final r = await _dryRun(args);
        expect(r.exitCode, 0, reason: '$args: ${r.stderr}');
        final argv = _argv(r);
        expect(_value(argv, '--build-number='), '42');
        expect(_value(argv, '--dart-define=APP_BUILD='), '42');
        expect(argv, contains('--release'));
      }
    });

    test('other defines pass through in every spelling', () async {
      final r = await _dryRun(
          ['web', '-DAPP_ENV=qa', '-D', 'FOO=1', '--DartDefines=BAR=2', '--dart-define', 'BAZ=3']);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final argv = _argv(r);
      expect(argv.skip(5), ['-DAPP_ENV=qa', '-D', 'FOO=1', '--DartDefines=BAR=2', '--dart-define', 'BAZ=3']);
    });

    test('an ambient BUILD_NUMBER (set by some CI systems) is ignored', () async {
      final r = await _dryRun(['appbundle'], env: {'BUILD_NUMBER': '1234'});
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final argv = _argv(r);
      final n = '${_pubspecBuild()}';
      expect(_value(argv, '--build-number='), n);
      expect(_value(argv, '--dart-define=APP_BUILD='), n);
    });

    // S-1: every spelling Flutter accepts for a define.
    test('refuses a caller-supplied APP_BUILD in every define spelling', () async {
      for (final spelling in callerAppBuildSpellings) {
        for (final args in [
          ['ipa', ...spelling],
          ['ipa', '--build-number=9', ...spelling],
          ['web', '--release', ...spelling, '--split-debug-info=x'],
          ['ipa', '--', ...spelling],
        ]) {
          final r = await _dryRun(args);
          expect(r.exitCode, 2, reason: '$args was accepted: ${r.stdout}');
          expect(r.stdout, isNot(contains('DRY_RUN:')), reason: '$args');
          expect(r.stderr, contains('do not pass APP_BUILD'), reason: '$args: ${r.stderr}');
        }
      }
    });

    test('refuses a define file that sets APP_BUILD', () async {
      final dir = Directory.systemTemp.createTempSync('cn4_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final f = File('${dir.path}/x.json')..writeAsStringSync('{"APP_BUILD": "5"}');
      final r = await _dryRun(['ipa', '--dart-define-from-file=${f.path}']);
      expect(r.exitCode, 2);
      expect(r.stdout, isNot(contains('DRY_RUN:')));
      expect(r.stderr, contains('sets APP_BUILD'));
    });

    test('refuses a non-integer or conflicting build number', () async {
      for (final args in [
        ['ipa', '--build-number=1.2'],
        ['ipa', '--build-number=abc'],
        ['ipa', '--build-number='],
        ['ipa', '--build-number'],
        ['ipa', '--build-number=3', '--build-number=4'],
        ['ipa', '--build-number=2100000001'],
      ]) {
        final r = await _dryRun(args);
        expect(r.exitCode, 2, reason: '$args was accepted');
        expect(r.stdout, isNot(contains('DRY_RUN:')));
      }
    });

    test('refuses a missing target', () async {
      final r = await _dryRun([]);
      expect(r.exitCode, 2);
    });

    // S-5: the dry-run switch is project-specific. A generic DRY_RUN=1 that a
    // CI job set for something else must not turn the build into a no-op. A
    // stub `flutter` first on PATH proves the real exec path runs (no real
    // flutter is started).
    test('a generic DRY_RUN=1 does not skip the build', () async {
      final r = await Process.run('bash', [wrapperPath, 'web', '--build-number=5'], environment: {
        'DRY_RUN': '1',
        dryRunVar: '0',
        ..._stubPath(),
      });
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(r.stdout, isNot(contains('DRY_RUN:')));
      expect(r.stdout, contains('STUB_FLUTTER build web --build-number=5 --dart-define=APP_BUILD=5'));
    });
  });
}
