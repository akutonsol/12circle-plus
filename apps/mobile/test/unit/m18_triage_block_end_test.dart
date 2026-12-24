import 'dart:convert';

import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage.dart';
import 'package:circle_fitness/features/dashboard/domain/coach_triage_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/row_checking_postgrest.dart';

// Mission 18 · CL-6 (completeness sweep): coach triage's "Block ends <day>"
// named the wrong last day.
//
// A programme's weeks are Monday-to-Sunday, week 1 being the week containing
// `start_date` (program_schedule.dart; owner ruling R2, 2026-11-09, by which
// the client reads "Program complete" after week N). Triage counted the block
// as `start_date + N × 7 days`: for a programme started on a Wednesday it said
// "Block ends Wednesday", 3 days after the client's last scheduled Sunday,
// and the day after the last day even for a Monday start. The end is now the
// Sunday of week N, and day counts are taken on calendar dates.
//
// Harness: the shared signed-in fake (support/row_checking_postgrest.dart);
// dates are relative to today, so the expectations are computed the R2 way.
// HOW TO SEE IT FAIL: coach_triage_provider.dart from
// cplus-run/mission18/before_copies/cl6/ (failfirst/m18_cl6_prefix.log).

const _coach = '00000000-0000-4000-8000-0000000018c6';

/// The shared fake, answering the risk RPC (a POST) with no rows, as a read.
class _Server extends RowCheckingPostgrest {
  _Server() : super(_coach);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.contains('/rpc/')) {
      return http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
          request: request, headers: {'content-type': 'application/json'});
    }
    return super.send(request);
  }
}

final _server = _Server();

String _date(DateTime d) => d.toIso8601String().split('T')[0];

/// Calendar days from today to [d].
int _daysUntil(DateTime d) {
  final now = DateTime.now();
  return DateTime.utc(d.year, d.month, d.day)
      .difference(DateTime.utc(now.year, now.month, now.day))
      .inDays;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initSignedInSupabase(_server);
  });

  setUp(_server.reset);

  Future<ClientSignals> signalsFor(DateTime start, int weeks) async {
    _server.reads['coach_client_relationships'] = [
      {'client_id': 'c1'}
    ];
    _server.reads['user_profiles'] = [
      {'id': 'c1', 'first_name': 'Ana', 'last_name': 'Ruiz'}
    ];
    _server.reads['workout_program_assignments'] = [
      {
        'client_id': 'c1',
        'program_id': 'p1',
        'status': 'active',
        'start_date': _date(start),
      }
    ];
    _server.reads['workout_programs'] = [
      {'id': 'p1', 'plan': null, 'duration_weeks': weeks}
    ];
    final c = ProviderContainer(overrides: [
      currentUserProvider
          .overrideWithValue(Supabase.instance.client.auth.currentUser),
    ]);
    addTearDown(c.dispose);
    c.listen(coachTriageSignalsProvider, (_, __) {});
    final list = await c.read(coachTriageSignalsProvider.future);
    return list.singleWhere((s) => s.clientId == 'c1');
  }

  // review_post PT-7: read when each test runs, not once at load (a run that
  // crossed Sunday→Monday midnight in between failed falsely).
  DateTime monday() {
    final now = DateTime.now();
    return DateTime(now.year, now.month, now.day - (now.weekday - 1));
  }

  test('a block started on a Wednesday ends on the Sunday of its last week',
      () async {
    final thisMonday = monday();
    // Last week's Wednesday, two weeks: week 1 is last week, week 2 this one.
    final start =
        DateTime(thisMonday.year, thisMonday.month, thisMonday.day - 5);
    final lastDay =
        DateTime(thisMonday.year, thisMonday.month, thisMonday.day + 6);
    final s = await signalsFor(start, 2);
    expect(s.blockEndsOn, 'Sunday',
        reason: 'THE defect: start + 14 days is a Wednesday, 3 days after the '
            "client's last scheduled day");
    expect(s.daysUntilBlockEnds, _daysUntil(lastDay));
  });

  test(
      'a block started on a Monday ends on its last Sunday, not the Monday '
      'after', () async {
    final thisMonday = monday();
    final start =
        DateTime(thisMonday.year, thisMonday.month, thisMonday.day - 7);
    final lastDay =
        DateTime(thisMonday.year, thisMonday.month, thisMonday.day + 6);
    final s = await signalsFor(start, 2);
    expect(s.blockEndsOn, 'Sunday');
    expect(s.daysUntilBlockEnds, _daysUntil(lastDay),
        reason: 'start + 14 days is the day after the last day');
  });

  test('a block whose last week has passed is counted from its own Sunday',
      () async {
    final thisMonday = monday();
    // Started three weeks ago on a Friday, one week long: ended that Sunday.
    final start =
        DateTime(thisMonday.year, thisMonday.month, thisMonday.day - 17);
    final lastDay =
        DateTime(thisMonday.year, thisMonday.month, thisMonday.day - 15);
    final s = await signalsFor(start, 1);
    expect(s.blockEndsOn, 'Sunday');
    expect(s.daysUntilBlockEnds, _daysUntil(lastDay));
    expect(s.daysUntilBlockEnds, isNegative);
  });
}
