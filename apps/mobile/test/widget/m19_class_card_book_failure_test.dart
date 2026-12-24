import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/widgets/class_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 19 · S11-9 · ClassCard's Book: a refused booking had no failure
// path.
//
// M18 (CL-SO) made `LiveClassService.bookClass` refuse a signed-out caller
// with a StateError, and its other failures (offline, refused by the server)
// always reached the tap the same way: `onTap: () async { await bookClass;
// … }` with nothing around it — an uncaught error, the member told nothing,
// nothing recorded. ClassCard is not used by any screen today (M18 S11-9);
// removing it is a cleanup that waits for authorization (the OD-M15-19
// class), so it is given the failure path instead: the house "Couldn't book
// that class — …" and a record.
//
// `ClassNotifier.bookClass` / `cancelBooking` (also unused) throw before they
// change their state, so their caller gets the error and the list stays
// true: no change there.
//
// MOCKED: liveClassServiceProvider (a service that refuses or answers).
// HOW TO SEE IT FAIL: class_card.dart from
// cplus-run/mission19/before_copies/s11_9/.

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

  late ProviderContainer c;

  Future<void> book(WidgetTester t, _Service service) async {
    await t.binding.setSurfaceSize(const Size(500, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    c = ProviderContainer(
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
    await t.pump(const Duration(milliseconds: 500));
  }

  testWidgets('a refused booking is said and recorded, not thrown', (t) async {
    final service =
        _Service(() async => throw StateError('bookClass: not signed in'));
    await book(t, service);
    expect(service.calls, 1, reason: 'premise: the booking was asked for');
    expect(t.takeException(), isNull,
        reason: 'THE defect: the refusal was an uncaught error');
    expect(find.textContaining("Couldn't book that class"), findsOneWidget,
        reason: 'THE defect: the member was told nothing');
    expect(reported.map((f) => f.origin), ['ClassCard.book']);
    expect(c.read(refreshClassesProvider), 0,
        reason: 'nothing was booked: the list is not re-read as if it were');
  });

  testWidgets('control: a booking that is answered says nothing wrong',
      (t) async {
    final service = _Service(() async => 'confirmed');
    await book(t, service);
    expect(service.calls, 1);
    expect(t.takeException(), isNull);
    expect(find.textContaining("Couldn't"), findsNothing);
    expect(reported, isEmpty);
    expect(c.read(refreshClassesProvider), 1, reason: 'as before: re-read');
  });
}
