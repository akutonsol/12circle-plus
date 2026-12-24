import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Mission 25 · FIX5 · a ratchet over lib/ for M25-SEC-04 / M25-DI-06 /
// REVIEW_W7 N8.
//
// A write site takes its ProviderContainer before the first await (P0-FL-59d)
// and refreshes through it once the write lands. After A -> B -> A that
// container is A's FIRST one, disposed by AccountScope: the refresh does
// nothing, and A's new screens keep the pre-write state. FIX5 routes every
// such refresh through `refreshForAccount` (account_scope.dart), which acts on
// the container A's generation holds NOW.
//
// This guard finds, in every lib/ file (comments removed), a refresh made
// directly through a captured container: a name bound to
// `ProviderScope.containerOf(…)` or `ref.container` (or an alias of one) that
// is then `.invalidate(`d / `.refresh(`ed, or handed to one of the app's
// refresh helpers. Inside `refreshForAccount(container, owner, (c) => …)` the
// refresh is made through the callback's own `c`, which is not a captured
// name, so it is not counted; the captured name used there again would be.
// Today's remaining sites are listed below, each with its FIX5
// verdict (impl/FIX5/notes.md); any other count fails. A new site should use
// `refreshForAccount`; a deliberate one raises its file's count here, with
// the reason.
//
// Mission 26 · W2 · M25-TIA-13: a count per file absorbed a fixed site
// swapped for a new one. Each site is now pinned by its file, the declaration
// it is in and its line's text (as touch_target_guard_test.dart pins its
// sites), at today's exact count. The detector also sees a container found
// from a context and refreshed at once (`ProviderScope.containerOf(…)
// .invalidate`), a family's controller (`read(x(id).notifier)`), `.state +=`
// / `--`, a captured container handed to a function of the file that
// refreshes what it is given, a notifier's `_ref.container`, and a capture
// renamed through a cast, a `!` or parentheses. A second ratchet pins each
// refresh made through the widget's (or notifier's) own `ref` after an
// `await` in the same declaration — the mounted-gated re-read that
// A -> B -> A skips (M25-SEC-04 R3, M26-TRI-04) — so a new one OF THE FORMS
// IT LISTS fails, in a private helper or anywhere else.
//
// Mission 26 · W5 · REVIEW_W2 F1: the second ratchet is a ratchet over the
// forms it lists, not over every re-read (the header said "anywhere else").
// It now also sees: a function of the file that refreshes the ref it is
// given, called with `ref` after an await (`_refreshX(ref)`); a refresh
// inside a `.then(…)` / `.whenComplete(…)` callback, which runs after the
// future as an await would; `this.ref`; a WidgetRef or Ref not named `ref`
// (a typed parameter, or a `Consumer` builder's second argument); and a
// notifier's `refresh()` / `reload()` through `ref.read(x.notifier)`. Still
// not seen, among others: a ref kept in a field under another name, a
// re-read made by a callee in another file, or a refresh scheduled through
// a Timer or `Future.delayed`.
//
// It reads every .dart file under lib/ and imports nothing from lib/. It
// does not prove an await comes first: it is a ratchet, not a proof.
// HOW TO SEE IT FAIL: impl/FIX5/logs/mut_GUARD_*.log;
// mission26/impl/W2/logs/mut_guard_*.log.

/// Today's direct refreshes through a captured container: `file · the
/// declaration it is in · the line`, and how many times.
///
/// M26 · W2: settings_screen.dart 3 -> 0 (REVIEW_FIX5 N4: the coaching-mode
/// sheet's three re-reads now go through `refreshForAccount`, ahead of its
/// mounted return). active_workout_screen.dart 5 -> 2 (REVIEW_TIDY3-T4: the
/// active session, Finish's one and End's two, is re-read through
/// `refreshForAccount` ahead of the alive-return).
const _allowed = <String, int>{
  // Finish / End: the restoration is re-read on [app] only while the app's
  // state is alive, and only for the workout still in memory (End:
  // `isStillThis`): it hydrates the in-memory workout, so in another
  // generation it could overwrite a workout open there. Left as in BASE
  // (REVIEW_TIDY3-T4: the decision-free part was the active session).
  'lib/features/workout/presentation/active_workout_screen.dart · '
      '_completeWorkout · app.invalidate(activeWorkoutRestorationProvider);': 1,
  'lib/features/workout/presentation/active_workout_screen.dart · '
      '_endWorkoutOnce · app.invalidate(activeWorkoutRestorationProvider);': 1,
  // M26 · W2: seen by the new `containerOf(…).invalidate` pattern; not the
  // A -> B -> A class. initState: no await, the container of the scope the
  // screen is in now. build (View packages): after `await Navigator.push`
  // and `if (!context.mounted) return`, the container found from a mounted
  // context is the live one (after A -> B -> A the push never returns).
  'lib/features/coach/presentation/coach_marketplace_screen.dart · '
      'initState · ProviderScope.containerOf(context, listen: false)': 1,
  'lib/features/coach/presentation/coach_marketplace_screen.dart · '
      'build · ProviderScope.containerOf(context, listen: false)': 1,
};

