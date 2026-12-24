import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/class_detail_screen.dart';
import 'package:circle_fitness/features/classes/presentation/widgets/class_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;

import '../support/row_checking_postgrest.dart';

// Mission 23 · P3 · B-12: a class booking ignored the server's 'waitlisted'
// answer.
//
// `LiveClassService.bookClass` returns the status the database gave the
// booking (migration 188 decides the seat): 'confirmed', or 'waitlisted' when
// the class is full. Both callers — the class detail's Book Class and the
// class card's Book — dropped it, so a member put on the waitlist was told
// nothing different from a member who got a seat (the success haptic, the
// screen closing). A list read before the class filled still offers "Book".
//
// Now a 'waitlisted' answer is said with the app's existing words "You're on
// the waitlist" (class_detail_screen.dart, the waitlisted banner).
//
// MOCKED: the PostgREST server (support/row_checking_postgrest.dart, signed
// in), which answers the `class_bookings` upsert with the status below. The
// real LiveClassService makes the request.

const _uid = '00000000-0000-4000-8000-0000000b0012';
const _waitlisted = "You're on the waitlist";

/// Answers the booking upsert (`.select('status').single()`) with [status].
class _Server extends RowCheckingPostgrest {
  _Server() : super(_uid);
  String status = 'confirmed';
  int bookings = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.method == 'POST' &&
        request.url.path.endsWith('/class_bookings')) {
      bookings++;
      return http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode({'status': status}))), 201,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

final _server = _Server();

FitnessClass _class() => FitnessClass(
      id: 'c1',
      title: 'Kettlebell Complexes',
      description: 'Full-body kettlebell complexes.',
      category: ClassCategory.strength,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 2)),
      durationMinutes: 45,
      capacity: 12,
      // Read before the class filled: it still offers a straight booking.
      bookedCount: 11,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: 'i1', name: 'Nadia', role: 'coach', rating: 4.9),
      location: 'Studio 2',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

Future<void> _pumpFor(WidgetTester t, int frames) async {
  for (var i = 0; i < frames; i++) {
    await t.pump(const Duration(milliseconds: 250));
  }
}

Future<void> _openDetail(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(420, 2400));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final router = GoRouter(routes: [
    GoRoute(path: '/', builder: (_, __) => const Scaffold(body: Text('LIST'))),
    GoRoute(path: '/d', builder: (_, __) => const ClassDetailScreen()),
  ]);
  addTearDown(router.dispose);
  await t.pumpWidget(ProviderScope(
    overrides: [selectedClassProvider.overrideWith((ref) => _class())],
    child: MaterialApp.router(routerConfig: router),
  ));
  router.push('/d');
  await t.pump();
  await _pumpFor(t, 8);
}

Future<ProviderContainer> _showCard(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(500, 900));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final c = ProviderContainer();
  addTearDown(c.dispose);
  await t.pumpWidget(UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
        home: Scaffold(body: ClassCard(fitnessClass: _class(), index: 0))),
  ));
  await t.pump(const Duration(seconds: 2)); // the entrance animation
  return c;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(_server);
  });

  final reported = <AppFailure>[];
  setUp(() {
    _server.reset();
    _server
      ..status = 'confirmed'
      ..bookings = 0;
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  group('class detail · Book Class', () {
    testWidgets('a booking answered "waitlisted" says so', (t) async {
      _server.status = 'waitlisted';
      await _openDetail(t);
      expect(find.text(_waitlisted), findsNothing,
          reason: 'premise: the class is not shown as waitlisted');
      await t.tap(find.text('Book Class'));
      await _pumpFor(t, 8);
      expect(_server.bookings, 1, reason: 'premise: the booking was sent');
      expect(find.text(_waitlisted), findsOneWidget,
          reason: 'THE defect: a waitlist place read as a booked seat');
      expect(find.text('LIST'), findsOneWidget,
          reason: 'the screen still returns to the list, as before');
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
    });

    testWidgets('control: a confirmed booking says nothing about a waitlist',
        (t) async {
      await _openDetail(t);
      await t.tap(find.text('Book Class'));
      await _pumpFor(t, 8);
      expect(_server.bookings, 1);
      expect(find.text(_waitlisted), findsNothing);
      expect(find.text('LIST'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  });

  group('class card · Book', () {
    testWidgets('a booking answered "waitlisted" says so', (t) async {
      _server.status = 'waitlisted';
      final c = await _showCard(t);
      await t.tap(find.text('Book'));
      await t.pump();
      await _pumpFor(t, 4);
      expect(_server.bookings, 1, reason: 'premise: the booking was sent');
      expect(find.text(_waitlisted), findsOneWidget,
          reason: 'THE defect: a waitlist place read as a booked seat');
      expect(c.read(refreshClassesProvider), 1,
          reason: 'the list is re-read, as before');
      expect(t.takeException(), isNull);
      expect(reported, isEmpty);
    });

    testWidgets('control: a confirmed booking says nothing about a waitlist',
        (t) async {
      final c = await _showCard(t);
      await t.tap(find.text('Book'));
      await t.pump();
      await _pumpFor(t, 4);
      expect(_server.bookings, 1);
      expect(find.text(_waitlisted), findsNothing);
      expect(c.read(refreshClassesProvider), 1);
      expect(t.takeException(), isNull);
    });
  });
}
