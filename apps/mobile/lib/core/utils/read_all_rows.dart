import 'dart:convert';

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
/// overlap or skip rows. Errors propagate. A server that answers the next
/// page with the same full page again fails the read with a [StateError]
/// when the rows carry their `id` (see [_samePage]) rather than being read
/// forever. [beforeNextPage], as for [readFirstPerKey], runs before each page
/// after the first and may throw to stop the read (M24 · M22-C08-F6).
///
/// M25 · FIX4 · M25-DI-03: pages are read by offset, so a row inserted ahead
/// of the read between two of its pages moves every later row down one, and
/// the last row of one page came back as the first of the next: counted
/// twice in a total, a streak or a list. A row whose `id` was already read is
/// skipped (the first one read is kept, in its place). A read that does not
/// select `id` is returned as it comes, as before: equal rows can be
/// different rows (two sets of 20 kg x 10).
Future<List<Map<String, dynamic>>> readAllRows(
    PostgrestTransformBuilder<PostgrestList> Function() query,
    {void Function()? beforeNextPage}) async {
  final rows = <Map<String, dynamic>>[];
  final seen = <Object>{};
  String? previous;
  for (var from = 0;; from += postgrestMaxRows) {
    if (from > 0) beforeNextPage?.call();
    final page = await query().range(from, from + postgrestMaxRows - 1);
    if (page.length < postgrestMaxRows) return rows..addAll(_unread(page, seen));
    previous = _samePage(previous, page, from);
    rows.addAll(_unread(page, seen));
  }
}

/// The rows of [page] whose `id` is not in [seen] (adding theirs); a row with
/// no `id` is always kept.
Iterable<Map<String, dynamic>> _unread(PostgrestList page, Set<Object> seen) =>
    page.where((row) {
      final id = row['id'];
      return id == null || seen.add(id);
    });

/// The `id`s at the ends of a full [page], checked against the [previous]
/// full page's.
///
/// Ordered by a unique key, the next page of a correct server starts and ends
/// with other rows. If a page begins and ends with the same `id`s as the one
/// before it, the server is not honouring the requested range (a proxy or
/// cache dropping `offset`, for instance), and every later page would be the
/// same again: the read would never end and would grow without bound. Throws
/// a [StateError] for that; otherwise returns this page's ends for the next
/// comparison. (A correct server can also do it in one case: exactly a page of
/// rows inserted ahead of the read between two of its requests. That read
/// would have returned a page twice; it fails instead.)
///
/// Only the `id` is compared, and only when the read selects it: two
/// different rows can be identical in the columns a read selects (two sets of
/// 20 kg x 10), so whole rows would stop correct reads. A read that does not
/// select its `id` is not checked (M23 review C08H P1-1).
String? _samePage(String? previous, PostgrestList page, int from) {
  final first = page.first['id'];
  final last = page.last['id'];
  if (first == null || last == null) return null;
  final ends = jsonEncode([first, last]);
  if (ends == previous) {
    throw StateError(
        'paged read did not advance: the page at offset $from repeats the one '
        'before it');
  }
  return ends;
}

/// The first row [query] returns for each key in [wanted], read
/// [postgrestMaxRows] at a time (M22 · C-08).
///
/// For "each client's newest X" read across many clients in one request:
/// one busy client's newer rows could fill the whole `max_rows` answer and the
/// quietest client's newest row, the one that matters most, was never
/// returned. This pages until every wanted key has been seen or a page comes
/// back short, so it reads no more than the whole match and usually far less.
///
/// [query] builds a fresh request each time, in the order that makes the
/// first row per key the one wanted (e.g. newest first), and must ORDER BY a
/// unique key last, as for [readAllRows]. [keyOf] gives a row's key, or null
/// for a row that counts for no key. Errors propagate: a failed page fails the
/// read rather than answering from the pages before it. [beforeNextPage] runs
/// before each page after the first and may throw to stop the read (e.g. the
/// account that started it has signed out). A repeated full page fails the
/// read with a [StateError], as for [readAllRows].
Future<Map<String, Map<String, dynamic>>> readFirstPerKey(
  PostgrestTransformBuilder<PostgrestList> Function() query, {
  required String? Function(Map<String, dynamic> row) keyOf,
  required Set<String> wanted,
  void Function()? beforeNextPage,
}) async {
  final first = <String, Map<String, dynamic>>{};
  if (wanted.isEmpty) return first;
  String? previous;
  for (var from = 0;; from += postgrestMaxRows) {
    if (from > 0) beforeNextPage?.call();
    final page = await query().range(from, from + postgrestMaxRows - 1);
    if (page.length == postgrestMaxRows) {
      previous = _samePage(previous, page, from);
    }
    for (final row in page) {
      final key = keyOf(row);
      if (key != null && wanted.contains(key)) first.putIfAbsent(key, () => row);
    }
    if (page.length < postgrestMaxRows || first.length == wanted.length) {
      return first;
    }
  }
}