/// Today's refreshes through the widget's or notifier's own `ref` after an
/// `await` in the same declaration: `file · declaration · line`, and how many
/// times. Each is the R3 form (a re-read that runs only while what started
/// the write is mounted); its verdict is in mission26/impl/W2/notes.md (fixed
/// elsewhere in that file, not a defect, or another batch's site). A fixed
/// site leaves this list; a new one should use `refreshForAccount`.
const _allowedAfterAwait = <String, int>{
  // Not defects (mission26/impl/W2/notes.md). The AccountChangedError paths:
  // the error is thrown while another account is signed in, and any later
  // generation of the owner is built after the write and reads it
  // (refreshForAccount would do nothing then either).
  'lib/features/dashboard/presentation/coach_dashboard_screen.dart · _approveRequest · if (mounted && isSignedIn(owner)) ref.invalidate(pendingRequestsProvider);':
      1,
  'lib/features/dashboard/presentation/coach_dashboard_screen.dart · _declineRequest · if (mounted && isSignedIn(owner)) ref.invalidate(pendingRequestsProvider);':
      1,
  'lib/features/payments/presentation/manage_subscription_screen.dart · _stopCoach · if (stillSignedIn(owner) && mounted) _refreshCoaching(ref.invalidate);':
      1,
  // Same generation only: the editor's `pop(true)` (after A -> B -> A the
  // editor re-reads through refreshForAccount itself, M26 · W2), and a route's
  // return (after A -> B -> A the pushed route never returns; the pushed
  // CreateClassScreen and IntegrationsScreen re-read through
  // refreshForAccount themselves, M26 · FOLLOW1).
  'lib/features/coach/presentation/coach_packages_screen.dart · _edit · if (saved == true && mounted) ref.invalidate(myPackagesProvider);':
      1,
  'lib/features/classes/presentation/classes_screen.dart · build · ref.read(refreshClassesProvider.notifier).state++;':
      1,
  'lib/features/classes/presentation/coach_classes_screen.dart · build · if (created == true) ref.read(refreshClassesProvider.notifier).state++;':
      1,
  'lib/features/profile/presentation/profile_screen.dart · _openConnectedApps · if (context.mounted) ref.invalidate(connectedAppsCountProvider);':
      1,
  // Not defects (M26 · W2, TRIAGE_M26 M26-TRI-04 claims corrected): Checkout
  // writes nothing `coach_plan_tier()` reads (the webhook's `subscriptions`
  // row does, and payment_result_screen.dart re-reads it); the warm-up answer
  // is read only from the start's own fresh session.
  'lib/features/payments/presentation/coach_plan_screen.dart · _subscribe · ref.invalidate(coachPlanTierProvider);':
      1,
  'lib/features/workout/presentation/active_workout_screen.dart · _acknowledgeWarmup · ref.invalidate(activeSessionProvider);':
      1,
  'lib/features/workout/presentation/active_workout_screen.dart · _acknowledgeWarmup · ref.invalidate(activeWorkoutRestorationProvider);':
      1,
  // M26 · W4 and M26 · FOLLOW1: the pins of the other A -> B -> A sites (W4's
  // five; active_workout _startSession / _ensureSession; the dashboard's
  // notification sheet ×4; daily_checkin _submit ×5; coach_checkin_review
  // _submit; coach_marketplace _requestCoach ×2; class_detail _book;
  // app_router _redeemInvite ×4) are gone: each now refreshes through
  // refreshForAccount (mission26/impl/W4 and FOLLOW1 notes.md).
};

/// The app's refresh lists that take a container (`_refreshProgramDays`
/// takes the owner too since FIX5, and refreshes through the helper).
/// M25 · TIDY3: `_refreshWhatAFinishChanged` too, so calling it on the
/// captured container instead of through `refreshForAccount` is counted.
/// M26 · W2: a function of the same file that refreshes the container it is
/// given is found by the detector itself ([_refreshingFunctions]).
const _helpers = [
  'refreshAfterAbandoned',
  '_refreshWhatAFinishChanged',
  'rereadClientPageAfterWrite',
  'refreshExerciseLists',
  'refreshAfterMealLogged',
];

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

/// [code] from the quote at [i] to just past the literal's close (Dart's
/// single, double, triple and raw quotes; `\` escapes; `${…}`
/// interpolations, which may hold strings and line breaks of their own).
/// M26 · W2: for the brace depth of [_declarations] and the bodies of
/// [_bodyFrom].
int _pastLiteral(String code, int i) {
  final n = code.length;
  final raw = i > 0 &&
      'rR'.contains(code[i - 1]) &&
      (i < 2 || !RegExp(r'[A-Za-z0-9_$]').hasMatch(code[i - 2]));
  final quote = code[i];
  final close = code.startsWith(quote * 3, i) ? quote * 3 : quote;
  var j = i + close.length;
  while (j < n) {
    if (!raw && code[j] == r'\') {
      j += 2;
    } else if (!raw && code.startsWith(r'${', j)) {
      j = _pastInterpolation(code, j + 2);
    } else if (code.startsWith(close, j)) {
      return j + close.length;
    } else if (close.length == 1 && code[j] == '\n') {
      return j;
    } else {
      j++;
    }
  }
  return n;
}

