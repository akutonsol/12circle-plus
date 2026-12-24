import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/realtime/realtime.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/classes/data/live_class_service.dart';
import 'package:circle_fitness/features/classes/presentation/classes_screen.dart';
import 'package:circle_fitness/features/classes/presentation/coach_classes_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 24 · Item 4 · batch X3 · NUM-03 (REVIEW_I4_NUMERIC): one class with
// an unreadable price no longer takes every member's Classes screen down.
//
// `classes.price` is an unconstrained `numeric`, and any signed-in account can
// insert a class (policy 001:392). A stored NaN / ±Infinity comes back as the
// strings "NaN" / "Infinity" (F1), a 1e400 as double.infinity (F2).
// LiveClassService._mapRow read `price as num?` inside `data.map`, so one such
// class threw out of getUpcomingClasses (which propagates by design,
// F-15/F-16) and What's on said the classes could not be loaded — for every
// member, on every retry. The coach's own list (getMyCreatedClasses) failed the
// same way, and getMyBookings caught it into an empty list.
//
// The price is now read with finiteNumberOrNull (recorded): unreadable is no
// price (null), the existing "no price" — the member's screens do not show a
// class price (B-02), and the coach's own list shows null as "Free". No
// wording is added.
//
// MOCKED: RowCheckingPostgrest (signed in), `classes` served raw so 1e400 can
// go out as its digits.
// HOW TO SEE IT FAIL: live_class_service.dart from
// cplus-run/mission24/impl/I4_X3/before/.

const _uid = '00000000-0000-4000-8000-00000000a503';
const _huge = '__HUGE__';

class _Server extends RowCheckingPostgrest {
  _Server(super.uid);

  /// `classes` rows (every read of the table), served raw.
  List<Map<String, Object?>> classes = [];

  /// `class_bookings` rows for getMyBookings (each embeds its class).
  List<Map<String, Object?>> bookings = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    final rows = request.method != 'GET'
        ? null
        : path.endsWith('/rest/v1/classes')
            ? classes
            : path.endsWith('/rest/v1/class_bookings') &&
                    '${request.url.queryParameters['select']}'
                        .contains('classes!inner')
                ? bookings
                : null;
    if (rows != null) {
      final body = jsonEncode(rows).replaceAll('"$_huge"', '1${'0' * 400}');
      return http.StreamedResponse(Stream.value(utf8.encode(body)), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

Map<String, Object?> _class(String id, String title, Object? price) => {
      'id': id,
      'coach_id': _uid,
      'title': title,
      'description': '',
      'type': 'strength',
      'status': 'scheduled',
      'scheduled_at':
          DateTime.now().toUtc().add(const Duration(days: 2)).toIso8601String(),
      'duration_minutes': 45,
      'max_capacity': 12,
      'current_enrolled': 3,
      'location': 'North Pavilion',
      'is_online': false,
      'price': price,
      'public_profiles': {
        'id': _uid,
        'first_name': 'Avery',
        'last_name': 'Stone',
      },
    };

void main() {
  late _Server server;
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    server = _Server(_uid);
    await initSignedInSupabase(server);
  });

  setUp(() {
    server.reset();
    server.classes = [
      _class('k-nan', 'Kettlebell Basics', 'NaN'),
      _class('k-ok', 'Mobility Flow', 12.5),
      _class('k-free', 'Open Gym', null),
    ];
    server.bookings = [];
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> origins() => [for (final f in reported) f.origin];

  test(
      'THE defect: getUpcomingClasses with one class priced "NaN" returns '
      'every class; that one has no price (null), recorded', () async {
    final got = await LiveClassService().getUpcomingClasses();
    expect({
      for (final c in got) c.id: c.price
    }, {
      'k-nan': null,
      'k-ok': 12.5,
      'k-free': null
    }, reason: 'THE defect: the whole read threw');
    expect(origins().toSet(), {'finiteNumberOrNull'});
  });

  test('"Infinity" and 1e400 (decoded as Infinity): no price, never infinite',
      () async {
    server.classes = [
      _class('k-inf', 'Kettlebell Basics', 'Infinity'),
      _class('k-huge', 'Spin', _huge),
      _class('k-ok', 'Mobility Flow', 12.5),
    ];
    final got = await LiveClassService().getUpcomingClasses();
    expect({
      for (final c in got) c.id: c.price
    }, {
      'k-inf': null,
      'k-huge': null,
      'k-ok': 12.5
    }, reason: 'THE defect: threw ("Infinity") or Infinity (1e400)');
  });

  test('control: readable prices are read as before, nothing recorded',
      () async {
    server.classes = [
      _class('k-ok', 'Mobility Flow', 12.5),
      _class('k-int', 'Spin', 15),
      _class('k-free', 'Open Gym', null),
    ];
    final got = await LiveClassService().getUpcomingClasses();
    expect({for (final c in got) c.id: c.price},
        {'k-ok': 12.5, 'k-int': 15.0, 'k-free': null});
    expect(origins(), isEmpty);
  });

  test(
      'getMyBookings: a booked class priced "NaN" is still among the '
      'bookings (it was caught into an empty list)', () async {
    server.bookings = [
      {'status': 'confirmed', 'classes': _class('k-nan', 'Kettlebell', 'NaN')},
      {'status': 'waitlisted', 'classes': _class('k-ok', 'Mobility', 12.5)},
    ];
    final got = await LiveClassService().getMyBookings();
    expect([
      for (final c in got) (c.id, c.price, c.isBooked, c.isWaitlisted)
    ], [
      ('k-nan', null, true, false),
      ('k-ok', 12.5, false, true)
    ], reason: 'THE defect: "my bookings" read as none');
  });

  testWidgets(
      'THE defect, as a member sees it: What\'s on lists every class, not '
      '"couldn\'t load"', (t) async {
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'client'}),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: const MaterialApp(home: ClassesScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text("What's on"), findsOneWidget, reason: 'premise');
    for (final title in ['Kettlebell Basics', 'Mobility Flow', 'Open Gym']) {
      expect(find.text(title), findsOneWidget,
          reason: 'THE defect: the classes failed to load ($title)');
    }
    expect(find.textContaining("Couldn't load"), findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });

  testWidgets(
      'the coach\'s own list: every class shows; the unreadable price is '
      'shown as no price ("Free"), never "\$NaN" or "\$Infinity"', (t) async {
    server.classes = [
      _class('k-nan', 'Kettlebell Basics', 'NaN'),
      _class('k-huge', 'Spin', _huge),
      _class('k-ok', 'Mobility Flow', 12.5),
    ];
    t.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(900, 2400);
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        currentUserProvider
            .overrideWithValue(Supabase.instance.client.auth.currentUser),
        currentUserProfileProvider
            .overrideWith((ref) async => {'id': _uid, 'role': 'coach'}),
        tableTickerProvider.overrideWith((ref, t) => Stream.value(0)),
      ],
      child: const MaterialApp(home: CoachClassesScreen()),
    ));
    for (var i = 0; i < 6; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
    for (final title in ['Kettlebell Basics', 'Spin', 'Mobility Flow']) {
      expect(find.text(title), findsOneWidget,
          reason: 'THE defect: "Could not load classes." ($title)');
    }
    expect(find.text('Free'), findsNWidgets(2),
        reason: 'no readable price: the existing no-price label');
    expect(find.text(r'$12.50'), findsOneWidget, reason: 'control');
    expect(find.textContaining('Infinity'), findsNothing);
    expect(find.textContaining('NaN'), findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  });
}
