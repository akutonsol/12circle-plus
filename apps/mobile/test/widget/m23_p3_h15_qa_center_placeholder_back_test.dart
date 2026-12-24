import 'package:circle_fitness/features/qa/presentation/qa_center_screen.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 23 · P3 · H-15 · the QA Center placeholder had no way back.
//
// The /qa-center route is open in every non-release build
// (`kQaToolingEnabled` = !kReleaseMode), but the screen draws its tools only
// in debug (`kDebugMode`). In a profile build it was a bare Scaffold with a
// sentence and no AppBar — no back button, so the only way out was the system
// gesture. The placeholder now has an AppBar (automatic back button; no
// title, so no new copy). Its sentence is unchanged.
//
// SEAM: `QaCenterScreen(debugTools: …)`; the default is `kDebugMode`, so
// production behaviour is unchanged. A test can only reach the placeholder
// through it (tests run in debug).
// HOW TO SEE IT FAIL: drop the AppBar from the placeholder Scaffold — no
// BackButton. (Against BASE this file does not compile: there was no seam.)

void main() {
  Future<void> openFrom(WidgetTester t, Widget screen) async {
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => Scaffold(
          body: TextButton(
            onPressed: () => Navigator.of(c)
                .push(MaterialPageRoute<void>(builder: (_) => screen)),
            child: const Text('OPEN'),
          ),
        ),
      ),
    ));
    await t.tap(find.text('OPEN'));
    await t.pumpAndSettle();
  }

  testWidgets('the placeholder has a back button that goes back', (t) async {
    await openFrom(t, const QaCenterScreen(debugTools: false));
    expect(find.text('QA Center is available in debug builds only.'),
        findsOneWidget,
        reason: 'the sentence is unchanged');
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget,
        reason: 'THE defect: no AppBar, so no way back');
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(find.text('OPEN'), findsOneWidget);
    expect(find.byType(QaCenterScreen), findsNothing);
  });

  test('the default keeps kDebugMode', () {
    expect(const QaCenterScreen().debugTools, kDebugMode);
  });
}