/// [code] from just inside a `${` to just past its `}`.
int _pastInterpolation(String code, int j) {
  var depth = 0;
  while (j < code.length) {
    final ch = code[j];
    if (ch == "'" || ch == '"') {
      j = _pastLiteral(code, j);
      continue;
    }
    if (ch == '{') depth++;
    if (ch == '}' && depth-- == 0) return j + 1;
    j++;
  }
  return j;
}

/// The brace depth at the start of each line of [code].
List<int> _depthAtLines(String code) {
  final depths = <int>[0];
  var depth = 0;
  var i = 0;
  while (i < code.length) {
    final ch = code[i];
    if (ch == "'" || ch == '"') {
      final end = _pastLiteral(code, i);
      for (final _ in '\n'.allMatches(code.substring(i, end))) {
        depths.add(depth);
      }
      i = end;
      continue;
    }
    if (ch == '{') depth++;
    if (ch == '}') depth--;
    if (ch == '\n') depths.add(depth);
    i++;
  }
  return depths;
}

/// The name a declaration line declares: a type, or the first name followed
/// by `(` or `=` (`Future<void> _save() async {` -> `_save`).
String? _nameOf(String line) {
  final type =
      RegExp(r'\b(?:class|mixin|extension|enum)\s+(\w+)').firstMatch(line);
  if (type != null) return type.group(1);
  return RegExp(r'([A-Za-z_$][\w$]*)\s*(?:<[^()=]*>)?\s*(?:\(|=(?!=))')
      .firstMatch(line)
      ?.group(1);
}

/// M26 · W2: where each declaration of [code] starts, and its name: a
/// top-level one (indent 0, outside every block) or a member of a class,
/// mixin, extension or enum (indent 2, directly in its body).
List<(int, String)> _declarations(String code) {
  final lines = code.split('\n');
  final depths = _depthAtLines(code);
  final out = <(int, String)>[];
  var typeBody = false;
  var offset = 0;
  for (var l = 0; l < lines.length; l++) {
    final line = lines[l];
    final depth = l < depths.length ? depths[l] : 0;
    final top = depth == 0 && RegExp(r'^[A-Za-z_$]').hasMatch(line);
    final member =
        depth == 1 && typeBody && RegExp(r'^  [A-Za-z_$]').hasMatch(line);
    if (top) {
      typeBody = RegExp(r'\b(?:class|mixin|extension|enum)\b').hasMatch(line);
    }
    if (top || member) {
      final name = _nameOf(line);
      if (name != null) out.add((offset, name));
    }
    offset += line.length + 1;
  }
  return out;
}

/// The declaration [offset] is in (`?` before the first).
String _declarationAt(List<(int, String)> declarations, int offset) {
  var name = '?';
  for (final (start, n) in declarations) {
    if (start > offset) break;
    name = n;
  }
  return name;
}

/// The line of [code] at [offset], trimmed, its spaces collapsed.
String _lineText(String code, int offset) {
  final start = code.lastIndexOf('\n', offset) + 1;
  final end = code.indexOf('\n', offset);
  return code
      .substring(start, end < 0 ? code.length : end)
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');
}

/// [offsets] of [code] in [path], pinned: `path · declaration · line`, and
/// how many times each.
Map<String, int> _pins(String path, String code, List<int> offsets) {
  final declarations = _declarations(code);
  final out = <String, int>{};
  for (final o in offsets) {
    final key =
        '$path · ${_declarationAt(declarations, o)} · ${_lineText(code, o)}';
    out[key] = (out[key] ?? 0) + 1;
  }
  return out;
}

/// The body of the function whose parameter list opens at [open] (`{ … }`,
/// or `=> …;`); null for one without a body.
String? _bodyFrom(String code, int open) {
  final n = code.length;
  var i = open;
  var depth = 0;
  // Past the parameter list.
  while (i < n) {
    final ch = code[i];
    if (ch == "'" || ch == '"') {
      i = _pastLiteral(code, i);
      continue;
    }
    if (ch == '(') depth++;
    if (ch == ')' && --depth == 0) break;
    i++;
  }
  final rest =
      RegExp(r'\)\s*(?:async\*?|sync\*)?\s*(\{|=>)').matchAsPrefix(code, i);
  if (rest == null) return null;
  final from = rest.start + rest.group(0)!.length - rest.group(1)!.length;
  final arrow = rest.group(1) == '=>';
  depth = 0;
  i = from;
  while (i < n) {
    final ch = code[i];
    if (ch == "'" || ch == '"') {
      i = _pastLiteral(code, i);
      continue;
    }
    if ('({['.contains(ch)) depth++;
    if (')}]'.contains(ch)) depth--;
    if (!arrow && ch == '}' && depth == 0) return code.substring(from, i + 1);
    if (arrow && (ch == ';' && depth == 0 || depth < 0)) {
      return code.substring(from, i);
    }
    i++;
  }
  return null;
}

