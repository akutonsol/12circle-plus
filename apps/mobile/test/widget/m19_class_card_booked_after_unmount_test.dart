import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/widgets/class_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 19 · review finding R-5 · ClassCard's booking handler could still
// throw an uncaught error, on the success path.
//
// S11-9 caught a refused booking. On success the handler then read
// `refreshClassesProvider` through the card's `ref` after the await: a card
// unmounted while the booking was in flight (the list re-read, or the member
// left) threw "Cannot use ref after the widget was disposed" — the uncaught
// error S11-9 meant to end — and the list was not refreshed although the seat
// was booked. The notifier is now taken before the await (the M19 SA-7 b
// shape), so a booking that lands after the card has gone still refreshes
// the list.
//
// MOCKED: as m19_class_card_book_failure_test (a LiveClassService fake
// through liveClassServiceProvider), with the booking held until released.
// HOW TO SEE IT FAIL: class_card.dart from
// cplus-run/mission19/before_copies/r5/.

class _Service implements LiveClassService {
  _Service(this.answer);
  final Future<String> Function() answer;
  int calls = 0;

  @override
  Future<String> bookClass(String classId) {
    calls++;
    return answer();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FitnessClass _class() => FitnessClass(
      id: 'c1',
      title: 'Morning HIIT',
      description: 'Sweat',
      category: ClassCategory.hiit,
      status: ClassStatus.upcoming,
      startTime: DateTime.now().add(const Duration(days: 1)),
      durationMinutes: 45,
      capacity: 20,
      bookedCount: 3,
      waitlistCount: 0,
      instructor:
          ClassInstructor(id: 'i1', name: 'Kim', role: 'Coach', rating: 4.8),
      location: 'Studio A',
      isVirtual: false,
      isBooked: false,
      isWaitlisted: false,
      tags: const [],
    );

void main() {
  final reported = <AppFailure>[];
  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  testWidgets(
      'a booking that lands after the card has gone: no error, and the '
      'list is still re-read', (t) async {
    final held = Completer<String>();
    final service = _Service(() => held.future);
    await t.binding.setSurfaceSize(const Size(500, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer(
        overrides: [liveClassServiceProvider.overrideWithValue(service)]);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
          home: Scaffold(body: ClassCard(fitnessClass: _class(), index: 0))),
    ));
    await t.pump(const Duration(seconds: 2)); // the entrance animation
    await t.tap(find.text('Book'));
    await t.pump();
    expect(service.calls, 1, reason: 'premise: the booking is in flight');
    // The card goes (the list re-read, or the member left); the app stays.
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: Scaffold(body: SizedBox())),
    ));
    held.complete('confirmed');
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(t.takeException(), isNull,
        reason: 'THE defect: ref was used after the card was disposed');
    expect(c.read(refreshClassesProvider), 1,
        reason: 'THE defect: the seat was booked but the list not re-read');
    expect(reported, isEmpty);
  });
}
