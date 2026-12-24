// Mission 19 device run · shared helpers for the m19_* device tests.
//
// Each test prints `M19DEV …` lines. The host driver (cplus-run/mission19/
// device/drive.sh) reads them from the flutter log:
//   M19DEV READY <tag>  → it saves the platform accessibility tree
//                         (`uiautomator dump`, what TalkBack reads) and a
//                         screenshot as <tag>.xml / <tag>.png, while [ready]
//                         holds the screen;
//   M19DEV DO <step>    → it acts on the device (a system dialog, Settings,
//                         Home) while the test waits for the result;
//   M19DEV STATE / OVERFLOW / REPORTED … → evidence lines, kept in the log.
// No backend is touched: screens are mounted with fake servers on an
// unroutable address, or with none.

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show SemanticsData;
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

// M20: `print` is deliberate. drive.sh reads these lines from the flutter log
// as they arrive, and debugPrint's throttling could delay a READY handshake.
// ignore: avoid_print
void mark(String line) => print('M19DEV $line');

/// Real time passes (integration tests run on the real clock).
Future<void> realWait(Duration d) => Future<void>.delayed(d);

/// Holds the screen for the host's dump and screenshot of [tag].
Future<void> ready(WidgetTester t, String tag,
    {Duration hold = const Duration(seconds: 14)}) async {
  await t.pump();
  mark('READY $tag');
  final end = DateTime.now().add(hold);
  while (DateTime.now().isBefore(end)) {
    await realWait(const Duration(milliseconds: 250));
    await t.pump();
  }
}

/// Pumps until [done] or [timeout] (real time). False on timeout.
Future<bool> waitFor(WidgetTester t, bool Function() done,
    {Duration timeout = const Duration(seconds: 120)}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    await t.pump();
    if (done()) return true;
    await realWait(const Duration(milliseconds: 250));
  }
  return done();
}

/// Records RenderFlex overflows (clipped or cut text) as OVERFLOW lines.
List<String> watchOverflows(String screen) {
  final seen = <String>[];
  final previous = FlutterError.onError;
  FlutterError.onError = (d) {
    final s = d.exceptionAsString();
    if (s.contains('overflowed')) {
      final first = s.split('\n').first;
      seen.add(first);
      // Where: the widget the framework blames, with its source line.
      final where = RegExp(r'error-causing widget was:\s*\n\s*(.+)')
              .firstMatch(d.toString())
              ?.group(1)
              ?.trim() ??
          '?';
      mark('OVERFLOW $screen $first AT $where');
    } else {
      previous?.call(d);
    }
  };
  addTearDown(() => FlutterError.onError = previous);
  return seen;
}

bool shown(String text) => find.text(text).evaluate().isNotEmpty;

/// Waits for the app's real font (Schibsted Grotesk, fetched by google_fonts
/// at run time as the app does) and says whether it arrived.
Future<void> realFonts(WidgetTester t) async {
  var ok = true;
  try {
    await GoogleFonts.pendingFonts().timeout(const Duration(seconds: 30));
  } catch (e) {
    ok = false;
    mark('FONTS not loaded: $e');
  }
  await t.pump();
  mark('FONTS loaded=$ok');
}

/// The system font size: the driver sets it (`settings put system
/// font_scale`); this waits until the app sees it.
Future<double> systemFontScale(WidgetTester t, double x) async {
  mark('DO fontscale-$x');
  final seen = await waitFor(
      t, () => (t.platformDispatcher.textScaleFactor - x).abs() < 0.01,
      timeout: const Duration(seconds: 40));
  final now = t.platformDispatcher.textScaleFactor;
  mark('STATE font_scale wanted=$x seen=$now ok=$seen');
  return now;
}

/// The framework's semantics for [f] (what the engine hands to Android's
/// accessibility bridge), as one evidence line.
void semantics(WidgetTester t, String name, Finder f) {
  if (f.evaluate().isEmpty) {
    mark('SEM $name MISSING');
    return;
  }
  final SemanticsData d = t.getSemantics(f).getSemanticsData();
  final flags = d.flagsCollection;
  mark('SEM $name button=${flags.isButton} '
      'selected=${flags.isSelected == Tristate.isTrue} '
      'label="${d.label.replaceAll('\n', ' / ')}"');
}
