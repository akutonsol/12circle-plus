import '../observability/app_failure.dart';

/// M22 · X-01: a `numeric` column's value as a finite number, or null.
///
/// A `numeric` column can hold NaN and ±Infinity, and PostgREST sends them as
/// the JSON strings "NaN", "Infinity" and "-Infinity" (no JSON number can be
/// one). Read `as num?`, any of them threw, and failed the whole list it was
/// in. Here a value that is not a finite number is read as no value — what
/// every caller already does with a missing one — and reported with [what]
/// (the table, column and row) and the value itself, so it is neither turned
/// into a number nor lost without a trace.
///
/// A finite number sent as a string is read as that number.
double? finiteNumberOrNull(Object? value, String what) {
  if (value == null) return null;
  final d = switch (value) {
    num n => n.toDouble(),
    String s => double.tryParse(s),
    _ => null,
  };
  if (d != null && d.isFinite) return d;
  reportError(
      'finiteNumberOrNull', StateError('$what is not a finite number: $value'));
  return null;
}
