import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/cancel_booking.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/class_detail_screen.dart';
import 'package:circle_fitness/features/classes/presentation/widgets/class_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 32 · LA-1 · item 4 (sweep_qa finding 4, class M27R B4-F4): a class
// booking or cancellation whose answer was lost.
//
// The `class_bookings` write commits, then the answer is lost
// (`http.ClientException`). ClassCard's Book returned from its catch before
// the refresh; the detail screen's Book and Cancel placed the refresh after
// the await that threw. So `refreshClassesProvider` was never bumped and
// `liveClassesFromDbProvider` (never disposed) kept the old row: Book still
// offered with a seat held, or "booked" with the seat already handed on.
// Now a lost answer bumps the refresh too, so the list shows what the server
// holds. What the member is told is unchanged (the "You still have your
// place" wording is C.5 #4), and a refusal the server answered reads nothing.
//
// MOCKED: liveClassServiceProvider (a LiveClassService whose writes commit to
// a fake store before the answer is lost; its reads answer from that store),
// over support/row_checking_postgrest.dart for the signed-in member.
// HOW TO SEE IT FAIL: class_card.dart / class_detail_screen.dart at 39be922
// (log eng_la1_4_before.*).

const _uid = '00000000-0000-4000-8000-00000032a104';

enum _Write { ok, lostAfterCommit, lostBeforeCommit, refused }

class _Service extends LiveClassService {
  _Service({required this.booked});

  /// What the server holds for this member's booking of c1.
  bool booked;
  _Write write = _Write.ok;
  int reads = 0;
  int writes = 0;

  @override
  Future<List<FitnessClass>> getUpcomingClasses() async {
    reads++;
    return [_class(booked: booked)];
  }

  Future<void> _write(bool to) async {
    writes++;
    switch (write) {
      case _Write.refused:
        throw const PostgrestException(
            message: 'refused', code: '42501', details: 'Forbidden');
      case _Write.lostBeforeCommit:
        throw http.ClientException('Connection refused');
      case _Write.lostAfterCommit:
        booked = to;
        throw http.ClientException(
            'Connection closed before full header was received');
      case _Write.ok:
        booked = to;
    }
  }

  @override
  Future<String> bookClass(String classId) async {
    await _write(true);
    return 'confirmed';
  }

  @override
  Future<void> cancelBooking(String classId) => _write(false);
}

FitnessClass _class({required bool booked}) => FitnessClass(
      id: 'c1',
      title: 'Kettlebell Complexes',
      description: 'Full-body kettlebell complexes.',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      bookedCount: 3,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: 'i1', name: 'Nadia', role: 'coach', rating: 4.9),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: booked,
      isWaitlisted: false,
      tags: const [],
    );

/// The member's class list as the app holds it (`liveClassesFromDbProvider`).
class _List extends ConsumerWidget {
  const _List({this.cards = false});
  final bool cards;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final classes = ref.watch(liveClassesFromDbProvider);
    return Scaffold(
      body: classes.when(
        data: (l) => ListView(children: [
          const Text('LIST'),
          for (final c in l) ...[
            Text('c1 ${c.isBooked ? 'booked' : 'open'}'),
            if (cards) ClassCard(fitnessClass: c, index: 0),
          ],
        ]),
        loading: () => const Text('loading'),
        error: (_, __) => const Text('failed'),
      ),
    );
  }
}