/// M26 · W2: the functions of [code] that refresh a container (or ref) they
/// are given: a captured container handed to one is refreshed through it.
Set<String> _refreshingFunctions(String code) {
  final found = <String>{};
  final declaration = RegExp(r'\b([A-Za-z_$][\w$]*)\s*\([^()]*?'
      r'\b(?:ProviderContainer|Ref|WidgetRef)\??\s+(\w+)\s*[,)\]}=]');
  for (final m in declaration.allMatches(code)) {
    final body = _bodyFrom(code, m.start + m.group(0)!.indexOf('('));
    if (body == null) continue;
    final param = RegExp.escape(m.group(2)!);
    if (RegExp('(?<![\\w\$.])$param\\s*\\.\\s*(?:invalidate|refresh)\\b')
        .hasMatch(body)) {
      found.add(m.group(1)!);
    }
  }
  return found;
}

/// The names in [code] bound to a captured container, aliases included.
Set<String> _captured(String code) {
  final names = <String>{
    // M26 · W2: a notifier's own container too (`_ref.container`).
    for (final m in RegExp(
            r'(\w+)\s*=\s*(?:ProviderScope\.containerOf\(|_?ref\.container\b)')
        .allMatches(code))
      m.group(1)!,
    // A refresh counter's controller taken before the wait
    // (`final refresh = ref.read(xProvider.notifier);`). M26 · W2: a
    // family's too (`ref.read(xProvider(id).notifier)`).
    for (final m in RegExp(r'(\w+)\s*=\s*\w+\s*\.read\(\s*\w+\s*'
            r'(?:\([^()]*\)\s*)?\.notifier\s*\)')
        .allMatches(code))
      m.group(1)!,
  };
  // `final app = _app;` M26 · W2: and renamed through a cast, a `!` or
  // parentheses (`final c = (app as ProviderContainer);`, `= app!;`).
  final alias = RegExp(r'(\w+)\s*=\s*\(?\s*(\w+)\s*!?\s*'
      r'(?:\s+as\s+[\w<>?]+\s*)?\)?\s*!?\s*;');
  for (var grew = true; grew;) {
    grew = false;
    for (final m in alias.allMatches(code)) {
      if (names.contains(m.group(2)) && names.add(m.group(1)!)) grew = true;
    }
  }
  return names;
}

/// Direct refreshes through a captured container in [code], as offsets.
List<int> _direct(String code) {
  final at = <int>[
    // M26 · W2: a container found from a context and refreshed in one step.
    for (final m in RegExp(r'ProviderScope\s*\.\s*containerOf\s*\([^;]*?\)'
            r'\s*\.\s*(?:invalidate|refresh)\s*\(')
        .allMatches(code))
      m.start,
  ];
  final names = _captured(code);
  if (names.isNotEmpty) {
    final alt = names.map(RegExp.escape).join('|');
    final helpers = {..._helpers, ..._refreshingFunctions(code)}
        .map(RegExp.escape)
        .join('|');
    final patterns = [
      RegExp('\\b(?:$alt)\\s*\\.\\s*(?:invalidate|refresh)\\s*\\('),
      // M26 · W2: as any argument, not only the first.
      RegExp('\\b(?:$helpers)\\s*\\((?:[^;()]|\\([^;()]*\\))*?'
          '(?<![\\w\$.])(?:$alt)\\b'),
      // M26 · W2: `+=`, `-=` and `--` too.
      RegExp('\\b(?:$alt)\\s*\\.\\s*state\\s*(?:\\+\\+|--|[-+]=)'),
    ];
    for (final p in patterns) {
      for (final m in p.allMatches(code)) {
        at.add(m.start);
      }
    }
  }
  return at..sort();
}

/// Whether the `{` at [at] of [code] opens a function's body (`(…) {`,
/// `(…) async {`), not a block of control flow (`if (…) {`, `try {`, …).
bool _opensFunction(String code, int at) {
  final from = at < 40 ? 0 : at - 40;
  final before = RegExp(r'\)\s*(?:async\*?|sync\*)?\s*$')
      .firstMatch(code.substring(from, at));
  if (before == null) return false;
  var depth = 0;
  for (var j = from + before.start; j >= 0; j--) {
    if (code[j] == ')') depth++;
    if (code[j] == '(' && --depth == 0) {
      final word = RegExp(r'(\w+)\s*$')
          .firstMatch(code.substring(j < 40 ? 0 : j - 40, j));
      return !const {'if', 'for', 'while', 'switch', 'catch'}
          .contains(word?.group(1));
    }
  }
  return false;
}

/// M26 · W5 · REVIEW_W2 F1: the names of [code] that hold a WidgetRef or a
/// Ref other than `ref` / `_ref`: a typed parameter (`WidgetRef r`), or a
/// `Consumer` builder's second argument (`builder: (context, r, _)`).
Set<String> _refNames(String code) => {
      for (final m in RegExp(r'\b(?:WidgetRef|Ref)(?:<[^<>()]*>)?\??\s+'
              r'([A-Za-z_$][\w$]*)\s*[,)\]}=]')
          .allMatches(code))
        m.group(1)!,
      for (final m in RegExp(r'\bConsumer\s*\(\s*(?:key\s*:[^,]*,\s*)?'
              r'builder\s*:\s*\(\s*[A-Za-z_$][\w$]*\s*,\s*([A-Za-z_$][\w$]*)\s*,')
          .allMatches(code))
        m.group(1)!,
    };

