import 'dart:io';

import 'package:circle_fitness/core/widgets/line_width.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 18 · L-2 (lib review): `lineWidth` measured a line as `Text` draws
// it — the ambient style merged, the member's text size — except for the
// platform's Bold Text setting (iOS Accessibility > Bold Text; Android bold
// text), under which `Text` draws in bold (`MediaQuery.boldTextOf`). A row
// deciding "beside or under" from it measured a narrower line than the one
// drawn.
//
// Fonts: the test font (Ahem) is no wider in bold, so Roboto Regular and Bold
// are loaded from the Flutter SDK's own cache (material_fonts), under a
// family of this test's. Roboto is NOT the app's font (Inter, not available
// here): this checks that what is measured is what is drawn, in a font whose
// bold is wider. It is not a device check. Skipped, saying why, where the SDK
// cache has no Roboto. MOCKED.
// HOW TO SEE IT FAIL: line_width.dart from cplus-run/mission18/before_copies/
// l2/ (failfirst/m18_l2_prefix.log).

const _family = 'M18Roboto';

String? _sdkFonts() {
  final root = Platform.environment['FLUTTER_ROOT'] ??
      File(Platform.resolvedExecutable)
          .parent
          .parent
          .parent
          .parent
          .parent
          .parent
          .path;
  final dir = Directory('$root/bin/cache/artifacts/material_fonts');
  final ok = File('${dir.path}/Roboto-Regular.ttf').existsSync() &&
      File('${dir.path}/Roboto-Bold.ttf').existsSync();
  return ok ? dir.path : null;
}

void main() {
  final fonts = _sdkFonts();

  setUpAll(() async {
    if (fonts == null) return;
    final loader = FontLoader(_family);
    for (final f in ['Roboto-Regular.ttf', 'Roboto-Bold.ttf']) {
      final bytes = File('$fonts/$f').readAsBytesSync();
      loader.addFont(Future.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  });

  Future<(double, double)> measureAndDraw(WidgetTester t, String text,
      {required bool bold, FontWeight weight = FontWeight.w400}) async {
    final style =
        TextStyle(fontFamily: _family, fontSize: 13, fontWeight: weight);
    late double measured;
    await t.pumpWidget(MediaQuery(
      data: MediaQueryData(boldText: bold),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(builder: (context) {
          measured = lineWidth(context, text, style);
          return Align(
              alignment: Alignment.topLeft, child: Text(text, style: style));
        }),
      ),
    ));
    return (measured, t.getSize(find.text(text)).width);
  }

  final skip = fonts == null;
  test('the SDK fonts these checks need are here', () {
    if (skip) {
      markTestSkipped('no Roboto in the Flutter SDK cache (material_fonts): '
          'nothing here draws bold wider, the checks below are skipped');
    }
  });

  testWidgets(
      'premise: in this font, bold is wider (else the next test proves '
      'nothing)',
      skip: skip, (t) async {
    final (regular, _) = await measureAndDraw(t, '1,234 kcal', bold: false);
    final (_, boldDrawn) = await measureAndDraw(t, '1,234 kcal', bold: true);
    expect(boldDrawn, greaterThan(regular + 1));
  });

  testWidgets('with Bold Text on, the width measured is the width drawn',
      skip: skip, (t) async {
    final (measured, drawn) = await measureAndDraw(t, '1,234 kcal', bold: true);
    expect(measured, moreOrLessEquals(drawn, epsilon: 0.01),
        reason: 'THE defect: measured at the regular weight, drawn in bold');
  });

  for (final weight in [FontWeight.w400, FontWeight.w800]) {
    testWidgets('control: Bold Text off, ${weight.value}: measured is drawn',
        skip: skip, (t) async {
      final (measured, drawn) =
          await measureAndDraw(t, '1,234 kcal', bold: false, weight: weight);
      expect(measured, moreOrLessEquals(drawn, epsilon: 0.01));
    });
  }
}
