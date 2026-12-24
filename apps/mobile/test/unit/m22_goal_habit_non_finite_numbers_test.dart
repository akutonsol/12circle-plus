import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/core/utils/finite_number.dart';
import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/coach/data/coach_program_service.dart';
import 'package:circle_fitness/features/coach/data/score_service.dart';
import 'package:circle_fitness/features/compliance/data/compliance_service.dart';
import 'package:circle_fitness/features/goals/data/models/goal.dart';
import 'package:circle_fitness/features/habits/domain/habit_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// M22 · X-01 (M21, recorded as R-31). `goals.start_value / current_value /
// target_value`, `client_habits.target_value` and `habit_logs.value` are
// `numeric`, and a numeric column can hold NaN and ±Infinity. PostgREST sends
// those as the JSON STRINGS "NaN", "Infinity" and "-Infinity" (a JSON number
// cannot be one), and the app read every one of them `as num?` — which throws
// on a string. So:
//
//   * the coach's Compliance roster reads ALL of the coach's clients' active
//     goals in one pass (`ComplianceService.getRoster`): one client's bad goal
//     failed the whole roster, for every client;
//   * one bad habit row failed the member's whole habit list (both the Habits
//     screen's notifier and `liveHabitsProvider`);
//   * one bad goal failed `Goal.fromMap`, so the member's goal list.
//
// A value that is not a finite number is now read as "no value" — what these
// readers already do for a missing one — and reported with the row and the
// field, so it is neither turned into a number nor hidden: the goal or habit
// is still listed; a goal with no readable values is never "on track".
//
// HOW TO SEE IT FAIL: restore goal.dart, habit_provider.dart and
// compliance_service.dart from cplus-run/mission22/before_copies/fix2_X01/.

const _coach = '00000000-0000-4000-8000-0000000c0ac4';
const _good = '00000000-0000-4000-8000-00000000600d';
const _bad = '00000000-0000-4000-8000-000000000bad';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp =
      DateTime.now().add(const Duration(days: 3650)).millisecondsSinceEpoch ~/
          1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({
        'sub': _coach,
        'role': 'authenticated',
        'exp': exp,
        'aud': 'authenticated'
      })}.'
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
          'id': _coach,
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

/// A goal row as PostgREST sends it.
Map<String, Object?> _goalRow(
        String client, Object? start, Object? current, Object? target,
        {String id = 'g'}) =>
    {
      'id': '$id-$client',
      'client_id': client,
      'coach_id': _coach,
      'title': 'Lose weight',
      'type': 'weight_loss',
      'status': 'active',
      'unit': 'kg',
      'start_value': start,
      'current_value': current,
      'target_value': target,
      'created_at': '2026-11-01T00:00:00Z',
    };

class _Server extends http.BaseClient {
  List<Map<String, Object?>> goals = [];
  List<Map<String, Object?>> habits = [];
  List<Map<String, Object?>> habitLogs = [];

  /// The `select` of each goals read.
  final goalSelects = <String?>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith('/goals')) {
      goalSelects.add(request.url.queryParameters['select']);
    }
    if (path.endsWith('/coach_client_relationships')) {
      return _json([
        {'client_id': _good},
        {'client_id': _bad},
      ], request);
    }
    if (path.endsWith('/user_profiles')) {
      return _json([
        {
          'id': _good,
          'first_name': 'Gia',
          'last_name': 'Good',
          'avatar_url': null
        },
        {
          'id': _bad,
          'first_name': 'Bo',
          'last_name': 'Bad',
          'avatar_url': null
        },
      ], request);
    }
    if (path.endsWith('/goals')) return _json(goals, request);
    if (path.endsWith('/client_habits')) return _json(habits, request);
    if (path.endsWith('/habit_logs')) return _json(habitLogs, request);
    return _json([], request);
  }

  http.StreamedResponse _json(Object? body, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), 200,
          request: r, headers: {'content-type': 'application/json'});
}

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _Habits extends CoachProgramService {
  _Habits(this.rows, this.logs);
  final List<Map<String, dynamic>> rows;
  final List<Map<String, dynamic>> logs;
  @override
  Future<List<Map<String, dynamic>>> getMyHabits() async => rows;
  @override
  Future<List<Map<String, dynamic>>> getTodayHabitLogs() async => logs;
  @override
  Future<Map<String, ({Set<String> days, int streak})>>
      getHabitHistory() async => const {};
}

const _nonFinite = ['NaN', 'Infinity', '-Infinity'];

