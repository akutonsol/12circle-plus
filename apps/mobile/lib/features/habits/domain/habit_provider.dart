import 'dart:async' show Completer, unawaited;
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/finite_number.dart';
import '../../auth/domain/auth_provider.dart';
import '../data/habit_service.dart';
import '../data/models/habit_model.dart';
import '../data/habit_reminder_service.dart';
import '../../coach/data/coach_program_service.dart';
import '../../coach/data/score_service.dart';
import '../../scoring/data/score_engine.dart';

final habitServiceProvider = Provider<HabitService>((ref) => HabitService());

// ── Live habits from Supabase (coach-assigned or default) ─────────────────────
final liveHabitsProvider = FutureProvider<List<Habit>>((ref) async {
  ref.watch(currentUserProvider.select((u) => u?.id));
  final svc = CoachProgramService();
  final results = await Future.wait([
    svc.getMyHabits(),
    svc.getTodayHabitLogs(),
    svc.getHabitHistory(),
  ]);
  final raw     = results[0] as List<Map<String, dynamic>>;
  final logs    = results[1] as List<Map<String, dynamic>>;
  final history = results[2] as Map<String, ({Set<String> days, int streak})>;
  final logMap  = {for (final l in logs) l['habit_id'] as String: l};

  // No habits is no habits. This returned `getDefaultHabits()` — eight sample
  // habits with invented streaks (7, 4, 12…), "Supplements" already done today
  // and ids '1'–'8' that are not rows — so a client with none was shown a week
  // of progress they never made, the Habits screen's "No habits yet" state could
  // never appear, and reminders were scheduled for habits that do not exist.
  if (raw.isEmpty) return const [];

  return raw.map((h) {
    final id = h['id'] as String;
    final log = logMap[id];
    // M22 · X-01: NaN/±Infinity (sent as strings) read as no value.
    final target = finiteNumberOrNull(
            h['target_value'], 'client_habits.target_value $id') ??
        1;
    final currentVal =
        finiteNumberOrNull(log?['value'], 'habit_logs.value $id') ?? 0;
    final streak = history[id]?.streak ?? 0;
    return Habit(
      id: id,
      name: h['name'] as String,
      emoji: h['emoji'] as String? ?? '⭐',
      category: _parseCategory(h['category'] as String?),
      targetValue: target.toInt(),
      unit: h['unit'] as String? ?? 'times',
      currentStreak: streak,
      longestStreak: streak,
      completedDates: _days(history[id]?.days),
      isCompletedToday: log?['completed'] == true,
      currentValue: currentVal.toInt(),
      reminderTime: h['reminder_time'] as String?,
    );
  }).toList();
});

HabitCategory _parseCategory(String? s) => switch (s) {
  'fitness' => HabitCategory.fitness,
  'nutrition' => HabitCategory.nutrition,
  'sleep' => HabitCategory.sleep,
  'mindfulness' => HabitCategory.mindfulness,
  'recovery' => HabitCategory.health,
  _ => HabitCategory.health,
};

/// M19 · WN-1: the completed days (`yyyy-mm-dd`) as local dates, for the
/// row's "N of 7 this week". It was always empty: every row said 0 of 7.
List<DateTime> _days(Set<String>? days) => [
      for (final d in days ?? const <String>{})
        if (DateTime.tryParse(d) case final t?) DateTime(t.year, t.month, t.day),
    ];

/// Today added to, or taken from, [dates] as "done today" now is [done].
List<DateTime> _withToday(List<DateTime> dates, bool done) {
  final n = DateTime.now();
  final today = DateTime(n.year, n.month, n.day);
  final others = [
    for (final d in dates)
      if (DateTime(d.year, d.month, d.day) != today) d,
  ];
  return done ? [...others, today] : others;
}

/// The habit to log is not in this member's list (deactivated meanwhile, say):
/// trying again cannot help, looking at the list again can (P0-FL-59e).
class HabitNotListed implements Exception {
  const HabitNotListed();
  @override
  String toString() => "habit log: not one of this member's habits";
}

/// A habit's value writes (M23 · D-13): [saved] is the habit as it last
/// saved (as it was before the first, until one has); [next] is the newest
/// value waiting to be sent, with the list it showed.
class _ValueWrites {
  _ValueWrites(this.saved, this.last);
  Habit saved;

  /// M27 · B7 · REVIEW_B4c F2: the habit as the member's queue of this list
  /// last saved it (shared with the ticks of the same run), what a failed
  /// newest value is put back to.
  final _LastSaved last;
  ({int value, List<Habit> shown, Completer<bool> said})? next;

  /// M32 · LC-4: "done" before this run's first save, for COUNTING only
  /// (the crossing test in [LiveHabitNotifier._writeValues]): set when the run
  /// was seeded from a drawn read row that this list's confirmed save is newer
  /// than ([LiveHabitNotifier._asSavedOne]); null otherwise, and once a step
  /// has saved. Never shown and never put back ([last] is unchanged).
  bool? countBasis;

  /// M27 · B4b: false once a newer write of the habit is queued after this
  /// series (a tick, or another list's value). A value set later is not added
  /// here: it goes after that one, in a series of its own.
  bool open = true;

  /// M27 · B4b · REVIEW_B4 F1: another list of the member (`habits_assigned`,
  /// or A -> B -> A) has a newer write of the habit. The value waiting here is
  /// older, so it is not sent: replaced before it was sent (D-13).
  void supersede() {
    next?.said.complete(true);
    next = null;
    open = false;
  }
}

/// M27 · B7 · REVIEW_B4c F2: a habit as one list's run of writes last saved
/// it (as it was drawn before the run's first write, until one has saved).
class _LastSaved {
  _LastSaved(this.habit);
  Habit habit;
}

/// M27 · B4b: one write of a habit (a value series, or a tick when [values] is
/// null) and when it is over.
class _HabitWrite {
  _HabitWrite(this.by, this.values, this.done, this.saved);
  final LiveHabitNotifier by;

  /// M28 · B9-F1 (REVIEW_B9): the order writes were made in, which is the
  /// order they are queued in (each is queued as soon as it is made): a
  /// larger number is a newer write. Never reused.
  final int serial = ++_made;
  static int _made = 0;
  final _ValueWrites? values;

  /// M27 · B7 · REVIEW_B4c F2: what this list's run of writes of the habit
  /// last saved, shared by each write of the run.
  final _LastSaved saved;

  /// M27 · B4c · REVIEW_B4b F6: given when the write is made, before it is
  /// queued, so nothing can read it unset.
  final Future<void> done;

  /// M27 · B4c · REVIEW_B4b F1: the member's write of the habit queued just
  /// before this one; null once this one is over.
  _HabitWrite? prev;

  /// M27 · B4c · REVIEW_B4b F1: another of the member's lists has queued a
  /// newer write of the habit after this one (or after a later write of this
  /// one's list). A tick still waiting is then not sent: replaced before it
  /// was sent (M23 · D-13), as a waiting value is ([_ValueWrites.supersede]).
  bool superseded = false;

