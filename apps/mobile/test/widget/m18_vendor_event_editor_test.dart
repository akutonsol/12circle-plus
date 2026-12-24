import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/account_app.dart';

// M18 · vendor/marketplace sweep VM-4, VM-5 and VM-6 (the vendor's event
// editor and card).
//
// VM-4. The time picker opens on the event's own time, but cancelling it
// moved the event to 9:00 AM (`t?.hour ?? 9`). Every other time picker in
// the app keeps the value on Cancel (agenda, create class).
//
// VM-5. Editing an event dated before yesterday: the date picker's first
// date was always "yesterday", below the event's own date, and Flutter's
// picker asserts `!initialDate.isBefore(firstDate)` — the row did nothing.
// The admin editor already bounds an existing event by its own date.
//
// VM-6. A blank Location was saved as '' and the card drew a pin with no
// place; it is saved as no location, and a stored '' is read as none.
//
// HOW TO SEE IT FAIL: restore
// lib/features/vendor/presentation/vendor_portal_screen.dart from
// cplus-run/mission18/before_copies/vm4_vm6/.

final _server = AccountServer();
final _realtime = FakeRealtime();
final _store = MemoryStore();

Iterable<Sent> get _eventWrites => _server.sent
    .where((s) => s.method != 'GET' && s.url.path.endsWith('/events'));

Map _row(Sent s) {
  final body = jsonDecode(s.body);
  return body is List ? body.single as Map : body as Map;
}