void main() {
  late _Server server;
  late List<AppFailure> failures;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    // Habit reminders remember their owner in shared preferences on load.
    SharedPreferences.setMockInitialValues({});
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dexterous.com/flutter/local_notifications'),
            (call) async => call.method == 'initialize' ? true : null);
    server = _Server();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    failures = [];
    setFailureSink(failures.add);
    server
      ..goals = []
      ..habits = []
      ..habitLogs = []
      ..goalSelects.clear();
  });
  tearDown(resetFailureSink);

  group('Goal.fromMap', () {
    test('control: integers, doubles and nulls read as before', () {
      final g =
          Goal.fromMap(_goalRow(_good, 90, 85.5, null).cast<String, dynamic>());
      expect(g.startValue, 90.0);
      expect(g.currentValue, 85.5);
      expect(g.targetValue, isNull);
      expect(failures, isEmpty);
    });

    for (final bad in _nonFinite) {
      test('a "$bad" value is read as no value, and reported', () {
        late Goal g;
        expect(
            () => g = Goal.fromMap(
                _goalRow(_good, 90, bad, 80).cast<String, dynamic>()),
            returnsNormally,
            reason: 'THE defect: `as num?` threw on the string "$bad"');
        expect(g.startValue, 90.0, reason: 'the valid values are kept');
        expect(g.targetValue, 80.0);
        expect(g.currentValue, isNull,
            reason: 'not turned into a number it is not');
        expect(g.progress, 0.0,
            reason: 'no readable current value: no progress is claimed');
        expect(failures, hasLength(1), reason: 'and it is reported');
        expect('${failures.single.error}', contains('current_value'));
      });
    }

    // Review X-01 F1: each column is read through the check, not only
    // current_value.
    for (final col in ['start_value', 'target_value']) {
      for (final bad in _nonFinite) {
        test('a "$bad" $col is read as no value, and reported', () {
          final row = _goalRow(_good, 90, 85, 80)..[col] = bad;
          late Goal g;
          expect(() => g = Goal.fromMap(row.cast<String, dynamic>()),
              returnsNormally);
          expect(col == 'start_value' ? g.startValue : g.targetValue, isNull);
          expect(g.currentValue, 85.0, reason: 'the valid values are kept');
          expect(failures, hasLength(1));
          expect('${failures.single.error}', contains(col));
        });
      }
    }
  });

  group('finiteNumberOrNull', () {
    test('finite numbers, and finite numeric strings, are their value', () {
      expect(finiteNumberOrNull(3, 'x'), 3.0);
      expect(finiteNumberOrNull(2.5, 'x'), 2.5);
      expect(finiteNumberOrNull('12.5', 'x'), 12.5);
      expect(finiteNumberOrNull('-4', 'x'), -4.0);
      expect(failures, isEmpty);
    });

    test('null is no value and is not a failure', () {
      expect(finiteNumberOrNull(null, 'x'), isNull);
      expect(failures, isEmpty);
    });

    test('anything else is no value, reported with what it was', () {
      final bad = [..._nonFinite, double.nan, double.infinity, 'abc', true];
      for (final v in bad) {
        expect(finiteNumberOrNull(v, 'goals.x g1'), isNull, reason: '$v');
      }
      expect(failures, hasLength(7));
      expect('${failures.first.error}', contains('goals.x g1'));
      for (var i = 0; i < bad.length; i++) {
        expect('${failures[i].error}', endsWith(': ${bad[i]}'),
            reason: 'the report says what the value was');
      }
    });
  });

  group("Compliance roster: one client's bad goal", () {
    test(
        "does not fail the roster, and the other client's figures are unchanged",
        () async {
      server.goals = [
        _goalRow(_good, 100, 90, 80, id: 'a'), // 50%: on track
        _goalRow(_good, 100, 99, 80, id: 'b'), //  5%: not
        _goalRow(_bad, 100, 'NaN', 80, id: 'c'),
        _goalRow(_bad, 'Infinity', 90, '-Infinity', id: 'd'),
        _goalRow(_bad, 100, 60, 80, id: 'e'), // reached: on track
      ];
      // Goal ids that do not contain a client id, so the report's subject
      // can be told apart from the client (review round 2, item 4).
      for (final g in server.goals) {
        g['id'] = 'goal-${(g['id'] as String).split('-').first}';
      }
      Object? thrown;
      var roster = <ComplianceSummary>[];
      try {
        roster = await ComplianceService().getRoster();
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isNull,
          reason:
              "THE defect: one client's NaN goal failed every client's row");
      final good = roster.singleWhere((s) => s.clientId == _good);
      final bad = roster.singleWhere((s) => s.clientId == _bad);
      expect((good.goalsOnTrack, good.goalsTotal), (1, 2),
          reason: 'the valid client is computed exactly as before');
      expect(bad.goalsTotal, 3,
          reason: 'the unreadable goals are still counted, not hidden');
      expect(bad.goalsOnTrack, 1,
          reason: 'an unreadable goal is never counted as on track');
      expect(bad.compliance, good.compliance,
          reason: 'goals are not part of the score; nothing is fabricated');
      expect(failures, hasLength(3),
          reason: "the bad values are reported: c's current_value, d's "
              'start_value and target_value');
      // Review X-01 F5: a report names the goal row, not the client (the
      // app_failure.dart contract: no personal data in what is reported).
      for (final f in failures) {
        expect('${f.error}', isNot(contains('client ')));
        expect('${f.error}', isNot(contains(_bad)));
        expect('${f.error}', isNot(contains(_good)));
        expect('${f.error}', matches(RegExp(r'goals\.\w+ goal-[cd] ')));
      }
      expect(server.goalSelects.last, contains('id,'),
          reason: "the goal's id is read, so it can be named");
    });

    test('control: with only valid goals nothing is reported', () async {
      server.goals = [
        _goalRow(_good, 100, 90, 80),
        _goalRow(_bad, 100, 95, 80)
      ];
      final roster = await ComplianceService().getRoster();
      expect(roster.map((s) => s.goalsOnTrack).toList()..sort(), [0, 1]);
      expect(failures, isEmpty);
    });
  });

  group('Habits', () {
    Map<String, dynamic> habit(String id, Object? target) => {
          'id': id,
          'name': 'Water $id',
          'emoji': '💧',
          'category': 'nutrition',
          'target_value': target,
          'unit': 'glasses',
        };
    const h1 = '11111111-1111-4111-8111-111111111111';
    const h2 = '22222222-2222-4222-8222-222222222222';
    const h3 = '33333333-3333-4333-8333-333333333333';

    ProviderContainer notifier(
        List<Map<String, dynamic>> rows, List<Map<String, dynamic>> logs) {
      final c = ProviderContainer(overrides: [
        currentUserProvider.overrideWithValue(null),
        liveHabitNotifierProvider.overrideWith(
            (ref) => LiveHabitNotifier(_Habits(rows, logs), ScoreService())),
      ]);
      addTearDown(c.dispose);
      c.listen<Object?>(liveHabitNotifierProvider, (_, __) {});
      return c;
    }

    test('one bad habit does not fail the list (the Habits screen)', () async {
      final c = notifier([
        habit(h1, 8),
        habit(h2, 'NaN'),
        habit(h3, 2.5),
      ], [
        {'habit_id': h1, 'value': 3, 'completed': false},
        {'habit_id': h3, 'value': 'Infinity', 'completed': false},
      ]);
      await _settle();
      final state = c.read(liveHabitNotifierProvider);
      expect(state.hasError, isFalse,
          reason: 'THE defect: one "NaN" target failed the whole list');
      final habits = state.valueOrNull!;
      expect(habits.map((h) => h.id), [h1, h2, h3],
          reason: 'the bad habit is still listed');
      expect((habits[0].targetValue, habits[0].currentValue), (8, 3),
          reason: 'valid habits read as before');
      expect(habits[1].targetValue, 1,
          reason: "an unreadable target reads as the app's default for none");
      expect((habits[2].targetValue, habits[2].currentValue), (2, 0),
          reason: "an unreadable logged value reads as nothing logged");
      expect(failures.length, 2, reason: 'both bad values are reported');
    });

    test('one bad habit does not fail liveHabitsProvider', () async {
      server
        ..habits = [habit(h1, 8), habit(h2, '-Infinity')]
        ..habitLogs = [];
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final habits = await c.read(liveHabitsProvider.future);
      expect(habits.map((h) => h.id), [h1, h2]);
      expect(habits[1].targetValue, 1);
      expect(failures, hasLength(1));
    });

    test('a bad logged value does not fail liveHabitsProvider', () async {
      server
        ..habits = [habit(h1, 8), habit(h2, 4)]
        ..habitLogs = [
          {'habit_id': h1, 'value': 'NaN', 'completed': false},
          {'habit_id': h2, 'value': 3, 'completed': false},
        ];
      final c = ProviderContainer();
      addTearDown(c.dispose);
      final habits = await c.read(liveHabitsProvider.future);
      expect(habits.map((h) => h.id), [h1, h2]);
      expect(habits[0].currentValue, 0,
          reason: 'an unreadable logged value reads as nothing logged');
      expect(habits[1].currentValue, 3, reason: 'valid logs read as before');
      expect(failures, hasLength(1));
      expect('${failures.single.error}', contains('habit_logs.value'));
    });

    test('control: valid habits report nothing', () async {
      final c = notifier([
        habit(h1, 8)
      ], [
        {'habit_id': h1, 'value': 8, 'completed': true},
      ]);
      await _settle();
      final h = c.read(liveHabitNotifierProvider).valueOrNull!.single;
      expect((h.targetValue, h.currentValue, h.isCompletedToday), (8, 8, true));
      expect(failures, isEmpty);
    });
  });
}