  /// M27 · B4c · REVIEW_B4b F2: a newer write of the habit is queued after
  /// this one: if this one fails, what that one saves is what is said.
  bool followed = false;

  /// M27 · B9 · REVIEW_B7 F1: the day's habits_points were counted while
  /// this write was out or waiting, from a list that may draw it as if it
  /// had saved ([after]: that count; [saved]: the habit as the write
  /// counted had saved it). If this write is the newest and fails, the day
  /// is counted again from what last saved.
  ///
  /// M28 · B9-F1b: [by]: the write that saved [saved]. M31 · WS-C
  /// (OD-M28-03): its confirmation number ([_confirmations]), not its
  /// [serial]. M31 · B9F1-R7: a count of another habit sets it too.
  ({Future<void> after, Habit saved, int by})? recount;
}

/// M27 · B4b · REVIEW_B4 F1 (M26 D-05, D-06): each member's newest write of
/// each habit, by (member, habit id), from whichever of their lists sent it,
/// kept across a `habits_assigned` replacement AND across account generations
/// (A -> B -> A). A newer write of the habit, from another list, means the
/// value waiting on the older one is not sent (M23 · D-13: the newest last).
/// In one generation the newer write also waits for the older one's. Across
/// generations it does not: a request already out cannot be stopped
/// (AccountScope), and FIXR4 pins the new list's write going out at once
/// (m26_fixr4_habit_reread_in_place_test). By member: B's writes never touch
/// A's. An entry goes when its write is over, unless a newer one has taken
/// its place.
final _memberHabitWrites = <(String?, String), _HabitWrite>{};

/// M28 · B9-F1 (REVIEW_B9): one member's habit's recounts that wait for the
/// count they follow ([LiveHabitNotifier._recount]). [counted]: the newest
/// write ([_HabitWrite.serial]) that has counted the day since the first of
/// them began to wait; a recount that is sent counts as its own write. A
/// recount of an older write is then not sent: that count was taken from a
/// list that holds what last saved after the failure, and is newer. Only a
/// count does this: a newer write that fails, saves without a count, or is
/// still out leaves the recount to be sent. Kept only while one waits.
class _Recounts {
  int waiting = 0;
  int counted = 0;
}

/// M32 · LC-2 (CH-1): the day's count owed by saves confirmed while their
/// list drew nothing (loading, or a failed read), paid once from the next
/// read that draws ([LiveHabitNotifier._payOwed]). Several owed saves are one
/// count: `addHabitPoints` SETS the day. [done]: one of them made its habit
/// done (the `habits_all` rule). [saves]: each habit as its owed save
/// confirmed it, with its confirmation number ([_confirmations]): confirmed
/// states only. [paid]: completed when the count is answered, or dropped.
/// No recount waits on it (QA r1 F2): a write's mark goes after the counts
/// it was marked by, never after an owed one.
class _OwedCount {
  final paid = Completer<void>();
  bool done = false;
  final saves = <String, ({int by, Habit habit})>{};
}

/// M28 · B9-F1: [_Recounts] by (member, habit id), shared as
/// [_memberHabitWrites] is (the newer write may be another list's).
final _memberRecounts = <(String?, String), _Recounts>{};

/// M28 · B9-F1b (REVIEW_B9_F1 R1): each member's habit as the save of it
/// confirmed last left it, by (member, habit id), shared as
/// [_memberHabitWrites] is. A recount puts this in place of
/// [_HabitWrite.recount]'s habit when it was confirmed at or after the save
/// the mark holds: a value that saved without a count (it did not cross the
/// target as the list it was set on drew the habit) is what the row holds,
/// not the older state the mark holds. Within one account generation it is
/// kept only while the member has a write of the habit out or waiting, or a
/// recount of it waiting.
///
/// M31 · WS-C (OD-M28-03, OWNER_DECISIONS_M19 §E.6): [by] is the save's
/// confirmation number ([_confirmations]), so the last CONFIRMED save wins,
/// not the last started. Across generations (A→B→A) an older generation's
/// write can be confirmed after a newer list's, and this then holds it (the
/// order answers are processed in on this device; what the server committed
/// last is not known here: WS-C spec C.3). Such a write can also land after the entry was forgotten (the
/// check sees the newest write only) and re-create it; that cannot change a
/// recount: a mark is set only on a live write, at a count (its habit's own
/// save's or, M31 · B9F1-R7, another habit's count or recount), with `by` the
/// confirmation number then, so mark `by` values only increase (M32 · F4: a
/// chained mark keeps the newer one); from then until its recount is over
/// the key always has a write or a recount waiting, so no entry confirmed at
/// or after the mark is forgotten, and any entry forgotten is older than the mark. A re-created entry may stay until
/// the member next writes the habit (memory only). Saves are compared only
/// within one key: another member's never touch this member's.
final _memberSaved = <(String?, String), ({int by, Habit habit})>{};

/// M31 · WS-C (OD-M28-03): successful saves, numbered in the order they are
/// confirmed (processed), across lists, members and generations: a larger
/// number was confirmed later. A failed write takes none. Never reused.
int _confirmations = 0;

// ── Notifier that persists to Supabase ────────────────────────────────────────
class LiveHabitNotifier extends StateNotifier<AsyncValue<List<Habit>>> {
  final CoachProgramService _svc;
  final ScoreService _score;

  LiveHabitNotifier(this._svc, this._score,
      {void Function()? landedAfterReplaced,
      List<Habit>? Function()? memberList,
      Object? generation})
      : _landedAfterReplaced = landedAfterReplaced ?? _noop,
        _memberList = memberList ?? _none,
        _generation = generation,
        _habitWrites = generation == null ? {} : _memberHabitWrites,
        _recounts = generation == null ? {} : _memberRecounts,
        _saved = generation == null ? {} : _memberSaved,
        super(const AsyncValue.loading()) {
    _load();
  }

  /// M27 · B4b: the account generation this list is in (its container), for
  /// the app's lists; they share [_memberHabitWrites]. A notifier made on its
  /// own has none and keeps its writes to itself.
  final Object? _generation;

  /// M27 · B4b: the member's writes of each habit, out or waiting.
  final Map<(String?, String), _HabitWrite> _habitWrites;

  /// M28 · B9-F1: the member's recounts of each habit that wait.
  final Map<(String?, String), _Recounts> _recounts;

  /// M28 · B9-F1b: the member's habits as the save of them confirmed last
  /// left them ([_memberSaved]).
  final Map<(String?, String), ({int by, Habit habit})> _saved;

  /// M28 · B9-F1b: a write's save of [habit] is confirmed now: called only
  /// once the server has answered it as saved. M31 · WS-C (OD-M28-03): it
  /// takes the next confirmation number ([_confirmations]), returned, and is
  /// what last saved, whichever write was started first (it compared the
  /// writes' [_HabitWrite.serial]s: the order they were started in).
  int _savedBy(Habit habit) {
    final by = ++_confirmations;
    _saved[(_owner, habit.id)] = (by: by, habit: habit);
    return by;
  }