/// M26 · W5: in [code], the index of the `)` that closes the `(` at [open]
/// (string literals skipped); the end of [code] if it is never closed.
int _closingParen(String code, int open) {
  var depth = 0;
  var i = open;
  while (i < code.length) {
    final ch = code[i];
    if (ch == "'" || ch == '"') {
      i = _pastLiteral(code, i);
      continue;
    }
    if (ch == '(') depth++;
    if (ch == ')' && --depth == 0) return i;
    i++;
  }
  return code.length;
}

/// M26 · W2 · M25-TIA-13: refreshes through the widget's (or a notifier's)
/// own `ref` after an `await` in the same declaration, as offsets: called,
/// handed on (`ref.invalidate` as a function), or a counter bumped. An await
/// counts when it comes first on the refresh's own path: in its block or one
/// around it, not in a block (another callback) closed before it.
List<int> _afterAwait(String code) {
  final declarations = _declarations(code);
  // M26 · W5 · REVIEW_W2 F1: `this.ref` too, and a WidgetRef / Ref under
  // another name ([_refNames]).
  final names =
      {'ref', '_ref', ..._refNames(code)}.map(RegExp.escape).join('|');
  final who = '(?:(?<![\\w\$.])|\\bthis\\s*\\.\\s*)(?:$names)';
  // M26 · W5 · REVIEW_W2 F1: a function of the file (or one of the app's
  // [_helpers]) that refreshes what it is given, called with the ref.
  final helpers =
      {..._helpers, ..._refreshingFunctions(code)}.map(RegExp.escape).join('|');
  final refresh = RegExp('$who\\s*\\.\\s*(?:invalidate|refresh)\\b'
      '|$who\\s*\\.\\s*read\\(\\s*\\w+\\s*(?:\\([^()]*\\)\\s*)?\\.notifier'
      '\\s*\\)\\s*\\.\\s*(?:state\\s*(?:\\+\\+|--|[-+]=)|(?:refresh|reload)\\s*\\()'
      '|\\b(?:$helpers)\\s*\\(\\s*(?:[^;()]*?,\\s*)?'
      '(?:this\\s*\\.\\s*)?(?:$names)\\s*[,)]');
  final out = <int>[];
  for (var k = 0; k < declarations.length; k++) {
    final from = declarations[k].$1;
    final to =
        k + 1 < declarations.length ? declarations[k + 1].$1 : code.length;
    final body = code.substring(from, to);
    // A function body's braces, and the awaits, outside literals, in order.
    // A block of control flow (if, for, try, catch, …) is not a function's:
    // an await in it comes first all the same.
    final marks = <(int, String)>[];
    final hits = <int>[];
    final open = <bool>[];
    var i = 0;
    while (i < body.length) {
      final ch = body[i];
      if (ch == "'" || ch == '"') {
        i = _pastLiteral(body, i);
        continue;
      }
      if (ch == '{') {
        final function = _opensFunction(body, i);
        open.add(function);
        if (function) marks.add((i, '{'));
      } else if (ch == '}') {
        if (open.isNotEmpty && open.removeLast()) marks.add((i, '}'));
      } else if (body.startsWith('await', i) &&
          RegExp(r'^await\b').hasMatch(
              body.substring(i, i + 6 > body.length ? body.length : i + 6)) &&
          (i == 0 || !RegExp(r'[\w$]').hasMatch(body[i - 1]))) {
        marks.add((i, 'await'));
      } else if (refresh.matchAsPrefix(body, i) != null) {
        hits.add(i);
      }
      i++;
    }
    // M26 · W5 · REVIEW_W2 F1: the argument lists of `.then(` and
    // `.whenComplete(`: a refresh inside one runs after the future, as after
    // an await, though no `await` is written.
    final chained = <(int, int)>[
      for (final m
          in RegExp(r'\.\s*(?:then|whenComplete)\s*\(').allMatches(body))
        (m.end - 1, _closingParen(body, m.end - 1)),
    ];
    for (final hit in hits) {
      if (chained.any((span) => span.$1 < hit && hit < span.$2)) {
        out.add(from + hit);
        continue;
      }
      // Back from the refresh: a `}` enters a function closed before it (a
      // callback), a `{` leaves for the one around; an await counts only on
      // the path out.
      var depth = 0, path = 0;
      for (final (at, mark) in marks.reversed) {
        if (at >= hit) continue;
        // M26 · W5: the await of the refresh's own expression
        // (`await _stopCoach(context, ref, …)`) waits for it; the call runs
        // first, so it is not an await before it.
        if (mark == 'await' && body.substring(at + 5, hit).trim().isEmpty) {
          continue;
        }
        if (mark == '}') depth++;
        if (mark == '{' && --depth < path) path = depth;
        if (mark == 'await' && depth == path) {
          out.add(from + hit);
          break;
        }
      }
    }
  }
  return out;
}

