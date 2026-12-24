import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 19 · RV-REST L-6 (M18 lib review) · a ticker restarted by hand
// within one microtask of a reader's first listen.
//
// `watchTableChanges` (lib/core/realtime/realtime.dart) skips a restarted ticker's
// first 0 as "initial" until that ticker has answered once. If a ticker were
// invalidated or refreshed again before its first 0 was delivered (a
// one-microtask window), the second restart's 0 would be skipped too, and a
// change in that window would not reach the reader. The review found no
// reachable case: nothing in lib/ invalidates or refreshes a ticker; the two
// own-row tickers restart with the member, whose change their readers watch
// anyway. No change was needed — this guard keeps it that way: a ticker
// restarted by hand needs `watchTableChanges` to carry a generation first (the
// review's suggested fix).
//
// HOW TO SEE IT FAIL: add `ref.invalidate(tableTickerProvider('x'));` to any
// lib file (post/rvrest/mut_l6_invalidate.log) — or, since M19 R-6, the same
// call wrapped over two lines, or through a variable
// (failfirst/review/r6_*.log).

void main() {
  test('nothing in lib/ invalidates or refreshes a table ticker', () {
    // M19 · R-6: each file is read whole, so a call `dart format` wraps
    // (`ref.invalidate(\n    tableTickerProvider(...))`) is still seen
    // (`\s` crosses the newline), and so is a ticker kept in a variable
    // first. A `//` comment is dropped only where it starts a comment (at a
    // line start or after whitespace), not inside a URL.
    final byHand = RegExp(r'\b(invalidate|refresh)\s*\(\s*tableTickerProvider');
    final alias = RegExp(r'\b(\w+)\s*=\s*tableTickerProvider\b');
    final comment = RegExp(r'(^|[ \t])//[^\n]*', multiLine: true);
    final offenders = <String>[];
    for (final f
        in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final code = f
          .readAsStringSync()
          .replaceAllMapped(comment, (m) => m[1]!); // keeps line numbers
      int lineOf(int at) => '\n'.allMatches(code.substring(0, at)).length + 1;
      for (final m in byHand.allMatches(code)) {
        offenders.add('${f.path}:${lineOf(m.start)}');
      }
      for (final a in alias.allMatches(code)) {
        final viaAlias = RegExp(
            '\\b(invalidate|refresh)\\s*\\(\\s*${RegExp.escape(a[1]!)}\\b');
        for (final m in viaAlias.allMatches(code)) {
          offenders.add('${f.path}:${lineOf(m.start)} (via ${a[1]})');
        }
      }
    }
    expect(offenders, isEmpty,
        reason: 'a ticker restarted by hand can lose a change (L-6): give '
            'watchTableChanges a generation before doing this');
  });

  test('premise: the ticker the guard names is the one realtime.dart reads',
      () {
    final src = File('lib/core/realtime/realtime.dart').readAsStringSync();
    expect(src, contains('final tableTickerProvider ='));
    expect(src, contains('ref.listen<AsyncValue<int>>(tableTickerProvider('));
  });
}
