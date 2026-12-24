import 'package:circle_fitness/core/widgets/spread_wrap.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · UX-21 · SpreadWrap: the M17 large-text fixes replaced rows
// whose second item sat at the right edge ("+ Add", "Log Meal", "View All",
// the Gender chips, a chart's last date…) with
// `Wrap(alignment: WrapAlignment.spaceBetween)`. A Wrap is only as wide as
// its items unless its parent forces a width, and a Column that does not
// stretch does not: at normal text size the second item moved to just after
// the first. Found by a scan of the M17 fit tests at 390 dp, 1x
// (cplus-run/mission17/wrapscan/scan_390_1x.log: 19 such Wraps).
//
// This pins the widget the sites now use. The pair below shows the defect on
// a bare Wrap in the same Column (it is a description of Flutter, not of
// the app, and passes before and after). No app code is mocked.

Widget _in(Widget child) => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 300,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [child],
          ),
        ),
      ),
    );

void main() {
  testWidgets(
      'a bare spaceBetween Wrap in such a Column: the second item is '
      'NOT at the right edge (why SpreadWrap exists)', (t) async {
    await t.pumpWidget(_in(const Wrap(
      alignment: WrapAlignment.spaceBetween,
      children: [Text('Today'), Text('+ Add')],
    )));
    expect(t.getRect(find.text('+ Add')).right, lessThan(299));
  });

  testWidgets('SpreadWrap: the second item at the right edge, on one line',
      (t) async {
    await t.pumpWidget(_in(const SpreadWrap(
      children: [Text('Today'), Text('+ Add')],
    )));
    final a = t.getRect(find.text('Today'));
    final b = t.getRect(find.text('+ Add'));
    expect(a.left, 0);
    expect(b.right, closeTo(300, 0.5), reason: 'at the right edge');
    expect(b.top, a.top, reason: 'one line');
  });

  testWidgets('SpreadWrap: when both do not fit, the second goes under',
      (t) async {
    await t.pumpWidget(_in(SpreadWrap(
      runSpacing: 4,
      children: [
        Text('x' * 20, style: const TextStyle(fontSize: 14)),
        const Text('+ Add', style: TextStyle(fontSize: 14)),
      ],
    )));
    final a = t.getRect(find.text('x' * 20));
    final b = t.getRect(find.text('+ Add'));
    expect(b.top, greaterThanOrEqualTo(a.bottom + 4 - 0.5));
    expect(t.takeException(), isNull);
  });
}