void main() {
  late RowCheckingPostgrest server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = RowCheckingPostgrest(_uid);
    await initSignedInSupabase(server);
  });
  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> frames(WidgetTester t, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await t.pump(const Duration(milliseconds: 250));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  // ── ClassCard › Book ──────────────────────────────────────────────────────
  group('ClassCard › Book', () {
    Future<void> openList(WidgetTester t, _Service svc) async {
      await t.binding.setSurfaceSize(const Size(500, 1400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
        overrides: [liveClassServiceProvider.overrideWithValue(svc)],
        child: const MaterialApp(home: _List(cards: true)),
      ));
      await frames(t);
      expect(find.text('c1 open'), findsOneWidget, reason: 'premise');
      expect(find.text('Book'), findsOneWidget, reason: 'premise');
    }

    Future<void> book(WidgetTester t) async {
      await t.tap(find.text('Book'));
      await frames(t);
    }

    testWidgets(
        'THE defect: the booking landed but its answer was lost; the list is '
        'read again and the card shows Booked', (t) async {
      final svc = _Service(booked: false);
      await openList(t, svc);
      final before = svc.reads;
      svc.write = _Write.lostAfterCommit;
      await book(t);
      expect(svc.writes, 1, reason: 'premise: one booking sent');
      expect(svc.booked, isTrue, reason: 'premise: the server holds a seat');
      expect(reported.map((f) => f.origin), ['ClassCard.book'],
          reason: 'premise: recorded as failed');
      expect(find.textContaining("Couldn't book that class"), findsOneWidget,
          reason: 'unchanged: the member is told as before');
      expect(svc.reads, before + 1,
          reason: 'THE defect (B4-F4 class): no re-read after a lost answer');
      expect(find.text('c1 booked'), findsOneWidget,
          reason: 'THE defect: the list kept the row from before');
      expect(find.text('Booked'), findsOneWidget,
          reason: 'THE defect: the card still offered Book');
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets(
        'control: a lost answer that did NOT land: read again, still Book',
        (t) async {
      final svc = _Service(booked: false);
      await openList(t, svc);
      final before = svc.reads;
      svc.write = _Write.lostBeforeCommit;
      await book(t);
      expect(svc.reads, before + 1);
      expect(find.text('c1 open'), findsOneWidget);
      expect(find.text('Book'), findsOneWidget);
      await close(t);
    });

    testWidgets('control: a refusal the server answered reads nothing',
        (t) async {
      final svc = _Service(booked: false);
      await openList(t, svc);
      final before = svc.reads;
      svc.write = _Write.refused;
      await book(t);
      expect(svc.writes, 1, reason: 'premise');
      expect(find.textContaining("Couldn't book that class"), findsOneWidget);
      expect(svc.reads, before, reason: 'as today: no re-read');
      await close(t);
    });
  });

  // ── Class detail › Book Class and Cancel booking ──────────────────────────
  group('ClassDetailScreen', () {
    late GoRouter router;

    Future<void> openDetail(WidgetTester t, _Service svc) async {
      await t.binding.setSurfaceSize(const Size(420, 2400));
      addTearDown(() => t.binding.setSurfaceSize(null));
      router = GoRouter(routes: [
        GoRoute(path: '/', builder: (_, __) => const _List()),
        GoRoute(path: '/d', builder: (_, __) => const ClassDetailScreen()),
      ]);
      addTearDown(router.dispose);
      final shown = _class(booked: svc.booked);
      await t.pumpWidget(ProviderScope(
        overrides: [
          selectedClassProvider.overrideWith((ref) => shown),
          liveClassServiceProvider.overrideWithValue(svc),
        ],
        child: MaterialApp.router(routerConfig: router),
      ));
      await frames(t);
      expect(find.text('c1 ${svc.booked ? 'booked' : 'open'}'), findsOneWidget,
          reason: 'premise: the list was read');
      router.push('/d');
      await frames(t);
    }

    Future<void> back(WidgetTester t) async {
      router.pop();
      await frames(t);
      expect(find.text('LIST'), findsOneWidget, reason: 'premise: back');
    }

    Future<void> book(WidgetTester t) async {
      await t.tap(find.text('Book Class'));
      await frames(t);
    }

    Future<void> cancel(WidgetTester t) async {
      await t.tap(find.text(cancelBookingLabel));
      await frames(t, 2);
      expect(find.text(cancelConfirmTitle), findsOneWidget,
          reason: 'premise: asked to confirm');
      await t.tap(find.text(cancelBookingLabel).last);
      await frames(t);
    }

    testWidgets(
        'Book: THE defect: landed but the answer was lost; the list is read '
        'again and shows it booked', (t) async {
      final svc = _Service(booked: false);
      await openDetail(t, svc);
      final before = svc.reads;
      svc.write = _Write.lostAfterCommit;
      await book(t);
      expect(svc.booked, isTrue, reason: 'premise: the server holds a seat');
      expect(reported.map((f) => f.origin), ['ClassDetailScreen.book']);
      expect(find.textContaining("Couldn't book this class"), findsOneWidget,
          reason: 'unchanged: told as before, and the screen stays');
      await back(t);
      expect(svc.reads, before + 1,
          reason: 'THE defect (B4-F4 class): the refresh sat after the '
              'await that threw');
      expect(find.text('c1 booked'), findsOneWidget,
          reason: 'THE defect: the list kept the row from before');
      expect(t.takeException(), isNull);
      await close(t);
    });

    // M33 · PK-7 (survey D14; team/la1_qa_r1.out note 3): ClassCard's Book and
    // the detail's Cancel had a lost-before-commit control; the detail's
    // Book did not.
    testWidgets(
        'Book: control: a lost answer that did NOT land: read again, the '
        'screen stays, and the list still shows it open', (t) async {
      final svc = _Service(booked: false);
      await openDetail(t, svc);
      final before = svc.reads;
      svc.write = _Write.lostBeforeCommit;
      await book(t);
      expect(svc.writes, 1, reason: 'premise: one booking sent');
      expect(svc.booked, isFalse, reason: 'premise: nothing stored');
      expect(reported.map((f) => f.origin), ['ClassDetailScreen.book']);
      expect(reported.single.error, isA<http.ClientException>(),
          reason: 'premise: a lost answer, not a refusal');
      expect(find.textContaining("Couldn't book this class"), findsOneWidget,
          reason: 'unchanged: told as before, and the screen stays');
      await back(t);
      expect(svc.reads, before + 1,
          reason: 'a lost answer is read again whether or not it landed');
      expect(find.text('c1 open'), findsOneWidget,
          reason: "the server's truth: never shown as booked");
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets('Book: control: a refusal the server answered reads nothing',
        (t) async {
      final svc = _Service(booked: false);
      await openDetail(t, svc);
      final before = svc.reads;
      svc.write = _Write.refused;
      await book(t);
      expect(svc.writes, 1, reason: 'premise');
      expect(find.textContaining("Couldn't book this class"), findsOneWidget);
      await back(t);
      expect(svc.reads, before);
      expect(find.text('c1 open'), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'Cancel: THE defect: landed but the answer was lost; the list is read '
        'again and no longer shows it booked', (t) async {
      final svc = _Service(booked: true);
      await openDetail(t, svc);
      final before = svc.reads;
      svc.write = _Write.lostAfterCommit;
      await cancel(t);
      expect(svc.booked, isFalse, reason: 'premise: the seat was given back');
      expect(find.text(cancelFailedBody), findsOneWidget,
          reason: 'unchanged: the failure is said in the same words (C.5 #4)');
      await back(t);
      expect(svc.reads, before + 1,
          reason: 'THE defect (B4-F4 class): the refresh sat after the '
              'await that threw');
      expect(find.text('c1 open'), findsOneWidget,
          reason: 'THE defect: the list still said booked');
      expect(t.takeException(), isNull);
      await close(t);
    });

    testWidgets(
        'Cancel: control: a lost answer that did NOT land: read again, still '
        'booked', (t) async {
      final svc = _Service(booked: true);
      await openDetail(t, svc);
      final before = svc.reads;
      svc.write = _Write.lostBeforeCommit;
      await cancel(t);
      expect(find.text(cancelFailedBody), findsOneWidget);
      await back(t);
      expect(svc.reads, before + 1);
      expect(find.text('c1 booked'), findsOneWidget);
      await close(t);
    });

    testWidgets(
        'Cancel: control: a refusal the server answered reads nothing, and '
        'the failure is said as today', (t) async {
      final svc = _Service(booked: true);
      await openDetail(t, svc);
      final before = svc.reads;
      svc.write = _Write.refused;
      await cancel(t);
      expect(svc.writes, 1, reason: 'premise');
      expect(find.text(cancelFailedBody), findsOneWidget);
      await back(t);
      expect(svc.reads, before);
      expect(find.text('c1 booked'), findsOneWidget);
      await close(t);
    });

    testWidgets('Cancel: control: an answered cancel re-reads and pops',
        (t) async {
      final svc = _Service(booked: true);
      await openDetail(t, svc);
      final before = svc.reads;
      await cancel(t);
      expect(find.text('LIST'), findsOneWidget, reason: 'popped, as before');
      expect(svc.reads, before + 1);
      expect(find.text('c1 open'), findsOneWidget);
      await close(t);
    });
  });
}