  /// M28 · B9-F1b: [key] has no write out or waiting and no recount waiting:
  /// what its writes saved is not needed any more. Within one account
  /// generation: across generations an older write can still be out (it is
  /// not the newest, so not seen here) and land after this (B9F1B-R2; see
  /// [_memberSaved]).
  void _forgetSaved((String?, String) key) {
    if (!_habitWrites.containsKey(key) && !_recounts.containsKey(key)) {
      _saved.remove(key);
    }
  }

  /// M28 · B9-F1: the write numbered [serial] has counted [habitId]'s day: a
  /// waiting recount of an older write is not sent after it.
  void _countedBy(String habitId, int serial) {
    final recounts = _recounts[(_owner, habitId)];
    if (recounts != null && serial > recounts.counted) {
      recounts.counted = serial;
    }
  }

  /// M31 · B9F1-R7: the count [count] drew each habit in [counted] other than
  /// [except] as its list shows it — for one with a write out or waiting, as
  /// if that write had saved. Its newest write is marked: if it fails, the day
  /// is counted again after this count (and after any count already marked),
  /// with the habit as its save confirmed last left it ([_saved]; with none,
  /// as the write's run last saved it), never as drawn. [by]: the confirmation
  /// number at the count. Not a count of that habit ([_countedBy]): it never
  /// stands in for the habit's own waiting recount.
  void _markOthers(
      List<Habit> counted, String except, Future<void> count, int by) {
    for (final h in counted) {
      if (h.id == except) continue;
      final key = (_owner, h.id);
      final newest = _habitWrites[key];
      if (newest == null) continue;
      final prev = newest.recount;
      newest.recount = (
        after: prev == null ? count : _bothAnswered(prev.after, count),
        saved: _saved[key]?.habit ?? newest.saved.habit,
        by: by,
      );
    }
  }

  /// M31 · B9F1-R7: done once [a] and [b] are both answered; never an error.
  static Future<void> _bothAnswered(Future<void> a, Future<void> b) =>
      Future.wait([a, b]).then<void>((_) {}, onError: (Object _) {});

  /// Whether this list waits for [before], the member's write of the habit
  /// queued before its own: only in the same account generation (see
  /// [_memberHabitWrites]).
  bool _waitsFor(_HabitWrite before) =>
      identical(before.by._generation, _generation);

  /// M27 · B4b · REVIEW_B4 F8: the member's habit list as their account
  /// generation shows it now, once this one is replaced; null when there is
  /// none.
  final List<Habit>? Function() _memberList;

  static List<Habit>? _none() => null;

  /// Queues [write] as the member's newest write of [habitId]; the one it
  /// goes after, if any. A value series it goes after takes no more values
  /// (they would be sent before [write]). It leaves the queue when it is over.
  _HabitWrite? _queue(String habitId, _HabitWrite write) {
    final key = (_owner, habitId);
    final before = _habitWrites[key];
    before?.values?.open = false;
    before?.followed = true;
    write.recount = before?.recount; // B9 · REVIEW_B7 F1
    write.prev = before;
    _habitWrites[key] = write;
    return before;
  }

  /// M27 · B4c · REVIEW_B4b F1: [before] is another list's write of the habit,
  /// older than the one queued now; so is each write its list queued before
  /// it (back to one of another list, or one that is over). None of them that
  /// is still waiting is sent: not a value (its series takes no more), not a
  /// tick (it looks after its wait).
  static void _supersede(_HabitWrite before) {
    for (_HabitWrite? w = before;
        w != null && identical(w.by, before.by);
        w = w.prev) {
      w.superseded = true;
      w.values?.supersede();
    }
  }

  /// M27 · B7 · REVIEW_B4c F2: what this list's writes of [habitId] still out
  /// or waiting last saved; with none, [drawn] (the habit as drawn now, which
  /// is what last saved: a failure put it back). Asked before [_queue].
  _LastSaved _lastSaved(String habitId, Habit drawn) {
    final before = _habitWrites[(_owner, habitId)];
    return before != null && identical(before.by, this)
        ? before.saved
        : _LastSaved(drawn);
  }

  void _dequeueWhenDone(String habitId, _HabitWrite write) {
    unawaited(write.done.catchError((_) {}).whenComplete(() {
      final key = (_owner, habitId);
      if (identical(_habitWrites[key], write)) {
        _habitWrites.remove(key);
        _forgetSaved(key); // M28 · B9-F1b
      }
      write.prev = null; // B4c: what is over is not walked back to
    }));
  }

  /// M26 · FOLLOW3 · REVIEW_FOLLOW1 F3: a write answered after this notifier
  /// was replaced (A -> B -> A). The one that replaced it may have read before
  /// the write landed. Also after a failure: the row may be stored all the
  /// same, its answer lost.
  final void Function() _landedAfterReplaced;

  static void _noop() {}

  void _rereadIfReplaced() {
    if (!mounted) _landedAfterReplaced();
  }

  /// P0-FL-59e · whose habits these are: the member signed in when this was
  /// made (a new one is made for each member).
  final String? _owner = _signedIn;

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  /// False (recorded) once someone else is signed in: the habits here are not
  /// theirs, so neither is a log, nor points counted from them. Nothing of
  /// them stays up either. A refusal answers `true` to the caller: it is
  /// another member's tick, and there is nothing to tell the one signed in.
  bool _isOwner(String what) {
    if (_signedIn == _owner) return true;
    reportError('LiveHabitNotifier.identity',
        StateError('$what: the signed-in account changed'));
    if (mounted) state = const AsyncValue.loading();
    return false;
  }

  /// Reads started, and the newest one shown: an older answer never replaces
  /// a newer one.
  int _reads = 0;
  int _shownRead = 0;

  /// Writes begun; a read asked before the newest one may not hold it.
  int _writesStarted = 0;
  int _ticksOut = 0;
  bool _readWaiting = false;

  bool get _writing => _ticksOut > 0 || _valueWrites.isNotEmpty;

  /// M32 · LC-3: the confirmation number ([_confirmations]) of this list's
  /// newest confirmed save; 0 with none. Read only by [_read]'s re-read
  /// check; never a mark, a recount or a count.
  int _confirmedHere = 0;

  /// M32 · LC-4: a draw that is not in place (`reload()`) can show a habit
  /// as the server had it BEFORE a write of this list that then saves; a
  /// count taken from that drawn row set the day from a state the server no
  /// longer had. Each habit's newest save confirmed by THIS list (`by`: its
  /// confirmation number, [_confirmations]; `habit`: the confirmed state) that
  /// the drawn read may not hold: written only right after [_savedBy], so
  /// only for a write the server answered as saved; a higher `by` wins. Kept
  /// past [_forgetSaved] (a save whose write is over is still newer than the
  /// draw). Dropped at a draw asked after it. Only this list's saves: another
  /// list's or account generation's are not taken (WS-C spec C.5 #1).
  final _savedSinceDraw = <String, ({int by, Habit habit})>{};

