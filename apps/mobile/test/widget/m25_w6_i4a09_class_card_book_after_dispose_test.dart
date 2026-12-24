import 'dart:async';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/class_provider.dart';
import 'package:circle_fitness/features/classes/presentation/widgets/class_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 25 · W6 · I4A-09 (REVIEW_I4_ASYNC): ClassCard's Book takes the
// list's refresh controller before the await (M19 R-5) and bumped it after
// the booking landed. An account change during the booking disposes the whole
// generation's container (AccountScope), and with it that controller: the bump
// was "Tried to use StateController after dispose" (a debug assertion, an
// uncaught error from onTap; a no-op in release). The bump is now skipped
// when the controller is gone, as coach_classes_screen's is (REVIEW_I3_DE
// DE-1). The list of a container that is still alive is still re-read.
//
// Harness: m19_class_card_booked_after_unmount_test's (a LiveClassService
// fake through liveClassServiceProvider, the booking held). MOCKED.
// HOW TO SEE IT FAIL: class_card.dart from
// cplus-run/mission25/impl/W6/before/ (logs/I4A-09_before.log).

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

  Future<(ProviderContainer, Completer<String>, _Service)> book(
      WidgetTester t) async {
    final held = Completer<String>();
    final service = _Service(() => held.future);
    await t.binding.setSurfaceSize(const Size(500, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer(
        overrides: [liveClassServiceProvider.overrideWithValue(service)]);
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: MaterialApp(
          home: Scaffold(body: ClassCard(fitnessClass: _class(), index: 0))),
    ));
    await t.pump(const Duration(seconds: 2)); // the entrance animation
    await t.tap(find.text('Book'));
    await t.pump();
    expect(service.calls, 1, reason: 'premise: the booking is in flight');
    return (c, held, service);
  }

  testWidgets(
      'THE defect: the account changes while the booking is out (its '
      'container is disposed), then it lands: nothing throws', (t) async {
    final (c, held, _) = await book(t);
    // AccountScope unmounts the generation and disposes its container.
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox())));
    c.dispose();
    held.complete('confirmed');
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(t.takeException(), isNull,
        reason: 'I4A-09: the disposed refresh controller was bumped');
    expect(reported, isEmpty);
  });

  testWidgets(
      'control: the card is gone but its container is alive: the list is '
      'still re-read', (t) async {
    final (c, held, _) = await book(t);
    addTearDown(c.dispose);
    await t.pumpWidget(UncontrolledProviderScope(
      container: c,
      child: const MaterialApp(home: Scaffold(body: SizedBox())),
    ));
    held.complete('confirmed');
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(t.takeException(), isNull);
    expect(c.read(refreshClassesProvider), 1);
  });

  testWidgets('control: the card is still there: the list is re-read',
      (t) async {
    final (c, held, _) = await book(t);
    addTearDown(c.dispose);
    held.complete('confirmed');
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(t.takeException(), isNull);
    expect(c.read(refreshClassesProvider), 1);
    expect(reported, isEmpty);
  });
}