void main() {
  late List<AppFailure> reported;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await initAccountSupabase(_server, _realtime, _store);
    Supabase.instance.client.auth.onAuthStateChange
        .listen((_) {}, onError: (Object _) {});
  });

  setUp(() {
    _server.reset();
    reported = [];
    setFailureSink(reported.add);
    addTearDown(resetFailureSink);
    _server.rows['events:$acctA'] = [];
  });

  Map<String, Object?> event(DateTime at, {Object? location}) => {
        'id': 'ev-a',
        'vendor_id': acctA,
        'title': 'Alba Bootcamp',
        'event_date': at.toUtc().toIso8601String(),
        'is_free': true,
        'price': 0,
        'location': location,
        'event_registrations': [
          {'count': 0}
        ],
      };

  Future<void> mount(WidgetTester t) async {
    t.view.physicalSize = const Size(900, 2000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.runAsync(signOut);
    await t.runAsync(() => signInAs(acctA));
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const VendorPortalScreen()),
    ]);
    addTearDown(router.dispose);
    await t.pumpWidget(
        ProviderScope(child: MaterialApp.router(routerConfig: router)));
    await settleApp(t, 4);
  }

  Future<void> end(WidgetTester t) async {
    await settleApp(t, 2);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(signOut);
    await t.pump(const Duration(seconds: 5));
  }

  Future<void> tapButton(WidgetTester t, String text) async {
    final button = find.text(text);
    await t.ensureVisible(button);
    await t.pump();
    await t.tap(button);
    await settleApp(t, 6);
  }

  Future<void> edit(WidgetTester t) async {
    await t.tap(find.byIcon(Icons.more_horiz));
    await settleApp(t, 10);
    await t.tap(find.text('Edit'));
    await settleApp(t, 10);
    expect(find.text('Edit Event'), findsOneWidget, reason: 'premise');
  }

  Finder dateRow() => find.descendant(
      of: find.byType(BottomSheet), matching: find.byIcon(Icons.event));

  group('VM-4 · cancelling the time picker keeps the time', () {
    testWidgets('an event at 7 pm stays at 7 pm', (t) async {
      final d = DateTime.now().add(const Duration(days: 10));
      final at = DateTime(d.year, d.month, d.day, 19, 0);
      _server.rows['events:$acctA'] = [event(at)];
      await mount(t);
      await edit(t);
      await t.tap(dateRow());
      await settleApp(t, 6);
      expect(find.byType(DatePickerDialog), findsOneWidget, reason: 'premise');
      await t.tap(find.text('OK'));
      await settleApp(t, 6);
      expect(find.byType(TimePickerDialog), findsOneWidget, reason: 'premise');
      await t.tap(find.text('Cancel'));
      await settleApp(t, 6);
      await tapButton(t, 'Save changes');
      expect(_eventWrites, hasLength(1), reason: 'premise: saved');
      final saved =
          DateTime.parse(_row(_eventWrites.single)['event_date'] as String)
              .toLocal();
      expect((saved.hour, saved.minute), (19, 0),
          reason: 'THE defect: moved to 9:00 AM');
      expect((saved.year, saved.month, saved.day), (at.year, at.month, at.day));
      await end(t);
    });

    testWidgets('control: a time picked is the time saved', (t) async {
      final d = DateTime.now().add(const Duration(days: 10));
      _server.rows['events:$acctA'] = [
        event(DateTime(d.year, d.month, d.day, 19, 0))
      ];
      await mount(t);
      await edit(t);
      await t.tap(dateRow());
      await settleApp(t, 6);
      await t.tap(find.text('OK'));
      await settleApp(t, 6);
      await t.tap(find.text('OK'));
      await settleApp(t, 6);
      await tapButton(t, 'Save changes');
      final saved =
          DateTime.parse(_row(_eventWrites.single)['event_date'] as String)
              .toLocal();
      expect((saved.hour, saved.minute), (19, 0));
      await end(t);
    });
    testWidgets('review S11-4: a DIFFERENT time picked is the time saved',
        (t) async {
      // The control above keeps 7 pm and so would pass if the picked time were
      // ignored. Here 8:30 is typed (input mode; PM stays selected).
      final d = DateTime.now().add(const Duration(days: 10));
      _server.rows['events:$acctA'] = [
        event(DateTime(d.year, d.month, d.day, 19, 0))
      ];
      await mount(t);
      await edit(t);
      await t.tap(dateRow());
      await settleApp(t, 6);
      await t.tap(find.text('OK'));
      await settleApp(t, 6);
      expect(find.byType(TimePickerDialog), findsOneWidget, reason: 'premise');
      final toInput = find.descendant(
          of: find.byType(TimePickerDialog),
          matching: find.byWidgetPredicate((w) =>
              w is Icon &&
              (w.icon == Icons.keyboard_outlined || w.icon == Icons.keyboard)));
      await t.tap(toInput);
      await settleApp(t, 6);
      final fields = find.descendant(
          of: find.byType(TimePickerDialog), matching: find.byType(TextField));
      expect(fields, findsNWidgets(2), reason: 'premise: hour and minute');
      await t.enterText(fields.at(0), '8');
      await t.enterText(fields.at(1), '30');
      await settleApp(t, 2);
      await t.tap(find.text('OK'));
      await settleApp(t, 6);
      await tapButton(t, 'Save changes');
      final saved =
          DateTime.parse(_row(_eventWrites.single)['event_date'] as String)
              .toLocal();
      expect((saved.hour, saved.minute), (20, 30),
          reason: 'S11-4: the picked time was not the time saved');
      await end(t);
    });
  });

  group('VM-5 · an event dated in the past can have its date changed', () {
    testWidgets('the date picker opens for last week\'s event', (t) async {
      final d = DateTime.now().subtract(const Duration(days: 7));
      _server.rows['events:$acctA'] = [
        event(DateTime(d.year, d.month, d.day, 18, 0))
      ];
      await mount(t);
      await edit(t);
      await t.tap(dateRow());
      await settleApp(t, 6);
      expect(t.takeException(), isNull,
          reason: 'THE defect: the picker asserted on its first date');
      expect(find.byType(DatePickerDialog), findsOneWidget,
          reason: 'THE defect: the row did nothing');
      await t.tap(find.text('Cancel'));
      await settleApp(t, 6);
      await end(t);
    });

    testWidgets(
        'review S11-5: an event dated past the two-year window opens its picker',
        (t) async {
      // lastDate was now+730 days: an event stored further out (an admin
      // edit, or one created two years ago) put initialDate after lastDate.
      final d = DateTime.now().add(const Duration(days: 800));
      _server.rows['events:$acctA'] = [
        event(DateTime(d.year, d.month, d.day, 18, 0))
      ];
      await mount(t);
      await edit(t);
      await t.tap(dateRow());
      await settleApp(t, 6);
      expect(t.takeException(), isNull,
          reason: 'S11-5: the picker asserted on its last date');
      expect(find.byType(DatePickerDialog), findsOneWidget,
          reason: 'S11-5: the row did nothing');
      await t.tap(find.text('Cancel'));
      await settleApp(t, 6);
      await end(t);
    });

    testWidgets('control: a new event still starts no earlier than yesterday',
        (t) async {
      await mount(t);
      await t.tap(find.text('New Event'));
      await settleApp(t, 10);
      await t.tap(dateRow());
      await settleApp(t, 6);
      final picker = t.widget<DatePickerDialog>(find.byType(DatePickerDialog));
      final y = DateTime.now().subtract(const Duration(days: 1));
      expect(picker.firstDate, DateTime(y.year, y.month, y.day));
      await t.tap(find.text('Cancel'));
      await settleApp(t, 6);
      await end(t);
    });
  });

  group('VM-6 · a blank location is no location', () {
    testWidgets('a new event with Location blank is saved with none',
        (t) async {
      await mount(t);
      await t.tap(find.text('New Event'));
      await settleApp(t, 10);
      await t.enterText(find.byType(TextField).first, 'Online Stretch');
      await t.pump();
      await tapButton(t, 'Create event');
      expect(_eventWrites, hasLength(1), reason: 'premise: created');
      final row = _row(_eventWrites.single);
      expect(row.containsKey('location'), isTrue);
      expect(row['location'], isNull, reason: "THE defect: saved as ''");
      await end(t);
    });

    testWidgets("a stored '' draws no pin on the vendor's card", (t) async {
      final d = DateTime.now().add(const Duration(days: 10));
      _server.rows['events:$acctA'] = [event(d, location: '')];
      await mount(t);
      expect(find.text('Alba Bootcamp'), findsOneWidget, reason: 'premise');
      expect(find.byIcon(Icons.place_outlined), findsNothing,
          reason: 'THE defect: a pin with no place');
      await end(t);
    });

    testWidgets('control: a real location is saved and drawn', (t) async {
      final d = DateTime.now().add(const Duration(days: 10));
      _server.rows['events:$acctA'] = [event(d, location: 'Hope Gardens')];
      await mount(t);
      expect(find.byIcon(Icons.place_outlined), findsOneWidget);
      expect(find.text('Hope Gardens'), findsOneWidget);
      await end(t);
    });
  });
}
