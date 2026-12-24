import 'dart:async';

import 'package:circle_fitness/core/identity/account_scope.dart';
import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import 'coach_tools_server.dart';
import 'two_member_postgrest.dart';

// Mission 27 · D-02: a harness for screens that read their rows into their
// own State (landed_writes.dart).
//
// An app under the real AccountScope with a BASE page and one button per
// page. A test opens a screen as A, starts a write the server holds, opens a
// NEW copy of the screen (after A -> B -> A, or after closing the first),
// releases the write and counts the reads each account sent.

/// [CoachToolsServer] that also knows which requests have been answered.
class LandedServer extends CoachToolsServer {
  final answered = <Sent>[];

  @override
  void reset() {
    super.reset();
    answered.clear();
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.startsWith('/auth/v1/')) return super.send(request);
    final at = log.length;
    final answer = super.send(request);
    final sent = log[at];
    try {
      return await answer;
    } finally {
      answered.add(sent);
    }
  }

  /// GETs [who] sent that [match] accepts.
  int readsBy(String who, bool Function(Sent) match) =>
      log.where((s) => s.method == 'GET' && s.who == who && match(s)).length;
}

/// The app: BASE, and a button per page.
class LandedApp extends StatefulWidget {
  const LandedApp({super.key, required this.pages});
  final Map<String, Widget Function()> pages;
  @override
  State<LandedApp> createState() => _LandedAppState();
}

class _LandedAppState extends State<LandedApp> {
  late final GoRouter _router = GoRouter(routes: [
    GoRoute(
        path: '/',
        builder: (_, __) => Scaffold(
                body: ListView(children: [
              const Text('BASE'),
              for (final page in widget.pages.keys)
                Builder(
                    builder: (c) => TextButton(
                        onPressed: () => c.push('/$page'),
                        child: Text('open $page'))),
            ]))),
    for (final e in widget.pages.entries)
      GoRoute(path: '/${e.key}', builder: (_, __) => e.value()),
  ]);

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      MaterialApp.router(routerConfig: _router);
}

/// One held write and how far it has got.
class HeldWrite {
  HeldWrite(this.server, this.match) : gate = server.hold(match);
  final LandedServer server;
  final bool Function(Sent) match;
  final Completer<void> gate;

  bool get out => server.log.any(match);
  bool get answered => server.answered.any(match);
}

/// Mounts [pages] under AccountScope as A ([overrides] on every generation).
Future<void> mountLanded(WidgetTester t, Map<String, Widget Function()> pages,
    {List<Override> overrides = const []}) async {
  t.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(1200, 4000);
  addTearDown(t.view.reset);
  await t.runAsync(() => signInAs(memberA));
  await t.pumpWidget(
      AccountScope(overrides: overrides, child: LandedApp(pages: pages)));
  await settleReal(t);
  expect(find.text('BASE'), findsOneWidget, reason: 'premise');
}

Future<void> openPage(WidgetTester t, String page) async {
  await t.tap(find.text('open $page'));
  await settleReal(t);
}

/// Pushes another copy of [page] over the current one, which stays mounted
/// below it (M27 · REVIEW_B2 F1: a sender that is mounted but not current).
Future<void> pushAgain(WidgetTester t, String page) async {
  final ctx = t.element(find.byType(Navigator).last);
  unawaited(GoRouter.of(ctx).push('/$page'));
  await settleReal(t);
  await t.pump(const Duration(seconds: 1));
}

/// Back to BASE in the same generation (the screen's back button; the
/// screen is disposed).
Future<void> closePage(WidgetTester t) async {
  await t.pageBack();
  await settleReal(t);
  // The page leaves at the end of its route transition (fake time).
  await t.pump(const Duration(seconds: 1));
  expect(find.text('BASE'), findsOneWidget, reason: 'premise: closed');
}

/// A -> B -> A: A's new generation, at BASE.
Future<void> switchAwayAndBack(WidgetTester t) async {
  await switchTo(t, memberB);
  await switchTo(t, memberA);
  expect(find.text('BASE'), findsOneWidget,
      reason: "premise: A's new generation, at its base page");
}

/// A held write of A's: [method] on [table], with [where].
HeldWrite holdA(LandedServer server, String method, String table,
        {bool Function(Sent)? where}) =>
    HeldWrite(
        server,
        (s) =>
            s.method == method &&
            s.table == table &&
            s.who == memberA &&
            (where?.call(s) ?? true));

/// Releases [w] and waits until it has been answered and the server's log is
/// still (a completion signal, then quiet: not a fixed wait).
Future<void> releaseLanded(WidgetTester t, HeldWrite w) async {
  w.gate.complete();
  final clock = Stopwatch()..start();
  var still = 0;
  var seen = -1;
  while (still < 8) {
    if (clock.elapsed > const Duration(seconds: 30)) {
      fail('Not settled after 30 s; answered: ${w.answered}.');
    }
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await t.pump(const Duration(milliseconds: 80));
    final now = w.server.log.length;
    still = w.answered && now == seen ? still + 1 : 0;
    seen = now;
  }
}

/// Unmounts everything; then no listener of [onLanded] may be left.
Future<void> unmountLanded(WidgetTester t) async {
  await unmountAll(t);
  expect(landedListenerCount, 0, reason: 'every screen cancelled its listener');
}
