import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../features/auth/domain/auth_provider.dart' show currentUserProvider;

/// R3-13 · tables whose every live reader in the app shows ONLY the signed-in
/// member's own rows, and the column that says whose a row is. Their tickers
/// follow INSERT/UPDATE of the member's rows only (`column=eq.<uid>`), instead
/// of asking the realtime server to evaluate every change to the whole table
/// against this subscriber and re-reading on any visible row's change.
///
/// Only tables where that is true for EVERY reader belong here: one key, one
/// subscription. `workout_sessions`, `daily_scores`, `user_scores` and
/// `coach_client_relationships` are also read for other members' rows (the
/// coach dashboard, leaderboards, the coach's clients) and stay whole-table.
/// - `workout_set_logs`: programSessionStatusProvider (own in-progress sets).
/// - `score_events`: recentScoreEventsProvider (own events).
const Map<String, String> kOwnRowTickers = {
  'workout_set_logs': 'user_id',
  'score_events': 'user_id',
};

/// Emits an incrementing tick whenever `table` changes anywhere (INSERT/UPDATE/
/// DELETE). Watch this inside a FutureProvider to make it re-fetch live — no
/// manual refresh. The table must be in the Supabase realtime publication.
///
/// For a [kOwnRowTickers] table it ticks on the signed-in member's INSERTs and
/// UPDATEs only, and follows the member (a new subscription per account).
/// DELETE stays whole-table there: realtime does not filter delete events (the
/// old row carries only its key), so a filter would drop the member's own.
final tableTickerProvider = StreamProvider.family<int, String>((ref, table) {
  final db = Supabase.instance.client;
  final ownColumn = kOwnRowTickers[table];
  final owner = ownColumn == null
      ? null
      : ref.watch(currentUserProvider.select((u) => u?.id));
  final controller = StreamController<int>();
  var n = 0;
  controller.add(0); // initial tick so the watcher fetches immediately
  void tick(_) {
    if (!controller.isClosed) controller.add(++n);
  }

  final channel = db.channel('rt-$table-${DateTime.now().microsecondsSinceEpoch}');
  if (ownColumn == null) {
    channel.onPostgresChanges(
      event: PostgresChangeEvent.all,
      schema: 'public',
      table: table,
      callback: tick,
    );
  } else if (owner != null) {
    final mine = PostgresChangeFilter(
      type: PostgresChangeFilterType.eq,
      column: ownColumn,
      value: owner,
    );
    channel
      ..onPostgresChanges(
        event: PostgresChangeEvent.insert,
        schema: 'public',
        table: table,
        filter: mine,
        callback: tick,
      )
      ..onPostgresChanges(
        event: PostgresChangeEvent.update,
        schema: 'public',
        table: table,
        filter: mine,
        callback: tick,
      )
      ..onPostgresChanges(
        event: PostgresChangeEvent.delete,
        schema: 'public',
        table: table,
        callback: tick,
      );
  }
  // Nobody signed in on an own-row table: nothing of theirs to follow.
  if (ownColumn == null || owner != null) channel.subscribe();

  ref.onDispose(() {
    db.removeChannel(channel);
    controller.close();
  });

  return controller.stream;
});
