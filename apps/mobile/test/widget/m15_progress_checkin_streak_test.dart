import 'dart:convert';

import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_hub.dart';
import 'package:circle_fitness/features/checkins/presentation/checkin_hub_sections.dart';
import 'package:circle_fitness/features/checkins/presentation/daily_checkin_screen.dart';
import 'package:circle_fitness/features/coach/domain/coach_ecosystem_provider.dart'
    show todayScoreProvider, weekScoresProvider;
import 'package:circle_fitness/features/coach/domain/coach_provider.dart';
import 'package:circle_fitness/features/scoring/domain/score_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// M15 · the weekly check-in screen.
//
//  * The "Week streak" chip read the streak once, when the screen opened. A
//    successful submit made this week a checked-in week and the chip went on
//    showing the streak from before it, until the screen was opened again.
//  * The sleep slider's label said "Good" from 6 h, and its colour turned to
//    the error colour below 7 h: 6.0-6.9 h read "Good" in red.
//
// Harness: as daily_checkin_refresh_test.dart (a fake PostgREST, the screen's
// other reads overridden).

const _uid = '00000000-0000-4000-8000-00000000c41d';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp = DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/ 1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

String _day(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

/// The Monday of this week and of the [n] weeks before it.
List<String> _mondays(int n) {
  final now = DateTime.now();
  final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
  return [
    for (var i = 0; i <= n; i++)
      _day(DateTime(monday.year, monday.month, monday.day - 7 * i)),
  ];
}

class _Backend extends http.BaseClient {
  /// The weeks checked in BEFORE this one (the streak read's rows).
  List<String> earlierWeeks = const [];
  int checkinWrites = 0;
  int streakReads = 0;

  http.StreamedResponse _reply(http.BaseRequest request, int status, Object body) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        request: request,
        headers: {'content-type': 'application/json'},
      );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final isCheckins = request.url.path.endsWith('/weekly_checkins');
    if (isCheckins && request.method == 'POST') {
      checkinWrites++;
      return _reply(request, 201, []);
    }
    if (isCheckins &&
        (request.url.queryParameters['select'] ?? '') == 'week_start_date') {
      streakReads++;
      // This week is there once it has been written.
      final weeks = [
        if (checkinWrites > 0) _mondays(0).first,
        ...earlierWeeks,
      ];
      return _reply(request, 200, [
        for (final w in weeks) {'week_start_date': w},
      ]);
    }
    return _reply(request, 200, []);
  }
}

late _Backend _backend;

void main() {
  setUpAll(() async {
    _backend = _Backend();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _backend,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  setUp(() {
    _backend
      ..earlierWeeks = const []
      ..checkinWrites = 0
      ..streakReads = 0;
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> open(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(700, 2200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      overrides: [
        assignedCoachProvider.overrideWith((ref) async => null),
        checkinHistoryProvider.overrideWith((ref) async => const <WeeklyCheckin>[]),
        todayScoreProvider.overrideWith((ref) async => const <String, dynamic>{}),
        weekScoresProvider.overrideWith((ref) async => const <Map<String, dynamic>>[]),
        myScoreProvider.overrideWith((ref) async => null),
        recentScoreEventsProvider
            .overrideWith((ref) async => const <Map<String, dynamic>>[]),
      ],
      child: const MaterialApp(home: DailyCheckinScreen()),
    ));
    await settle(t);
  }

  Future<void> tapSubmit(WidgetTester t) async {
    await t.tap(find.text(checkinSubmitLabel(const AsyncData(null))));
    await settle(t);
  }

  /// The figure in the "Week streak" chip; null when it shows none.
  String? streakShown(WidgetTester t) {
    final chip = find.ancestor(
        of: find.text('Week streak'), matching: find.byType(Row)).first;
    final figures = t
        .widgetList<Text>(find.descendant(of: chip, matching: find.byType(Text)))
        .map((w) => w.data)
        .where((d) => d != null && RegExp(r'^\d+$').hasMatch(d))
        .toList();
    return figures.isEmpty ? null : figures.single;
  }

  group('Week streak', () {
    testWidgets('no week before the submit, this week after: the chip shows 1',
        (t) async {
      await open(t);
      expect(streakShown(t), isNull, reason: 'premise: no streak yet');

      await tapSubmit(t);

      expect(_backend.checkinWrites, 1);
      expect(find.text('Weekly Check-In Complete!'), findsOneWidget);
      expect(streakShown(t), '1',
          reason: 'THE defect: the chip kept the streak from before the submit');
    });

    testWidgets('three weeks before, this week after: the chip goes from 3 to 4',
        (t) async {
      _backend.earlierWeeks = _mondays(3).skip(1).toList();
      await open(t);
      expect(streakShown(t), '3', reason: 'premise');

      await tapSubmit(t);

      expect(streakShown(t), '4');
    });
  });

  group('Sleep slider', () {
    Color labelColour(WidgetTester t, String label) {
      final slider = find.ancestor(
          of: find.byType(Slider), matching: find.byType(Column)).first;
      return t
          .widget<Text>(find.descendant(of: slider, matching: find.text(label)))
          .style!
          .color!;
    }

    Future<void> setSleep(WidgetTester t, double hours) async {
      t.widget<Slider>(find.byType(Slider)).onChanged!(hours);
      await t.pump();
    }

    testWidgets('6.0 to 6.5 h read "Good" in the same colour as 7 h "Good"',
        (t) async {
      await open(t);
      await setSleep(t, 7.0);
      final good = labelColour(t, 'Good');

      for (final h in [6.0, 6.5]) {
        await setSleep(t, h);
        expect(find.text('${h.toStringAsFixed(1)} hrs'), findsOneWidget,
            reason: 'premise');
        expect(labelColour(t, 'Good'), good,
            reason: 'THE defect: $h h said "Good" in the error colour');
      }
    });

    testWidgets('CONTROL: "Low" is still the error colour, "Optimal" is not',
        (t) async {
      await open(t);
      await setSleep(t, 7.0);
      final good = labelColour(t, 'Good');
      await setSleep(t, 5.5);
      final low = labelColour(t, 'Low');
      expect(low, isNot(good));
      await setSleep(t, 8.5);
      expect(labelColour(t, 'Optimal'), good);
    });
  });
}
