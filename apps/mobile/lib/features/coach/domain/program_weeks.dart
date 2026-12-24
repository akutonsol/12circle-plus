/// How many weeks [program] runs: its `duration_weeks`, or 12 (the column's
/// default) when the row has none or an unusable value.
///
/// M19 · AJ-1: Weekly Review and Continuous Coaching offered W1–W12 for every
/// program, so weeks 13+ of a longer program could never be reviewed, and a
/// 4-week program offered weeks that do not exist.
int programWeeks(Map<String, dynamic>? program) {
  final w = program?['duration_weeks'];
  final n = w is num ? w.toInt() : int.tryParse('${w ?? ''}');
  return n != null && n >= 1 ? n : 12;
}

/// [week] kept inside [program]'s weeks (its last week when past the end).
int weekWithin(int week, Map<String, dynamic>? program) =>
    week.clamp(1, programWeeks(program));