Map<String, String> _lib() => {
      for (final f in Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart')))
        f.path: _code(f.readAsStringSync()),
    };

/// Every site [detect] finds in [lib], pinned.
Map<String, int> _found(
    Map<String, String> lib, List<int> Function(String) detect) {
  final out = <String, int>{};
  for (final MapEntry(key: path, value: code) in lib.entries) {
    out.addAll(_pins(path, code, detect(code)));
  }
  return out;
}

String _listed(Map<String, int> sites) =>
    sites.entries.map((e) => "'${e.key}': ${e.value},").join('\n  ');

void main() {
  late Map<String, String> lib;

  setUpAll(() => lib = _lib());

  test('premise: the scan read the app, and the helper is used', () {
    // M26 · W2: at least today's files and uses (were 200 and 30).
    expect(lib.length, greaterThanOrEqualTo(401),
        reason: 'the file walk found almost nothing; the check would be '
            'vacuous');
    final uses = lib.entries
        .where((e) => !e.key.endsWith('core/identity/account_scope.dart'))
        .map((e) => RegExp(r'\brefreshForAccount\s*\(').allMatches(e.value))
        .fold<int>(0, (n, m) => n + m.length);
    expect(uses, greaterThanOrEqualTo(61),
        reason: 'FIX5 converted the write sites to refreshForAccount');
  });

  test(
      'a refresh after a write goes through refreshForAccount, not the '
      'captured container (ratchet, pinned by line)', () {
    final found = _found(lib, _direct);
    expect(found, _allowed,
        reason: 'a refresh through a container taken before a wait goes to '
            "A's FIRST, disposed container after A -> B -> A (M25-SEC-04): "
            'use refreshForAccount(container, owner, (c) => …). If a site is '
            'deliberate, list it in _allowed with the reason. Found:\n  '
            '${_listed(found)}');
  });

  test(
      "M26 · a refresh through the widget's own ref after an await "
      '(ratchet, pinned by line)', () {
    final found = _found(lib, _afterAwait);
    expect(found, _allowedAfterAwait,
        reason: "after A -> B -> A the widget (or notifier) is gone, and a "
            "re-read gated on it never reaches A's new generation "
            '(M25-SEC-04 R3, M26-TRI-04): use refreshForAccount(container, '
            'owner, (c) => …) with the container taken before the await. '
            'Found:\n  ${_listed(found)}');
  });

  test('the detector still sees what it looks for', () {
    int count(String src) => _direct(_code(src)).length;
    expect(
        count('final container = ProviderScope.containerOf(context);\n'
            'await x();\ncontainer.invalidate(p);'),
        1);
    expect(
        count('final app = ref.container;\nonDone: () => '
            'refreshAfterAbandoned(app);'),
        1);
    expect(
        count('_app = ProviderScope.containerOf(context, listen: false);\n'
            'final app = _app;\napp.invalidate(p);'),
        1);
    expect(
        count('final c = ProviderScope.containerOf(context);\n'
            'rereadClientPageAfterWrite(c, id);'),
        1);
    expect(
        count('final container = ProviderScope.containerOf(context);\n'
            'refreshForAccount(container, owner, (c) {\n'
            '  rereadClientPageAfterWrite(c, id);\n'
            '  c.invalidate(p);\n});'),
        0);
    expect(
        count('final container = ProviderScope.containerOf(context);\n'
            'refreshForAccount(container, owner, (_) => '
            'container.invalidate(p));'),
        1,
        reason: 'the captured container itself, inside the helper call');
    expect(
        count('final refresh = ref.read(refreshClassesProvider.notifier);\n'
            'await x();\nif (refresh.mounted) refresh.state++;'),
        1);
    expect(
        count('final refresh = ProviderScope.containerOf(ctx, listen: false)\n'
            '    .read(cycleRefreshProvider.notifier);\nrefresh.state++;'),
        1);
    expect(
        count('final container = ProviderScope.containerOf(context);\n'
            '// container.invalidate(p);\nref.invalidate(p);'),
        0);
    // M25 · FIX6 · M25-FIN-10: a URL in a string on the same line as a site
    // hid the site from the old comment stripper.
    expect(
        count('final container = ProviderScope.containerOf(context);\n'
            "log('http://x'); container.invalidate(p);"),
        1);
  });

  // M26 · W2 · M25-TIA-13: each pattern the FIX5 detector missed, one
  // synthetic source each (fail-first: 0 with the M25 detector).
  test('M26 · the patterns M25-TIA-13 found missing are seen', () {
    int count(String src) => _direct(_code(src)).length;
    expect(
        count('await x();\n'
            'ProviderScope.containerOf(context, listen: false)\n'
            '    .invalidate(p);'),
        1,
        reason: 'a container found from a context and refreshed at once');
    expect(
        count('final cycle = ref.read(cycleProvider(id).notifier);\n'
            'await x();\ncycle.state++;'),
        1,
        reason: "a family's controller");
    expect(
        count('final counter = ref.read(refreshProvider.notifier);\n'
            'await x();\ncounter.state += 1;'),
        1,
        reason: '`.state +=`');
    expect(
        count('final app = ProviderScope.containerOf(context);\n'
            'await x();\n_reread(app);\n'
            'void _reread(ProviderContainer live) {\n'
            '  live.invalidate(p);\n}'),
        1,
        reason: 'a captured container handed to a function that refreshes '
            'what it is given');
    expect(
        count('final app = ProviderScope.containerOf(context);\n'
            'await x();\n_log(app);\n'
            'void _log(ProviderContainer live) {\n'
            '  print(live);\n}'),
        0,
        reason: 'one that does not refresh it is not counted');
    expect(
        count('final app = ProviderScope.containerOf(context);\n'
            'await x();\nrefreshAfterMealLogged(owner, app);'),
        1,
        reason: 'a refresh helper given it as a later argument');
    expect(
        count('final container = _ref.container;\n'
            'await x();\ncontainer.invalidate(p);'),
        1,
        reason: "a notifier's own container");
    expect(
        count('final app = ProviderScope.containerOf(context);\n'
            'final live = (app as ProviderContainer);\n'
            'final again = live!;\nawait x();\nagain.invalidate(p);'),
        1,
        reason: 'a capture renamed through a cast and a `!`');
  });

  // M26 · W2 · M25-TIA-13 (a): a count per file absorbed a fixed site
  // swapped for a new one; a pin does not.
  test('M26 · a site swapped for another, same count, is seen', () {
    const before = 'class _S {\n'
        '  Future<void> _finish() async {\n'
        '    final app = ProviderScope.containerOf(context);\n'
        '    await x();\n'
        '    app.invalidate(restoreProvider);\n'
        '  }\n'
        '}\n';
    final swapped = before.replaceFirst(
        'app.invalidate(restoreProvider);', 'app.invalidate(sessionProvider);');
    final a = _direct(_code(before)), b = _direct(_code(swapped));
    expect(b.length, a.length, reason: 'premise: the same count');
    final pinned = _pins('f.dart', _code(before), a);
    expect(pinned, {'f.dart · _finish · app.invalidate(restoreProvider);': 1});
    expect(_pins('f.dart', _code(swapped), b), isNot(pinned));
    // The same line moved to another declaration is another site too.
    final moved = '$before'
            'class _T {\n'
            '  Future<void> _end() async {\n'
            '    final app = ProviderScope.containerOf(context);\n'
            '    await x();\n'
            '    app.invalidate(restoreProvider);\n'
            '  }\n'
            '}\n'
        .replaceFirst('    app.invalidate(restoreProvider);\n', '');
    final m = _direct(_code(moved));
    expect(m.length, a.length, reason: 'premise: the same count');
    expect(_pins('f.dart', _code(moved), m), isNot(pinned));
  });

  // M26 · W2 · M25-TIA-13 (b): a re-read through the widget's own ref after
  // an await, in a private helper, is seen; one before the await, or through
  // refreshForAccount's own container, is not.
  test("M26 · a ref refresh after an await in a private helper is seen", () {
    List<String> sites(String src) {
      final code = _code(src);
      return [
        for (final o in _afterAwait(code))
          _pins('f.dart', code, [o]).keys.single
      ];
    }

    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _reread() async {\n'
            '    await svc.save();\n'
            '    if (!mounted) return;\n'
            '    ref.invalidate(listProvider);\n'
            '  }\n'
            '}\n'),
        ['f.dart · _reread · ref.invalidate(listProvider);']);
    expect(
        sites('class _N extends StateNotifier<int> {\n'
            '  Future<void> _set() async {\n'
            '    await db.write();\n'
            '    for (final t in types) refreshForNotification(t, '
            '_ref.invalidate);\n'
            '  }\n'
            '}\n'),
        hasLength(1),
        reason: "a notifier's ref, handed on as a function");
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _bump() async {\n'
            '    await svc.save();\n'
            '    ref.read(tickProvider.notifier).state++;\n'
            '  }\n'
            '}\n'),
        hasLength(1),
        reason: 'a counter bumped');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _ok() async {\n'
            '    ref.invalidate(listProvider);\n'
            '    final container = ProviderScope.containerOf(context);\n'
            '    await svc.save();\n'
            '    refreshForAccount(container, owner, (c) => '
            'c.invalidate(listProvider));\n'
            '  }\n'
            '  void _sync() {\n'
            '    ref.invalidate(listProvider);\n'
            '  }\n'
            '}\n'),
        isEmpty,
        reason: 'before the await; through the live container; no await');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Widget build(BuildContext context) => Column(children: [\n'
            '    TextButton(onPressed: () async { await save(); }),\n'
            '    TextButton(onPressed: () => ref.invalidate(listProvider)),\n'
            '  ]);\n'
            '}\n'),
        isEmpty,
        reason: "an await in another callback is not on this refresh's path");
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _open() async {\n'
            '    await Navigator.push(context, route);\n'
            '    showSheet(onDone: () {\n'
            '      if (ok) { ref.invalidate(listProvider); }\n'
            '    });\n'
            '  }\n'
            '}\n'),
        hasLength(1),
        reason: 'a callback made after the await runs after it');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _save() async {\n'
            '    try {\n'
            '      await svc.save();\n'
            '    } catch (e) {\n'
            '      if (mounted) ref.invalidate(listProvider);\n'
            '      return;\n'
            '    }\n'
            '    if (!mounted) return;\n'
            '    ref.invalidate(listProvider);\n'
            '  }\n'
            '}\n'),
        hasLength(2),
        reason: 'an await in a try block comes first, for the catch and '
            'after');
  });

  // M26 · W5 · REVIEW_W2 F1: the forms the W2 ratchet missed (fail-first:
  // none of these was seen by it), one synthetic source each, and what must
  // still not be seen.
  test('M26 · W5 · the forms REVIEW_W2 F1 found missing are seen', () {
    List<String> sites(String src) {
      final code = _code(src);
      return [
        for (final o in _afterAwait(code))
          _pins('f.dart', code, [o]).keys.single
      ];
    }

    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _stop() async {\n'
            '    await svc.stop();\n'
            '    if (!mounted) return;\n'
            '    _refreshCoaching(ref);\n'
            '  }\n'
            '  void _refreshCoaching(WidgetRef ref) {\n'
            '    ref.invalidate(coachProvider);\n'
            '  }\n'
            '}\n'),
        ['f.dart · _stop · _refreshCoaching(ref);'],
        reason: 'a function of the file that refreshes the ref it is given, '
            'called with `ref` after an await (BASE `_stopCoach`)');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  void _redeem() {\n'
            '    svc.write().then((_) {\n'
            '      if (mounted) ref.invalidate(listProvider);\n'
            '    });\n'
            '  }\n'
            '}\n'),
        ['f.dart · _redeem · if (mounted) ref.invalidate(listProvider);'],
        reason: 'a `.then` callback runs after the future, as an await');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  void _done() {\n'
            '    svc.write().whenComplete(() => ref.invalidate(listProvider));\n'
            '  }\n'
            '}\n'),
        hasLength(1),
        reason: '`.whenComplete` too');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _save() async {\n'
            '    await svc.save();\n'
            '    this.ref.invalidate(listProvider);\n'
            '  }\n'
            '}\n'),
        ['f.dart · _save · this.ref.invalidate(listProvider);'],
        reason: '`this.ref`');
    expect(
        sites('class _S extends StatelessWidget {\n'
            '  Widget build(BuildContext context) => Consumer(\n'
            '      builder: (context, r, _) => TextButton(onPressed: () async {\n'
            '            await svc.save();\n'
            '            r.invalidate(listProvider);\n'
            '          }));\n'
            '}\n'),
        hasLength(1),
        reason: "a Consumer builder's ref, not named `ref`");
    expect(
        sites('Future<void> saveFor(WidgetRef wr) async {\n'
            '  await svc.save();\n'
            '  wr.refresh(listProvider);\n'
            '}\n'),
        ['f.dart · saveFor · wr.refresh(listProvider);'],
        reason: 'a typed WidgetRef parameter, not named `ref`');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _save() async {\n'
            '    await svc.save();\n'
            '    ref.read(listProvider.notifier).reload();\n'
            '  }\n'
            '}\n'),
        hasLength(1),
        reason: "a notifier's reload through `ref.read(x.notifier)`");
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  void _sync() {\n'
            '    svc.write().then((_) => log());\n'
            '    ref.invalidate(listProvider);\n'
            '    _refreshCoaching(ref);\n'
            '  }\n'
            '  Future<void> _first() async {\n'
            '    _refreshCoaching(ref);\n'
            '    await svc.save();\n'
            '  }\n'
            '  void _refreshCoaching(WidgetRef ref) {\n'
            '    ref.invalidate(coachProvider);\n'
            '  }\n'
            '}\n'),
        isEmpty,
        reason: 'not inside the `.then`; before the await; the helper\'s '
            'own body and declaration');
    expect(
        sites('class _S extends ConsumerState<X> {\n'
            '  Future<void> _confirm() async {\n'
            '    setState(() => busy = true);\n'
            '    await _stopCoach(context, ref);\n'
            '    await _stopCoach(context, ref);\n'
            '  }\n'
            '  Future<void> _stopCoach(BuildContext c, WidgetRef ref) async {\n'
            '    ref.invalidate(coachProvider);\n'
            '  }\n'
            '}\n'),
        ['f.dart · _confirm · await _stopCoach(context, ref);'],
        reason: 'the await of the call itself runs after the call (the first '
            'is not after an await); the second follows the first await');
  });

  test('M26 · declarations are named as the pins name them', () {
    final code = _code('final aProvider = FutureProvider<int>((ref) async {\n'
        '  return 1;\n'
        '});\n'
        'class _S extends State<X> {\n'
        '  late final String? _owner = widget.owner;\n'
        '  Future<void> _approveRequest(String relId,\n'
        '      String? owner) async {\n'
        "    final s = '{';\n"
        '    here();\n'
        '  }\n'
        '  @override\n'
        '  Widget build(BuildContext context) => there();\n'
        '}\n'
        'void refreshAfter(ProviderContainer live) {\n'
        '  live.invalidate(p);\n'
        '}\n');
    final d = _declarations(code);
    expect([
      for (final (_, n) in d) n
    ], [
      'aProvider',
      '_S',
      '_owner',
      '_approveRequest',
      'build',
      'refreshAfter'
    ]);
    expect(_declarationAt(d, code.indexOf('here')), '_approveRequest',
        reason: 'a `{` inside a string does not open a block');
    expect(_declarationAt(d, code.indexOf('there')), 'build');
    expect(_declarationAt(d, code.indexOf('live.invalidate')), 'refreshAfter');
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
