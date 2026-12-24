import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/booking/presentation/booking_screen.dart';
import 'package:circle_fitness/features/community/data/models/post_model.dart';
import 'package:circle_fitness/features/community/presentation/widgets/post_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 17 · UX-41 · two of the named IconButtons, on screen: what a screen
// reader is given for Booking's refresh and a post's comment send. Before, the
// semantics node had no label and no tooltip — "button", nothing else.
// The other seven are held by test/unit/m17_icon_button_naming_guard_test.dart.
//
// The real BookingScreen and PostCard over the row-checking PostgREST. MOCKED.
// HOW TO SEE IT FAIL: before_copies/ux41/ (failfirst/m17_ux41_prefix.log).

const _uid = '00000000-0000-4000-8000-0000000ux041';

class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  int slotReads = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.method == 'GET' &&
        request.url.path.endsWith('/coach_availability')) {
      slotReads++;
    }
    return super.send(request);
  }
}

void _seed(_Server s) {
  final soon = DateTime.now().toUtc().add(const Duration(days: 2));
  s.reads['coach_client_relationships'] = [
    {
      'coach_id': 'coach-a',
      'status': 'active',
      'pending_at': null,
      'activated_at': '2026-10-01T00:00:00Z',
    },
  ];
  s.reads['public_profiles'] = [
    {
      'id': 'coach-a',
      'first_name': 'Avery',
      'last_name': 'Stone',
      'avatar_url': null,
      'coach_title': null,
      'coach_bio': null,
      'specialties': null,
    },
  ];
  s.reads['coach_availability'] = [
    {
      'id': 'slot-1',
      'coach_id': 'coach-a',
      'is_booked': false,
      'type': 'check_in',
      'duration_minutes': 30,
      'slot_time': soon.toIso8601String(),
    },
  ];
  s.reads['coaching_calls'] = <Object>[];
}

void main() {
  final server = _Server();

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(server);
  });

  setUp(() {
    server
      ..reset()
      ..slotReads = 0;
    _seed(server);
    setFailureSink((_) {});
  });
  tearDown(resetFailureSink);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  String? tooltipOf(WidgetTester t, Finder button) =>
      t.getSemantics(button).getSemanticsData().tooltip;

  testWidgets('Booking: the refresh button is named "Refresh", and refreshes',
      (t) async {
    final semantics = t.ensureSemantics();
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(
        const ProviderScope(child: MaterialApp(home: BookingScreen())));
    await settle(t);
    final refresh = find.widgetWithIcon(IconButton, Icons.refresh_rounded);
    expect(refresh, findsOneWidget, reason: 'premise: the slots loaded');
    expect(tooltipOf(t, refresh), 'Refresh',
        reason: 'THE defect: the button had no name');
    final before = server.slotReads;
    await t.tap(refresh);
    await settle(t);
    expect(server.slotReads, greaterThan(before),
        reason: 'control: it still reloads');
    semantics.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets('A post: the comment send button is named "Send"', (t) async {
    final semantics = t.ensureSemantics();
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
                createdAt: DateTime(2026, 11, 20),
                isLiked: false,
              ),
            ),
          ),
        ),
      ),
    ));
    await settle(t);
    await t.tap(find.text('Comment'));
    await settle(t);
    final send = find.widgetWithIcon(IconButton, Icons.send);
    expect(send, findsOneWidget, reason: 'premise: the comment box is open');
    expect(tooltipOf(t, send), 'Send',
        reason: 'THE defect: the button had no name');
    semantics.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });
}
