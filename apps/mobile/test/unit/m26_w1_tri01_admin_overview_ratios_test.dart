import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/admin/domain/admin_metrics.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 26 · W1 · M26-TRI-01 (TRIAGE_M26 §5), the admin overviews' part:
// two `numeric` ratios were read `as num?` while every other figure of the
// same row goes through the file's tolerant readers:
// `coach_clients_per_active_coach` (admin_user_overview,
// admin_metrics.dart:224) and `churn_rate_pct` (admin_revenue_overview,
// :446). A `numeric` can hold NaN and ±Infinity, which PostgREST sends as the
// strings "NaN" / "Infinity" / "-Infinity"; any string threw a TypeError in
// `fromRow`, and the WHOLE overview failed for one figure. Both are now read
// with `finiteNumberOrNull` (the M22 X-01 / NUM-08 convention): a numeric
// string is its number; anything else is null (the figure is not drawn, as
// for a missing one), recorded. A JSON number is read exactly as before.
// No default existed, so none is added.
//
// Pure unit test of the two `fromRow`s. MOCKED: nothing.
// HOW TO SEE IT FAIL: admin_metrics.dart from
// cplus-run/mission26/impl/W1/before/ (logs/TRI01_before.log).

void main() {
  final reported = <AppFailure>[];
  setUp(() {
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  List<String> notFinite() => [
        for (final f in reported)
          if (f.origin == 'finiteNumberOrNull') f.error.toString()
      ];

  Object? read(Object? Function() f) {
    try {
      return f();
    } catch (e) {
      return e;
    }
  }

  final users = {
    'users_total': 10,
    'clients_total': 6,
    'coaches_total': 3,
  };
  final revenue = {
    'paid_total_cents': 120000,
    'churn_cancellations_month': 2,
  };

  group('coach_clients_per_active_coach (admin_user_overview)', () {
    for (final (name, value) in [
      ('"NaN"', 'NaN' as Object),
      ('"Infinity"', 'Infinity'),
      ('"-Infinity"', '-Infinity'),
      ('the string "many"', 'many'),
      ('a bool (true)', true),
    ]) {
      test(
          'THE defect: $name is no ratio (recorded); the rest of the overview '
          'is read', () {
        final out = read(() => AdminUserOverview.fromRow(
            {...users, 'coach_clients_per_active_coach': value}));
        expect(out, isA<AdminUserOverview>(),
            reason: 'M26-TRI-01: $value as num? threw (admin_metrics:224)');
        final o = out as AdminUserOverview;
        expect(o.coachClientsPerActiveCoach, isNull);
        expect(o.usersTotal, 10);
        expect(o.coachesTotal, 3);
        expect(notFinite(), hasLength(1));
        expect(
            notFinite().single,
            allOf(contains('coach_clients_per_active_coach'),
                contains('$value')));
      });
    }

    test('THE defect: a numeric string "2.5" is 2.5, nothing recorded', () {
      final out = read(() => AdminUserOverview.fromRow(
          {...users, 'coach_clients_per_active_coach': '2.5'}));
      expect(out, isA<AdminUserOverview>());
      expect((out as AdminUserOverview).coachClientsPerActiveCoach, 2.5);
      expect(notFinite(), isEmpty);
    });

    for (final (value, want) in [
      (2.5, 2.5),
      (0, 0.0),
      (3, 3.0),
      (null, null)
    ]) {
      test('CONTROL: $value is $want, as before', () {
        final o = AdminUserOverview.fromRow(
            {...users, 'coach_clients_per_active_coach': value});
        expect(o.coachClientsPerActiveCoach, want);
        expect(notFinite(), isEmpty);
      });
    }
  });

  group('churn_rate_pct (admin_revenue_overview)', () {
    for (final (name, value) in [
      ('"NaN"', 'NaN' as Object),
      ('"Infinity"', 'Infinity'),
      ('"-Infinity"', '-Infinity'),
      ('the string "high"', 'high'),
      ('a bool (true)', true),
    ]) {
      test(
          'THE defect: $name is no churn rate (recorded); the rest of the '
          'overview is read', () {
        final out = read(() => AdminRevenueOverview.fromRow(
            {...revenue, 'churn_rate_pct': value}));
        expect(out, isA<AdminRevenueOverview>(),
            reason: 'M26-TRI-01: $value as num? threw (admin_metrics:446)');
        final o = out as AdminRevenueOverview;
        expect(o.churnRatePct, isNull);
        expect(o.paidTotalCents, 120000);
        expect(o.churnCancellationsMonth, 2);
        expect(notFinite(), hasLength(1));
        expect(notFinite().single,
            allOf(contains('churn_rate_pct'), contains('$value')));
      });
    }

    test('THE defect: a numeric string "12.5" is 12.5, nothing recorded', () {
      final out = read(() =>
          AdminRevenueOverview.fromRow({...revenue, 'churn_rate_pct': '12.5'}));
      expect(out, isA<AdminRevenueOverview>());
      expect((out as AdminRevenueOverview).churnRatePct, 12.5);
      expect(notFinite(), isEmpty);
    });

    for (final (value, want) in [
      (12.5, 12.5),
      (0, 0.0),
      (7, 7.0),
      (null, null)
    ]) {
      test('CONTROL: $value is $want, as before', () {
        final o =
            AdminRevenueOverview.fromRow({...revenue, 'churn_rate_pct': value});
        expect(o.churnRatePct, want);
        expect(notFinite(), isEmpty);
      });
    }
  });
}
