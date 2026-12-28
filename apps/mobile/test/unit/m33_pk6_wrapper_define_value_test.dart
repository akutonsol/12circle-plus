// M33 PK-6 / CN-4 W4 · scripts/flutter_build.sh must read the argument after
// a define option (-D, --dart-define, --DartDefines) as that define's value,
// never as one of its own options. That is how Flutter's argument parser
// reads it (package:args takes the next argument as an option's value
// whatever it looks like), so the wrapper and Flutter agree on which
// arguments are a build number.
//
// The mutant this closes (W4) drops `-D` from the "skip the value" case at
// flutter_build.sh:55. Plain `-D FOO=1` gives the same output either way, so
// only a value that looks like one of the wrapper's options tells them apart.
//
// The wrapper runs in dry-run mode with a stub `flutter` first on PATH, so no
// real build can start even if the dry-run switch stops working. Nothing in
// scripts/ is edited.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _wrapper = 'scripts/flutter_build.sh';

late final Directory _stubDir;

Future<ProcessResult> _dryRun(List<String> args) => Process.run(
      'bash',
      [_wrapper, ...args],
      environment: {
        'FLUTTER_BUILD_SH_DRY_RUN': '1',
        'PATH': '${_stubDir.path}:${Platform.environment['PATH']}',
      },
    );

List<String> _argv(ProcessResult r) {
  expect(r.exitCode, 0, reason: 'exit ${r.exitCode}: ${r.stdout}\n${r.stderr}');
  final lines = (r.stdout as String).split('\n');
  final at = lines.indexOf('DRY_RUN:');
  expect(at, greaterThanOrEqualTo(0), reason: 'no DRY_RUN marker in: ${r.stdout}');
  return lines.skip(at + 1).where((l) => l.isNotEmpty).toList();
}

int _pubspecBuild() {
  final m = RegExp(r'^version:\s*[^+\s]+\+(\d+)', multiLine: true)
      .firstMatch(File('pubspec.yaml').readAsStringSync());
  expect(m, isNotNull, reason: 'pubspec.yaml has no +build number');
  return int.parse(m!.group(1)!);
}

const _defineOptions = ['-D', '--dart-define', '--DartDefines'];

/// A value that cannot be pubspec's +N, so "the wrapper took it as the build
/// number" and "the wrapper used pubspec" can never look the same.
const _decoy = '987654';

void main() {
  setUpAll(() {
    _stubDir = Directory.systemTemp.createTempSync('m33_pk6_stub_');
    final stub = File('${_stubDir.path}/flutter')
      ..writeAsStringSync('#!/usr/bin/env bash\necho "STUB_FLUTTER \$*"\n');
    final chmod = Process.runSync('chmod', ['755', stub.path]);
    expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
    expect('${_pubspecBuild()}', isNot(_decoy));
  });
  tearDownAll(() => _stubDir.deleteSync(recursive: true));

  for (final opt in _defineOptions) {
    group('$opt <value>: the value is the define\'s, not the wrapper\'s', () {
      test('$opt --build-number=N leaves the build number at pubspec\'s +N', () async {
        final argv = _argv(await _dryRun(['web', opt, '--build-number=$_decoy']));
        final n = '${_pubspecBuild()}';
        expect(argv.take(5), ['flutter', 'build', 'web', '--build-number=$n', '--dart-define=APP_BUILD=$n']);
        expect(argv.skip(5), [opt, '--build-number=$_decoy'], reason: 'the pair must reach flutter unchanged');
      });

      test('$opt --build-number (split) does not consume the following word', () async {
        final argv = _argv(await _dryRun(['web', opt, '--build-number', _decoy]));
        final n = '${_pubspecBuild()}';
        expect(argv.take(5), ['flutter', 'build', 'web', '--build-number=$n', '--dart-define=APP_BUILD=$n']);
        expect(argv.skip(5), [opt, '--build-number', _decoy]);
      });

      test('an explicit build number plus $opt --build-number=M keeps the explicit one', () async {
        final argv = _argv(await _dryRun(['ipa', '--build-number=7', opt, '--build-number=$_decoy']));
        expect(argv.take(5), ['flutter', 'build', 'ipa', '--build-number=7', '--dart-define=APP_BUILD=7']);
        expect(argv.skip(5), [opt, '--build-number=$_decoy']);
      });

      test('$opt --dart-define-from-file=<missing> is a value, not a file to check', () async {
        final argv = _argv(await _dryRun(['web', opt, '--dart-define-from-file=no/such/file.json']));
        expect(argv.skip(5), [opt, '--dart-define-from-file=no/such/file.json']);
      });

      test('$opt as the last argument is refused (it needs a value)', () async {
        final r = await _dryRun(['web', opt]);
        expect(r.exitCode, 2, reason: '${r.stdout}');
        expect(r.stdout, isNot(contains('DRY_RUN:')));
        expect(r.stderr, contains('$opt needs a value'));
      });
    });
  }
}
