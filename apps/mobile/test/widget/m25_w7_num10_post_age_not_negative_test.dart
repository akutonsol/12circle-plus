import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/presentation/widgets/post_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/row_checking_postgrest.dart';

// Mission 25 · W7 · NUM-10 (REVIEW_I4_NUMERIC §1), the post_card.dart part
// (W3 did the coach dashboard's).
//
// A post's `created_at` is the server's clock. On a device whose clock is a
// few minutes slow, the post is "in the future", and the card's age read
// "-3m ago" (a day slow: "-1440m ago"). A negative age now reads as zero,
// "0m ago", the text a brand-new post already gets (W3's convention,
// coach_dashboard_screen.dart; M23-MS-F3). No new wording.
//
// MOCKED: a signed-in Supabase (support/row_checking_postgrest.dart) for the
// card's identity reads; the post is built directly.
// HOW TO SEE IT FAIL: post_card.dart from
// cplus-run/mission25/impl/W7/before/ (logs/NUM-10_before.log).

const _uid = '00000000-0000-4000-8000-00000000a010';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(RowCheckingPostgrest(_uid));
  });
  setUp(() => setFailureSink((_) {}));
  tearDown(resetFailureSink);

  /// The age the card shows for a post made at [createdAt].
  Future<String> ageOf(WidgetTester t, DateTime createdAt) async {
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: PostCard(
              index: 0,
              post: CommunityPost(
                id: 'p1',
                userId: 'author-1',
                userName: 'Sam Rae',
                userRole: 'client',
                content: 'Hit a PR today',
                type: PostType.text,
                imageUrls: const [],
                reactions: const [],
                comments: const [],
                createdAt: createdAt,
              ),
            ),
          ),
        ),
      ),
    ));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    final ages = [
      for (final r in t.widgetList<RichText>(find.byType(RichText)))
        for (final m
            in RegExp(r'-?\d+[mhd] ago').allMatches(r.text.toPlainText()))
          m.group(0)!
    ];
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
    expect(ages, hasLength(1), reason: 'premise: the card shows one age');
    return ages.single;
  }

  // M25 · FIX6 · M25-FIN-06 / TIA-12(a): "now" is taken at each call, just
  // before the card is built, not once when the file loads: post_card.dart
  // reads `DateTime.now()` itself (it has no clock seam), and the CONTROL's
  // "5m ago" leaves 50 s of slack, which a late-starting test under
  // concurrent suites could use up ("6m ago", a false failure).
  DateTime now() => DateTime.now().toUtc();

  testWidgets(
      'THE defect: a post 3½ minutes "in the future" (a slow device clock) '
      'is 0m ago, not -3m ago', (t) async {
    expect(await ageOf(t, now().add(const Duration(minutes: 3, seconds: 30))),
        '0m ago',
        reason: 'NUM-10: a negative age read "-3m ago"');
  });

  testWidgets(
      'THE defect: a post a day "in the future" is 0m ago, not -1440m ago',
      (t) async {
    expect(await ageOf(t, now().add(const Duration(days: 1, minutes: 1))),
        '0m ago');
  });

  testWidgets('CONTROL: ages in the past read as before', (t) async {
    expect(
        await ageOf(t, now().subtract(const Duration(minutes: 5, seconds: 10))),
        '5m ago');
    expect(await ageOf(t, now().subtract(const Duration(hours: 3, minutes: 1))),
        '3h ago');
    expect(await ageOf(t, now().subtract(const Duration(days: 2, minutes: 1))),
        '2d ago');
  });
}
