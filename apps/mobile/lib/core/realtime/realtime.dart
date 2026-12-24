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

/// Re-runs the calling provider when `table` changes: on every tick, on an
/// error, and when the ticker is rebuilt (a new member's own-row ticker, or an
/// invalidated one) — but NOT on the ticker's own first answer.
///
/// That first answer (the initial 0) arrives a microtask after the reader has
/// built and sent its read. Watched bare, the 0 rebuilt the reader and every
/// cold open read everything twice. Selecting the number instead (Mission 16)
/// cannot tell a rebuilt ticker's 0 from the first one, so an own-row ticker
/// restarting at 0, or a ticker invalidated to force a refresh, would not
/// re-read.
///
/// This tells them apart by WHEN the ticker (re)started: a 0 that ends a
/// loading state the ticker was already in when this build began listening is
/// the initial tick of a subscription this build's read already follows, so it
/// is skipped. That covers a cold open (the ticker is created by this listen)
/// and an account switch (Mission 18, review F1): the reader watches the member
/// and rebuilds, and its own-row ticker, rebuilt for the same member change,
/// is flushed by this listen and is loading again (still holding the previous
/// member's count) — its 0 is not a change, and re-reading on it read the new
/// member's rows twice. A ticker that restarts AFTER the reader built (it was
/// invalidated to force a refresh, or it follows a member this reader does
/// not watch) was answering when this build listened, so its 0 re-reads. A
/// first answer that is already a change (a number past 0) or an error
/// re-reads, as watching did.
///
/// Riverpod notifies a StreamProvider's listeners on every answer (equal
/// numbers included) and on entering or leaving loading, so no change is
/// compared away. `ref.listen` flushes the ticker first (riverpod 2.6.1
/// `ProviderBase.addListener`), so a ticker made stale by the same change as
/// the reader is already rebuilt when [ProviderSubscription.read] is called.
/// Call it inside a provider's build, like `ref.watch`.
void watchTableChanges(Ref<Object?> ref, String table) {
  var startedBeforeThisRead = false;
  final sub = ref.listen<AsyncValue<int>>(tableTickerProvider(table),
      (previous, next) {
    if (next.isLoading) return; // wait for the answer
    final initial = startedBeforeThisRead;
    startedBeforeThisRead = false; // only its first answer
    // The initial tick: the reader is already reading.
    if (initial && next.hasValue && next.value == 0) return;
    ref.invalidateSelf();
  });
  startedBeforeThisRead = sub.read().isLoading;
}
