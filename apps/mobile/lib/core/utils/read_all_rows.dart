import 'package:supabase_flutter/supabase_flutter.dart';

/// The most rows PostgREST returns to one request: its `max_rows`, which is
/// 1000 on Supabase (supabase/config.toml sets no other).
const postgrestMaxRows = 1000;

/// Every row [query] matches, read [postgrestMaxRows] at a time (C-APP-04).
///
/// A single read of a member's whole history is cut at `max_rows` without any
/// sign that it was: the list simply ends. Anything computed from such a list
/// -- a personal record, a total, a streak -- is then computed from an
/// arbitrary part of the history. This keeps asking for the next page until a
/// page comes back short.
///
/// [query] builds a fresh request each time it is called, and must ORDER BY a
/// unique key last (e.g. `.order('id', ascending: true)`), or two pages can
/// overlap or skip rows. Errors propagate.
Future<List<Map<String, dynamic>>> readAllRows(
    PostgrestTransformBuilder<PostgrestList> Function() query) async {
  final rows = <Map<String, dynamic>>[];
  for (var from = 0;; from += postgrestMaxRows) {
    final page = await query().range(from, from + postgrestMaxRows - 1);
    rows.addAll(page);
    if (page.length < postgrestMaxRows) return rows;
  }
}
