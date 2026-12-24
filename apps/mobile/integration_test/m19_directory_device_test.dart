// Mission 19 device run · D10 (FL-7): Directory's greeting with the app's
// real font at the system font sizes 1.0, 1.3 and 2.0, on the device's own
// width (411dp on qa35) and in a 320dp-wide window.
//
// The greeting follows the hour (greetingForNow). The clock is held at 14:00
// so the widest greeting, "Good afternoon", is checked whatever the time.
// Expected: the greeting is whole (no overflow), moves under the bar when it
// does not fit, and never covers the buttons.
//
// The 320dp window is the screen narrowed in the app (a MediaQuery and a box
// 320dp wide), not a change to the emulator's display (it is shared). Layout
// in Flutter depends only on the width it is given, so this is the same
// layout a 320dp phone gets; the font and the font size are the device's.
//
// No backend: a fake PostgREST on an unroutable address; the screen's
// providers are overridden as in test/widget/directory_header_fit_test.dart.
// Driven by cplus-run/mission19/device/drive.sh.

import 'package:circle_fitness/core/theme/twelve_circle_theme.dart';
import 'package:circle_fitness/core/widgets/app_top_nav.dart'
    show greetingClock, greetingForNow;
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/dashboard/presentation/directory_screen.dart';
import 'package:circle_fitness/features/workout/domain/workout_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/two_member_postgrest.dart';
import 'm19_device_support.dart';

const _hello = 'Good afternoon';
const _long = 'Bartholomew-Alexandros';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await initTwoMemberSupabase(TwoMemberPostgrest());
  });

  String r(Rect x) => '[${x.left.toStringAsFixed(1)},'
      '${x.top.toStringAsFixed(1)} → ${x.right.toStringAsFixed(1)},'
      '${x.bottom.toStringAsFixed(1)}]';

  Future<void> show(WidgetTester t, String tag,
      {double? width, required String name}) async {
    final router = GoRouter(initialLocation: '/directory', routes: [
      GoRoute(path: '/directory', builder: (_, __) => const DirectoryScreen()),
      GoRoute(path: '/messages', builder: (_, __) => const Text('MESSAGES')),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(ProviderScope(
        overrides: [
          currentFirstNameProvider.overrideWithValue(name),
          confirmedCurrentProfileProvider.overrideWithValue(null),
          assignedWorkoutsProvider.overrideWith((ref) async => const []),
          programSessionStatusProvider.overrideWith((ref) async => const {}),
          assignedCoachProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp.router(
          theme: TwelveCircleTheme.theme,
          routerConfig: router,
          builder: (context, child) {
            if (width == null) return child!;
            final mq = MediaQuery.of(context);
            return Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: MediaQuery(
                    data: mq.copyWith(size: Size(width, mq.size.height)),
                    child: child!),
              ),
            );
          },
        )));
    await realFonts(t);
    await waitFor(t, () => shown(_hello), timeout: const Duration(seconds: 20));
    await t.pump(const Duration(seconds: 1));

    final header = find.byType(BackdropFilter).first;
    final bar = t.getRect(header);
    final chat = t.getRect(find.byIcon(Icons.chat_bubble_outline_rounded));
    final bell = t.getRect(find.byIcon(Icons.notifications_outlined));
    final w = width ?? t.view.physicalSize.width / t.view.devicePixelRatio;
    for (final text in [_hello, name]) {
      final f = find.text(text);
      final rect = t.getRect(f);
      final inBar =
          find.ancestor(of: f, matching: header).evaluate().isNotEmpty;
      final cut = t
          .renderObject<RenderParagraph>(
              find.descendant(of: f, matching: find.byType(RichText)).first)
          .didExceedMaxLines;
      mark('STATE $tag "$text" ${r(rect)} in-bar=$inBar '
          'cut=$cut inside-width=${rect.left >= 0 && rect.right <= w + 0.5} '
          'covers-chat=${rect.overlaps(chat)} covers-bell=${rect.overlaps(bell)} '
          '${inBar ? '' : 'below-bar=${rect.top >= bar.bottom - 0.5}'}');
    }
    mark('STATE $tag bar=${r(bar)} chat=${r(chat)} bell=${r(bell)} '
        'width=$w textScale=${t.platformDispatcher.textScaleFactor}');
    await ready(t, tag, hold: const Duration(seconds: 10));
  }

  testWidgets('D10: the greeting at 1.0, 1.3 and 2.0 on the device', (t) async {
    greetingClock = () => DateTime(2026, 12, 7, 14);
    addTearDown(() => greetingClock = DateTime.now);
    mark('STATE d10 device clock ${DateTime.now()} would greet '
        '"${greetingForNow(DateTime.now())}"; held at 14:00 → "$_hello"');
    final overflows = watchOverflows('d10_directory');
    try {
      for (final scale in [1.0, 1.3, 2.0]) {
        await systemFontScale(t, scale);
        for (final width in [null, 320.0]) {
          for (final name in ['Sam', _long]) {
            final tag = 'd10_${scale}x_${width == null ? 'device' : '320dp'}_'
                '${name == 'Sam' ? 'short' : 'long'}';
            await show(t, tag, width: width, name: name);
          }
        }
      }
      mark('STATE d10 overflows=${overflows.length}');
    } finally {
      await systemFontScale(t, 1.0);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 2));
    }
  });
}