  /// M32 · LC-4: the confirmation number when the read now drawn was asked,
  /// and each habit exactly as that read drew it (the same object): a row
  /// changed here since (an optimistic write, a B7 restore) is not one.
  int _shownAsked = 0;
  var _readRow = const <String, Habit>{};

  /// M32 · LC-4: [habit]'s save, number [by], is confirmed (after [_savedBy]).
  void _savedHere(Habit habit, int by) {
    final had = _savedSinceDraw[habit.id];
    if (had == null || had.by < by) {
      _savedSinceDraw[habit.id] = (by: by, habit: habit);
    }
  }

  /// M32 · LC-4: [h] for counting: the state this list's confirmed save left
  /// it in, when [h] is still the row the read drew and that save was
  /// confirmed after the read was asked; otherwise [h] itself (a row changed
  /// here since the draw keeps its state; nothing unsaved is ever put in).
  Habit _asSavedOne(Habit h) {
    final saved = _savedSinceDraw[h.id];
    return saved != null &&
            saved.by > _shownAsked &&
            identical(h, _readRow[h.id])
        ? saved.habit
        : h;
  }

  /// M32 · LC-4: [list] for counting ([_asSavedOne]); never drawn.
  List<Habit> _asSaved(List<Habit> list) =>
      [for (final h in list) _asSavedOne(h)];

  Future<void> _load() async {
    state = const AsyncValue.loading();
    await _read(inPlace: false);
  }

  /// M26 · FIXR4 · REVIEW_FOLLOW3 F1: a write this list did not send has been
  /// answered (the replaced notifier's), or an add whose answer was lost. Read
  /// again IN PLACE: replacing this notifier let a second one write the same
  /// habit while this one's write was out (M23 · D-13). Waits for this one's
  /// writes; a read that fails keeps the list drawn (F2).
  Future<void> rereadInPlace() async {
    if (!mounted) return;
    if (_writing) {
      _readWaiting = true;
      return;
    }
    await _read(inPlace: true);
  }

  /// This notifier's last write has been answered: the read that waited.
  void _writeAnswered() {
    if (!_readWaiting || _writing || !mounted) return;
    _readWaiting = false;
    unawaited(_read(inPlace: true));
  }

  Future<void> _read({required bool inPlace}) async {
    // These reads ask as whoever is signed in. Not this list's member any
    // more, the answer is not for it (its replacement loads its own).
    if (_signedIn != _owner) return;
    final read = ++_reads;
    final writes = _writesStarted;
    // M32 · LC-2: saves confirmed after this are not known to be in its answer.
    final asked = _confirmations;
    try {
      final results = await Future.wait([
        _svc.getMyHabits(),
        _svc.getTodayHabitLogs(),
        _svc.getHabitHistory(),
      ]);
      final raw     = results[0] as List<Map<String, dynamic>>;
      final logs    = results[1] as List<Map<String, dynamic>>;
      final history =
          results[2] as Map<String, ({Set<String> days, int streak})>;
      final logMap  = {for (final l in logs) l['habit_id'] as String: l};

      List<Habit> habits;
      if (raw.isEmpty) {
        // None assigned or added: the screen says so (see liveHabitsProvider).
        habits = const [];
      } else {
        habits = raw.map((h) {
          final id = h['id'] as String;
          final log = logMap[id];
          // M22 · X-01: NaN/±Infinity (sent as strings) read as no value.
          final target = finiteNumberOrNull(
                  h['target_value'], 'client_habits.target_value $id') ??
              1;
          final currentVal =
              finiteNumberOrNull(log?['value'], 'habit_logs.value $id') ?? 0;
          final streak = history[id]?.streak ?? 0;
          return Habit(
            id: id,
            name: h['name'] as String,
            emoji: h['emoji'] as String? ?? '⭐',
            category: _parseCategory(h['category'] as String?),
            targetValue: target.toInt(),
            unit: h['unit'] as String? ?? 'times',
            currentStreak: streak,
            longestStreak: streak,
            completedDates: _days(history[id]?.days),
            isCompletedToday: log?['completed'] == true,
            currentValue: currentVal.toInt(),
            reminderTime: h['reminder_time'] as String?,
          );
        }).toList();
      }
      // Replaced mid-load (`habits_assigned`, or another account signing in):
      // the replaced one must not write its stale answer, or schedule reminders.
      if (!mounted || _signedIn != _owner) return;
      if (read < _shownRead) return;
      // A tick or value set since this was asked: not over it.
      if (inPlace && writes != _writesStarted) {
        await rereadInPlace();
        return;
      }
      _shownRead = read;
      // M32 · LC-4: what this draw shows, and which saves it may not hold.
      _shownAsked = asked;
      _readRow = {for (final h in habits) h.id: h};
      _savedSinceDraw.removeWhere((_, saved) => saved.by <= asked);
      state = AsyncValue.data(habits);
      // Schedule device notifications for all habits that have a reminder time
      HabitReminderService().scheduleHabitReminders(habits);
      // M32 · LC-2: a count owed while nothing was drawn is paid from this.
      final owed = _owed;
      if (owed != null) {
        _owed = null;
        unawaited(_payOwed(owed, habits, asked));
      }
      // M32 · LC-3: a read that is not in place (`reload()`, the first load)
      // had no in-flight guard: its answer may predate a write of this list
      // (its GETs reached the server before the write committed), and nothing
      // read habit_logs again, so a SAVED habit stayed drawn stale. It has
      // drawn (above: thrown away instead, the spinner would stay up for as
      // long as a write is out, which has no timeout: WS-C spec C.5 #2); it
      // now reads again in place if a save of this list was confirmed after
      // it was asked, a write was started since, or one of this list's writes
      // is still out. [rereadInPlace] waits for those writes and repeats
      // while new ones start; only server answers are drawn. It counts and
      // pays nothing ([_owed] was paid above, from this draw).
      // Only THIS list's writes: another list's or account generation's write
      // is not waited for (C.5 #1, undecided); a replaced list's write that
      // lands re-reads through [_landedAfterReplaced] (FIXR4), as before.
      // `writes != _writesStarted` CAN be reached here (M32 LC-3 security r1
      // F3): an in-place read asked before `reload()` (from [_writeAnswered],
      // FIXR4 or this re-read) has a lower read number; if it answers first
      // it draws while the reload is still out, the member can start a write
      // on that list, and then the reload draws. It is the only reason to
      // re-read when that write was refused before the reload drew (no
      // confirmation, nothing still out): the refused row may be stored all
      // the same (C.5 #4). Test K in m32_lc3_reload_draws_stale_test.dart.
      if (!inPlace &&
          (_confirmedHere > asked || writes != _writesStarted || _writing)) {
        unawaited(rereadInPlace());
      }
    } catch (e, st) {
      if (!mounted || read < _shownRead) return;
      if (inPlace && state.hasValue) {
        reportError('LiveHabitNotifier.reread', e, st);
        return;
      }
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> reload() => _load();

  final _failures = <String, Object>{};

  /// Why [habitId]'s last write was not saved, for the next step said to the
  /// member (the connection only when it IS the connection).
  Object? failureOf(String habitId) => _failures[habitId];

  /// The habit to log, or null (recorded) when this member has no such habit:
  /// another member's card that is still up, or one deactivated meanwhile.
  Habit? _mine(String habitId) {
    for (final h in state.valueOrNull ?? const <Habit>[]) {
      if (h.id == habitId) return h;
    }
    const error = HabitNotListed();
    reportError('LiveHabitNotifier.unknownHabit', error);
    _failures[habitId] = error;
    return null;
  }

  /// Puts back [original] — only that habit, so a toggle that failed does not
  /// undo another one that saved meanwhile.
  void _restore(Habit original) {
    if (!mounted) return;
    final now = state.valueOrNull;
    if (now == null) return;
    state = AsyncValue.data(
        [for (final h in now) h.id == original.id ? original : h]);
  }

  /// Ticks or unticks a habit and says whether it was saved (EC-12).
  ///
  /// The tick shows at once, as before. It ended `catch (_) {}`: a write that
  /// failed stayed ticked on screen with nothing said, the next load reverted
  /// it, and the score had already been awarded from the unsaved state. Now a
  /// failed write puts the habit back and returns false for the screen to say
  /// so, and points are awarded only for a tick that was saved.
  Future<bool> toggleComplete(String habitId) async {
    if (!_isOwner('habit log')) return true; // nothing was sent, or is said
    final habit = _mine(habitId);
    if (habit == null) return false; // nothing was sent
    final habits = state.valueOrNull ?? [];
    final newCompleted = !habit.isCompletedToday;

    // Optimistic update
    final ticked = habits.map((h) {
      if (h.id != habitId) return h;
      return h.copyWith(
        isCompletedToday: newCompleted,
        currentValue: newCompleted ? h.targetValue : 0,
        completedDates: _withToday(h.completedDates, newCompleted));
    }).toList();
    state = AsyncValue.data(ticked);

    _writesStarted++;
    _ticksOut++;
    // M27 · B4b · REVIEW_B4 F8: one write of a habit at a time, the newest
    // last (M23 · D-13), ticks too: after the member's values and ticks of
    // this habit that are out or waiting, from any of their lists in this
    // account generation; a value waiting on another of their lists is not
    // sent (as for a value, below). A value set after this tick goes after it.
    final sent = Completer<void>();
    final write =
        _HabitWrite(this, null, sent.future, _lastSaved(habitId, habit));
    final before = _queue(habitId, write);
    _dequeueWhenDone(habitId, write);
    if (before != null && !identical(before.by, this)) {
      _supersede(before);
    }
    // M31 · WS-C (OD-M28-03): this tick's confirmation number, once saved.
    late final int confirmed;
    try {
      if (before != null && _waitsFor(before)) {
        try {
          await before.done;
        } catch (_) {}
        // Sent only while it is still this member's.
        if (!_isOwner('habit log')) return true; // nothing was sent, or is said
        // M27 · B4c · REVIEW_B4b F1: another of the member's lists has a newer
        // write of the habit (A -> B -> A, or `habits_assigned`): replaced
        // before it was sent (D-13); nothing is sent, or said.
        if (write.superseded) return true;
      }
      await _svc.logHabit(habitId, completed: newCompleted, value: newCompleted ? habit.targetValue.toDouble() : 0);
      write.saved.habit = ticked.firstWhere((h) => h.id == habitId);
      confirmed = _savedBy(write.saved.habit); // M28 · B9-F1b, M31 · WS-C
      _savedHere(write.saved.habit, confirmed); // M32 · LC-4
      _confirmedHere = confirmed; // M32 · LC-3
    } catch (e, st) {
      reportError('LiveHabitNotifier.toggleComplete', e, st);
      _failures[habitId] = e;
      // Not the signed-in member's tick: nothing to say to them about it.
      if (!_isOwner('habit log')) return true;
      // M27 · B4c · REVIEW_B4b F2: a newer write of the habit follows (a
      // double tap): what it saves is what is said (M23 · D-13), so this one
      // does not put the habit back over it.
      if (write.followed) return true;
      // M27 · B7 · REVIEW_B4c F2: put back to what the queue last saved, not
      // to the screen before this tap (it may show an older tap that failed).
      _restore(write.saved.habit);
      _recount(write, ticked, 'LiveHabitNotifier.toggleComplete');
      return false;
    } finally {
      _ticksOut--;
      sent.complete();
      _writeAnswered();
      _rereadIfReplaced();
    }
    await _scoreSaved(habit, newCompleted, ticked, 'LiveHabitNotifier.toggleComplete',
        followed: write.followed, by: write.serial, confirmed: confirmed);
    return true;
  }

  /// What a saved change of "done today" earns, for the tick and for a
  /// counted value alike (M18 · CH-1: `updateValue` wrote the same
  /// `completed: true` and awarded nothing).
  ///
  /// [shown] is the list as the change left it on screen.
  ///
  /// M27 · B7 · REVIEW_B4c F1: [followed]: a newer write of the habit is queued
  /// after the one that landed; what it saves decides (M23 · D-13).
  ///
  /// M28 · B9-F1: [by]: the [_HabitWrite.serial] of the write that saved
  /// (the order writes were started in, for the B9-F1 drop rule).
  ///
  /// M31 · WS-C (OD-M28-03): [confirmed]: that save's confirmation number
  /// ([_savedBy]), which the mark carries.
  Future<void> _scoreSaved(
      Habit habit, bool nowDone, List<Habit> shown, String origin,
      {bool followed = false, required int by, required int confirmed}) async {
    // Saved. Scoring is best-effort and never undoes a saved tick.
    // P0-FL-59e · counted from THIS member's habits, so for this member only:
    // `addHabitPoints` SETS the day's habits_points, and after a switch it set
    // the next member's from these counts.
    if (!_isOwner('habit points')) return;
    try {
      // Replaced meanwhile (`habits_assigned`, or A -> B -> A): M27 · B4b ·
      // REVIEW_B4 F8: the member's list as it is now, with this change (it
      // has landed), so a count the list now drawn has set is not lowered
      // from the replaced one's older list. With no such list: the list that
      // was changed.
      final List<Habit> updated;
      // The day's count (`addHabitPoints` SETS it).
      List<Habit> counted;
      // M32 · LC-4 (security r1 S-1(a) of LC-2, extended): a habit counted
      // from the row the read drew while a write of it is out or waiting may
      // be counted from a state that write is about to change; an award
      // cannot be taken back, so no habits_all from this count. Not the write
      // counted here (still queued now), only another habit's write, or a
      // newer write of this habit that follows it ([followed]). Accepted
      // trade-off, as in [_payOwed]: the award is missed if that write fails.
      var readRowOut = false;
      final now = mounted ? null : _memberList();
      if (mounted) {
        // M32 · LC-4: the list as drawn, with each row the read drew counted
        // as this list's confirmed save newer than that read left it
        // ([_asSaved]): drawn while the write was out, the row predates it.
        final drawn = state.valueOrNull ?? [];
        updated = counted = _asSaved(drawn);
        readRowOut = drawn.any((h) =>
            (h.id != habit.id || followed) &&
            _habitWrites[(_owner, h.id)] != null &&
            identical(h, _readRow[h.id]));
      } else if (now == null) {
        updated = counted = shown;
      } else {
        updated = [
          for (final h in now)
            h.id == habit.id ? h.copyWith(isCompletedToday: nowDone) : h,
        ];
        // M27 · B7 · REVIEW_B4c F1: a newer write of the habit follows (a
        // tick or value the replaced list had waiting was superseded by the
        // member's list now drawn, or is still to come): the list as drawn,
        // which shows the newer one, is counted, as a list still drawn counts
        // itself (above). Forced to this write's "done", the count stayed
        // "done" while the newer write stored "not done".
        counted = followed ? now : updated;
      }
      // M32 · LC-2 (CH-1): nothing is drawn (the list is loading, or its
      // read failed), so there is nothing to count from: the count is owed
      // to the next read that draws ([_payOwed]). Counted from nothing, it
      // set nothing (`addHabitPoints(0, 0)` returns) and the read that then
      // drew the save counted nothing.
      final owed = mounted && !state.hasValue
          ? _owe(habit.id, nowDone, shown.firstWhere((h) => h.id == habit.id),
              confirmed)
          : null;
      final count = owed ??
          _score.addHabitPoints(
              counted.where((h) => h.isCompletedToday).length, counted.length);
      _countedBy(habit.id, by); // M28 · B9-F1
      // M32 · LC-2 (QA r1 F2): a newer write's recount does NOT wait for an
      // owed count. It goes out when that write fails, as before LC-2 (when
      // this count was `addHabitPoints(0, 0)`, answered at once), so it is
      // not lost if the session ends before a read draws. The payment reads
      // fresh data and confirmed saves, whichever of the two lands first.
      // Counts this one was already marked after are still waited for (F4).
      final markAfter = owed == null ? count : Future<void>.value();
      // M27 · B9 · REVIEW_B7 F1: the list counted may draw a newer write of
      // the habit that is out or waiting; if that one fails, it counts again.
      // M32 · F4: after this count AND any count it was already marked by
      // (another habit's, [_markOthers], or one inherited through [_queue]):
      // chained, not replaced; saved and by are this save's (by >= the mark's).
      final newest = _habitWrites[(_owner, habit.id)];
      if (newest != null) {
        final prev = newest.recount;
        newest.recount = (
          after: prev == null ? markAfter : _bothAnswered(prev.after, markAfter),
          saved: shown.firstWhere((h) => h.id == habit.id),
          by: confirmed, // M28 · B9-F1b, M31 · WS-C
        );
      }
      // (Owed: [counted] is empty, nothing drawn, so nothing is marked.)
      _markOthers(counted, habit.id, markAfter, confirmed); // M31 · B9F1-R7
      // An owed count is not waited for: it is paid when a read draws.
      if (owed == null) await count;
      final completed = updated.where((h) => h.isCompletedToday).length;
      // 12 Circle Score (each once-per-day via server dedup).
      if (nowDone) {
        final engine = ScoreEngine(forUid: _owner);
        await engine.habitCompleted(habit.id);
        if (habit.name.toLowerCase().contains('water')) await engine.waterGoalHit();
        if (updated.isNotEmpty &&
            completed >= updated.length &&
            !readRowOut) { // M32 · LC-4
          await engine.allHabitsToday();
        }
      }
    } catch (e, st) {
      reportError('$origin.points', e, st);
    }
  }

  /// M27 · B9 · REVIEW_B7 F1: [write], the newest write of a habit, failed.
  /// If the day was counted while it was out or waiting ([_HabitWrite.recount])
  /// that count may have drawn it as saved (a double tap's second tick, or a
  /// newer list's value), and nothing counts again until the next write
  /// crosses. So, after that count, the day is counted again, by the
  /// existing rule: the list now drawn ([shown] with none), with the habit as
  /// it last saved. `addHabitPoints` SETS the count. With no count taken
  /// meanwhile, nothing (a lone failure is not scored).
  ///
  /// M28 · B9-F1 (REVIEW_B9): not sent once a newer write of the habit (or
  /// the recount of one) has counted the day while this one waited: sent
  /// after that count, the habit as it saved before this failure would
  /// overwrite what saved since ([_Recounts]).
  ///
  /// M28 · B9-F1b (REVIEW_B9_F1 R1): the habit is put in as the save of it
  /// confirmed last left it ([_memberSaved]), when that save was confirmed
  /// at or after the one the mark holds: a value that saved without a count
  /// since. M31 · WS-C (OD-M28-03): by confirmation order, not by the order
  /// the writes were started in; the drop rule above stays on
  /// [_HabitWrite.serial]s.
  void _recount(_HabitWrite write, List<Habit> shown, String origin) {
    final mark = write.recount;
    if (mark == null) return;
    final key = (_owner, mark.saved.id);
    final recounts = _recounts[key] ??= _Recounts();
    recounts.waiting++;
    unawaited(() async {
      try {
        try {
          await mark.after;
        } catch (_) {} // its own failure was recorded where it was counted
        if (!_isOwner('habit points')) return;
        if (recounts.counted > write.serial) return; // M28 · B9-F1
        recounts.counted = write.serial;
        try {
          final list = (mounted ? state.valueOrNull : _memberList()) ?? shown;
          final last = _saved[key]; // M28 · B9-F1b
          final saved =
              last != null && last.by >= mark.by ? last.habit : mark.saved;
          // M32 · LC-4: every other habit as [_asSaved] counts it (a row of
          // another list, or one changed here, is never the read's row, so
          // stays as it is); the recounted habit keeps the WS-C choice.
          final counted = [
            for (final h in list)
              h.id == mark.saved.id ? saved : _asSavedOne(h),
          ];
          final count = _score.addHabitPoints(
              counted.where((h) => h.isCompletedToday).length, counted.length);
          // M31 · B9F1-R7: a recount is a count too.
          _markOthers(counted, mark.saved.id, count, _confirmations);
          await count;
        } catch (e, st) {
          reportError('$origin.points', e, st);
        }
      } finally {
        if (--recounts.waiting == 0 && identical(_recounts[key], recounts)) {
          _recounts.remove(key);
          _forgetSaved(key); // M28 · B9-F1b
        }
      }
    }());
  }

  /// M32 · LC-2: the count owed while nothing is drawn; null when none is.
  _OwedCount? _owed;

  /// M32 · LC-2: [habitId]'s save, confirmed as [saved] (number [by]) while
  /// nothing is drawn, owes the day's count; done when it is paid or dropped.
  Future<void> _owe(String habitId, bool nowDone, Habit saved, int by) {
    final owed = _owed ??= _OwedCount();
    owed.done = owed.done || nowDone;
    final had = owed.saves[habitId];
    if (had == null || had.by < by) owed.saves[habitId] = (by: by, habit: saved);
    return owed.paid.future;
  }

  /// M32 · LC-2: pays [owed] from [drawn], the list a read asked when
  /// [asked] saves had been confirmed has just drawn. Each habit is counted as
  /// drawn, or as the save of it confirmed last left it when that save was
  /// confirmed after the read was asked (it may not be in the answer):
  /// confirmed states only, never one shown before it saved. `habits_all` by
  /// the existing rule: an owed save made its habit done and every habit
  /// counted is done, and none of them has a write out or waiting (below).
  /// The habits counted are marked as a count marks them ([_markOthers]), so
  /// a recount of one of those writes goes after this count. [owed] is done
  /// once the count is answered.
  Future<void> _payOwed(_OwedCount owed, List<Habit> drawn, int asked) async {
    try {
      if (!_isOwner('habit points')) return;
      final counted = [
        for (final h in drawn) _confirmedSince(h, owed.saves[h.id], asked),
      ];
      final completed = counted.where((h) => h.isCompletedToday).length;
      // M32 · LC-2 (security r1 S-1): a habit counted with a write of it out
      // or waiting may be counted from an older confirmed save over a newer
      // write the server has already stored (the overlay cannot tell). Its
      // habits_points are set again when that write answers, but an award
      // cannot be taken back. So no habits_all here while any habit counted
      // has one: that write's own count ([_scoreSaved]) applies the rule
      // when it saves. Trade-off, accepted: the award is missed if that
      // write then fails (or saves a value that does not cross its target,
      // so it does not count), rather than ever given wrongly.
      final writeOut = counted.any((h) => _habitWrites[(_owner, h.id)] != null);
      final count = _score.addHabitPoints(completed, counted.length);
      // No habit is excepted ('' is no habit id): each drawn may have a newer
      // write out or waiting.
      _markOthers(counted, '', count, _confirmations); // M31 · B9F1-R7
      try {
        await count;
      } finally {
        if (!owed.paid.isCompleted) owed.paid.complete();
      }
      if (owed.done &&
          !writeOut &&
          counted.isNotEmpty &&
          completed >= counted.length) {
        await ScoreEngine(forUid: _owner).allHabitsToday();
      }
    } catch (e, st) {
      reportError('LiveHabitNotifier.owedCount.points', e, st);
    } finally {
      if (!owed.paid.isCompleted) owed.paid.complete();
    }
  }

  /// M32 · LC-2: [drawn], or the habit as its save confirmed last (in
  /// [_saved] or [owed]) left it, if that save was confirmed after [asked].
  Habit _confirmedSince(
      Habit drawn, ({int by, Habit habit})? owed, int asked) {
    final saved = _saved[(_owner, drawn.id)];
    final last =
        saved == null || (owed != null && owed.by > saved.by) ? owed : saved;
    return last != null && last.by > asked ? last.habit : drawn;
  }

  @override
  void dispose() {
    // M32 · LC-2: a count still owed is DROPPED here, unpaid. What is lost
    // with it: the day's habits_points SET the owed saves needed (left as
    // the server last had them), the habits_all award they would have made,
    // and the correction of any older write's recount that was dropped
    // (B9-F1) because an owed save counted the day. Before LC-2 none of this
    // was counted either. Recounts of failed writes do not wait on it (they
    // went out when their write failed), so none is lost with it. [paid] is
    // completed only so nothing can be left waiting.
    // OPEN OWNER ITEM (not implemented): whether a count still owed when the
    // session ends is recovered (a server-side recount: B9F1-R3). The
    // session ends here when the app is killed or closed, another account
    // signs in, and also within a session when the list is replaced on
    // `habits_assigned` (security r1 N-2).
    final owed = _owed;
    _owed = null;
    if (owed != null && !owed.paid.isCompleted) owed.paid.complete();
    super.dispose();
  }

  /// Sets a counted habit's value and says whether it was saved; a failed
  /// write puts the habit back (EC-12).
  ///
  /// M23 · D-13: one write at a time per habit, the newest value last. The
  /// slider calls this on every step of a drag, and each step sent its own
  /// upsert of the same row at once: whichever answered last was stored (a
  /// drag to 3 could leave 1), and a step that failed put back the value from
  /// before it over a newer one that saved. Now, while one is in flight, the
  /// newest value waits behind it (replacing any older one not yet sent).
  /// Only the newest value's failure puts the habit back — to what last saved
  /// — and answers false; a value replaced by a newer one answers true (the
  /// newer one's answer is what is said).
  Future<bool> updateValue(String habitId, int value) async {
    if (!_isOwner('habit log')) return true; // nothing was sent, or is said
    final habit = _mine(habitId);
    if (habit == null) return false; // nothing was sent
    final habits = state.valueOrNull ?? [];
    final isCompleted = value >= habit.targetValue;
    final shown = habits.map((h) {
      if (h.id != habitId) return h;
      return h.copyWith(
          currentValue: value,
          isCompletedToday: isCompleted,
          completedDates: _withToday(h.completedDates, isCompleted));
    }).toList();
    state = AsyncValue.data(shown);
    _writesStarted++;
    final step = (value: value, shown: shown, said: Completer<bool>());
    final writing = _valueWrites[habitId];
    if (writing != null && writing.open) {
      writing.next?.said.complete(true); // replaced before it was sent
      writing.next = step;
    } else {
      // M32 · LC-4: with none of this list's writes of the habit out or
      // waiting, the run is seeded from the drawn row ([_lastSaved]); if that
      // is the read's row and this list's confirmed save is newer, the run
      // COUNTS from that save until a step saves ([_ValueWrites.countBasis]).
      // What is shown and what a failure puts back are unchanged.
      final own = _habitWrites[(_owner, habitId)];
      final seededFromDrawn = own == null || !identical(own.by, this);
      final asSaved = _asSavedOne(habit);
      final series = _valueWrites[habitId] =
          _ValueWrites(habit, _lastSaved(habitId, habit))..next = step;
      if (seededFromDrawn && !identical(asSaved, habit)) {
        series.countBasis = asSaved.isCompletedToday;
      }
      // M27 · B4b · REVIEW_B4 F1 (D-05, D-06): a value waiting on another of
      // the member's lists, in this account generation or an earlier one, is
      // older than this one: it is not sent. In this generation, this one is
      // sent after the member's write of the habit that is out or waiting.
      final ran = Completer<void>();
      final write = _HabitWrite(this, series, ran.future, series.last);
      final before = _queue(habitId, write);
      if (before != null && !identical(before.by, this)) {
        _supersede(before);
      }
      ran.complete(_writeValues(habitId, series, write,
          after: before != null && _waitsFor(before) ? before.done : null));
      _dequeueWhenDone(habitId, write);
    }
    return step.said.future;
  }

  /// One habit's value writes, in turn, until none is waiting (D-13).
  final _valueWrites = <String, _ValueWrites>{};

  Future<void> _writeValues(
      String habitId, _ValueWrites series, _HabitWrite write,
      {Future<void>? after}) async {
    try {
      // M27 · B4 · D-06, B4b: after the member's earlier writes of this habit
      // (their outcome is theirs to say).
      if (after != null) {
        try {
          await after;
        } catch (_) {}
      }
      for (var step = series.next; step != null; step = series.next) {
        series.next = null;
        // One that waited is sent only while it is still this member's.
        if (!_isOwner('habit log')) {
          step.said.complete(true); // nothing was sent, or is said
          continue;
        }
        final before = series.saved;
        final isCompleted = step.value >= before.targetValue;
        // M32 · LC-1 (M18 · CH-1): "done" before this step is what this
        // list's run of writes of the habit last SAVED, read now
        // ([_ValueWrites.last]; before any has saved, the habit as drawn
        // before the run's first write), never the drawn habit [series.saved]
        // started from: behind a tick still out that is the tick's unsaved
        // "done", and if the tick was refused a step reaching the target
        // "did not cross" and its count was lost. Only this list's run, in
        // this generation: behind another list's write the run starts from
        // this list's drawn habit, as before (a basis from another list's or
        // generation's write is not taken here; WS-C spec C.5 #1).
        // M32 · LC-4: a run seeded from a stale drawn row counts from this
        // list's confirmed save of it ([_ValueWrites.countBasis]) until a
        // step saves.
        final wasDone =
            series.countBasis ?? series.last.habit.isCompletedToday;
        try {
          await _svc.logHabit(habitId,
              value: step.value.toDouble(), completed: isCompleted);
        } catch (e, st) {
          reportError('LiveHabitNotifier.updateValue', e, st);
          _failures[habitId] = e;
          // A newer value follows: what it saves is what is said. M27 · B4c ·
          // REVIEW_B4b F2: so does a newer write of the habit queued after
          // this series (a tick, or another list's value): it is closed.
          if (series.next != null || !series.open || !_isOwner('habit log')) {
            step.said.complete(true);
            continue;
          }
          // M27 · B7 · REVIEW_B4c F2: what the queue last saved (for a lone
          // series, [before]: the same habit).
          _restore(series.last.habit);
          _recount(write, step.shown, 'LiveHabitNotifier.updateValue');
          step.said.complete(false);
          continue;
        }
        series.saved = series.last.habit =
            step.shown.firstWhere((h) => h.id == habitId);
        final confirmed = _savedBy(series.saved); // M28 · B9-F1b, M31 · WS-C
        _savedHere(series.saved, confirmed); // M32 · LC-4
        _confirmedHere = confirmed; // M32 · LC-3
        series.countBasis = null; // M32 · LC-4: [series.last] holds it now
        // Only a value that moved the habit across its target changes what
        // the day has earned: each step of a slider drag past it does not.
        if (isCompleted != wasDone) {
          await _scoreSaved(
              before, isCompleted, step.shown, 'LiveHabitNotifier.updateValue',
              followed: !series.open, // B7 · REVIEW_B4c F1
              by: write.serial,
              confirmed: confirmed);
        }
        step.said.complete(true);
      }
    } finally {
      // A newer series of this habit may have taken its place (B4b).
      if (identical(_valueWrites[habitId], series)) _valueWrites.remove(habitId);
      _writeAnswered();
      _rereadIfReplaced(); // once, after the last value sent
    }
  }

  void incrementValue(String habitId) {
    final habit = _mine(habitId);
    if (habit == null) return;
    // M25 · W6 · NUM-04: the bound floored at 0 (M23-NF-07): a negative target
    // put it below the lower one, and `clamp` threw.
    updateValue(habitId, (habit.currentValue + 1).clamp(0, math.max(0, habit.targetValue * 3)));
  }

  void decrementValue(String habitId) {
    final habit = _mine(habitId);
    if (habit == null) return;
    updateValue(habitId, (habit.currentValue - 1).clamp(0, math.max(0, habit.targetValue * 3)));
  }
}

// Typed: it names itself (the re-read after it was replaced).
final StateNotifierProvider<LiveHabitNotifier, AsyncValue<List<Habit>>>
    liveHabitNotifierProvider =
    StateNotifierProvider<LiveHabitNotifier, AsyncValue<List<Habit>>>((ref) {
  // The habits of whoever is signed in now, not of whoever opened Habits first.
  // By the id alone: a token refresh does not throw away what is on screen.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  final app = ref.container;
  return LiveHabitNotifier(CoachProgramService(), ScoreService(forUid: uid),
      landedAfterReplaced: () =>
          refreshForAccount(app, uid, rereadLiveHabits),
      memberList: () => _memberListNow(app, uid),
      generation: app);
});

/// M27 · B4b · REVIEW_B4 F8: [owner]'s habit list as their account generation
/// shows it now; null when it has none drawn, or [owner] is not signed in.
/// ([refreshForAccount] runs its action at once, on [owner]'s current
/// container only; here the action only reads.)
List<Habit>? _memberListNow(ProviderContainer app, String? owner) {
  List<Habit>? list;
  refreshForAccount(app, owner, (live) {
    if (live.exists(liveHabitNotifierProvider)) {
      list = live.read(liveHabitNotifierProvider).valueOrNull;
    }
  });
  return list;
}

/// M26 · FIXR4 · F1: [container]'s habit list reads again in place. One that
/// was never read has nothing to replace: its first read comes later.
void rereadLiveHabits(ProviderContainer container) {
  if (!container.exists(liveHabitNotifierProvider)) return;
  unawaited(
      container.read(liveHabitNotifierProvider.notifier).rereadInPlace());
}

// Backwards-compat shim for screens that watch habitNotifierProvider
final habitNotifierProvider = Provider<List<Habit>>((ref) {
  // Nothing known yet is nothing — never the sample habits' invented streaks.
  return ref.watch(liveHabitNotifierProvider).valueOrNull ?? const [];
});

final adherenceScoreProvider = Provider<double>((ref) {
  final habits = ref.watch(habitNotifierProvider);
  return ref.watch(habitServiceProvider).calculateAdherenceScore(habits);
});

final totalStreakProvider = Provider<int>((ref) {
  final habits = ref.watch(habitNotifierProvider);
  return ref.watch(habitServiceProvider).calculateTotalStreak(habits);
});
