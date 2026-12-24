import 'dart:async' show StreamSubscription, unawaited;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/data/row_id.dart';
import '../../../core/identity/landed_writes.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../scoring/data/score_engine.dart';
import '../../../core/utils/count_label.dart';

/// Whether a failed booking failed because the slot is no longer free: the
/// database refuses a slot that already holds a live call with 23505 (the
/// one-live-call-per-slot index and its trigger, migration 187). That is not a
/// fault to retry -- the client should pick another time.
bool slotWasTaken(Object error) =>
    error is PostgrestException && error.code == '23505';

/// Whether the database refused the booking outright (42501: row-level
/// security, or migration 195's Coach-Guided check once applied). Retrying
/// cannot change that answer, and it is not the connection. WHY it was
/// refused is the server's rule; the app does not restate it.
bool bookingWasRefused(Object error) =>
    error is PostgrestException && error.code == '42501';

const _bg    = Color(0xFF030303);
const _card  = Color(0xFF0E0B16);
const _brd   = Color(0xFF1A1020);
const _brand = Color(0xFFA855F7);
const _pri   = Color(0xFFDDB7FF);
const _tert  = Color(0xFF6FFBBE);
const _wht   = Colors.white;
const _mut   = Color(0xFFCFC2D6);

// ── State ─────────────────────────────────────────────────────────────────────
enum _BookingState { loading, signedOut, noCoach, pending, noSlots, ready, booked, error }

class BookingScreen extends ConsumerStatefulWidget {
  const BookingScreen({super.key});
  @override
  ConsumerState<BookingScreen> createState() => _BookingScreenState();
}

class _BookingScreenState extends ConsumerState<BookingScreen> {
  final _db = Supabase.instance.client;

  _BookingState _state = _BookingState.loading;
  String?  _coachId;
  String?  _coachName;
  String?  _coachAvatar;
  String?  _coachTitle;
  String?  _coachBio;
  String?  _coachSpecialties;
  String?  _pendingAt;
  // All coaches the client has an ACTIVE relationship with (request accepted).
  List<Map<String, dynamic>> _coaches = [];
  List<Map<String, dynamic>> _slots    = [];
  List<Map<String, dynamic>> _booked   = [];
  /// Calls whose cancel is in flight: their Cancel control is busy (no double
  /// fire).
  final Set<String> _cancelling = {};
  /// Why the last read failed, for the error state's next step.
  Object? _loadError;

  /// P0-FL-59e · whose coaches, slots and calls are shown. A write is refused
  /// unless this is the member signed in.
  late String? _owner = _signedIn;

  /// Bumped by every load: an answer that lands after a newer one started (or
  /// after the account changed) is dropped.
  int _loadSeq = 0;
  StreamSubscription<AuthState>? _authSub;

  /// M27 · D-02: a booking or cancel made by another copy of this screen is
  /// read again when it lands (that copy may be gone: closed, or an account
  /// switch A -> B -> A).
  late final StreamSubscription<void> _landed;

  /// The open "Cancel session?" dialog; it goes with the member it asks.
  BuildContext? _confirmCtx;

  String? get _signedIn => _db.auth.currentUser?.id;

  @override
  void initState() {
    super.initState();
    _load();
    _authSub = _db.auth.onAuthStateChange.listen((_) => _followAccount(),
        onError: (Object e, StackTrace s) =>
            reportError('BookingScreen.onAuthStateChange', e, s));
    _landed = onLanded(LandedData.booking, () { if (mounted) _load(); }, self: this);
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _landed.cancel();
    super.dispose();
  }

  /// Another member signed in, or this one out: nothing of theirs stays, and
  /// the one signed in now is read for themselves. The same member (a token
  /// refresh) changes nothing.
  void _followAccount() {
    if (!mounted || _signedIn == _owner) return;
    final dialog = _confirmCtx;
    _confirmCtx = null;
    if (dialog != null && dialog.mounted) {
      final route = ModalRoute.of(dialog);
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    }
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    _owner = _signedIn;
    _coachId = _coachName = _coachAvatar = _coachTitle = null;
    _coachBio = _coachSpecialties = _pendingAt = null;
    _coaches = [];
    _slots = [];
    _booked = [];
    _cancelling.clear();
    _loadError = null;
    _load();
  }

  /// False (recorded, the previous member's content cleared) once [owner] is
  /// no longer the member signed in, or what is on screen is no longer theirs
  /// (A -> B -> A with no frame between: A's row, over B's coach).
  bool _stillOwner(String? owner, String what) {
    if (owner != null && _signedIn == owner && owner == _owner) return true;
    reportError('BookingScreen.identity',
        StateError('$what: the signed-in account changed'));
    _followAccount();
    return false;
  }

  Future<void> _load() async {
    if (!mounted) return;
    if (_signedIn != _owner) return _followAccount();
    final seq = ++_loadSeq;
    final uid = _owner;
    bool stale() => seq != _loadSeq || _signedIn != uid;
    setState(() => _state = _BookingState.loading);
    // "No coach selected" would be a claim about a member nobody knows.
    if (uid == null) { setState(() => _state = _BookingState.signedOut); return; }

    try {
      // UIX-1 / M-03. This query used to embed the coach profile as
      // `coach:coach_id(...)`. `coach_client_relationships.coach_id` is a
      // foreign key to `auth.users` (000_baseline_preexisting_tables.sql:237),
      // not to any relation in the `public` schema, so PostgREST answered
      // PGRST200 "no matches were found" and the whole screen was dead for
      // every client. PD-A23 option (b), owner ruling 2026-08-28: drop the
      // embed and read the profiles in a second query against
      // `public_profiles` — the pattern coach_relationship_service.dart
      // already uses. No migration.
      final rels = await _db
          .from('coach_client_relationships')
          .select('coach_id, status, pending_at, activated_at')
          .eq('client_id', uid)
          // Most recently activated first → default matches the "assigned coach"
          // shown on the home screen (assignedCoachProvider uses activated_at).
          .order('activated_at', ascending: false, nullsFirst: false);
      if (!mounted || stale()) return;
      final list = List<Map<String, dynamic>>.from(rels as List);

      // Second query. `public_profiles` (migration 110) is the sanctioned
      // non-sensitive projection and carries every field this screen renders.
      final coachIds = list
          .map((r) => r['coach_id'] as String?)
          .whereType<String>()
          .toSet()
          .toList();
      final profileMap = <String, Map<String, dynamic>>{};
      if (coachIds.isNotEmpty) {
        final profiles = await _db
            .from('public_profiles')
            .select('id, first_name, last_name, avatar_url, '
                'coach_title, coach_bio, specialties')
            .inFilter('id', coachIds);
        if (!mounted || stale()) return;
        for (final row in (profiles as List)) {
          final m = Map<String, dynamic>.from(row as Map);
          final id = m['id'] as String?;
          if (id != null) profileMap[id] = m;
        }
      }

      Map<String, dynamic> coachOf(Map<String, dynamic> r) {
        final c = profileMap[r['coach_id']] ?? const <String, dynamic>{};
        final fn = c['first_name'] as String? ?? '';
        final ln = c['last_name'] as String? ?? '';
        return {
          'id': r['coach_id'],
          'name': 'Coach ${('$fn $ln').trim()}',
          'avatar': c['avatar_url'],
          'title': c['coach_title'],
          'bio': c['coach_bio'],
          // `user_profiles.specialties` is `text[]` (001:42), and this screen
          // renders it as a comma-separated string it splits itself. The embed
          // never returned, so the old `as String?` cast was never exercised;
          // it would throw now that the read works. Normalise at the join.
          'specialties': _specialtiesLabel(c['specialties']),
          'pending_at': r['pending_at'],
        };
      }

      final active = list.where((r) => r['status'] == 'active').toList();
      if (active.isEmpty) {
        // No accepted coach yet — surface a pending request if there is one.
        final pending = list.where((r) => r['status'] == 'pending').toList();
        if (pending.isNotEmpty) {
          final c = coachOf(pending.first);
          _coachName        = c['name'] as String?;
          _coachAvatar      = c['avatar'] as String?;
          _coachTitle       = c['title'] as String?;
          _coachBio         = c['bio'] as String?;
          _coachSpecialties = c['specialties'] as String?;
          _pendingAt        = c['pending_at'] as String?;
          setState(() => _state = _BookingState.pending);
          return;
        }
        setState(() => _state = _BookingState.noCoach);
        return;
      }

      _coaches = active.map(coachOf).toList();
      // Keep the current selection if it's still active, else pick the first.
      final selId = _coaches.any((c) => c['id'] == _coachId)
          ? _coachId! : _coaches.first['id'] as String;
      await _applyCoach(selId, seq);
    } catch (e, st) {
      // UIX-1 / invariants I-1 and I-5: the authoritative data could not be
      // obtained, so the screen must not present the confident "no slots"
      // answer. An empty value is an answer; this is not one.
      // P0-FL-53b · and it is recorded: this catch swallowed it unseen.
      reportError('BookingScreen._load', e, st);
      if (!mounted || stale()) return;
      setState(() {
        _slots  = [];
        _booked = [];
        _loadError = e;
        _state  = _BookingState.error;
      });
    }
  }

  /// `specialties` is `text[]` in the schema and a comma-separated string in
  /// this screen's widgets. One place converts.
  static String? _specialtiesLabel(Object? raw) {
    if (raw == null) return null;
    if (raw is String) return raw.trim().isEmpty ? null : raw;
    if (raw is List) {
      final parts = raw
          .map((e) => e?.toString().trim() ?? '')
          .where((e) => e.isNotEmpty)
          .toList();
      return parts.isEmpty ? null : parts.join(', ');
    }
    return null;
  }

  /// Loads the chosen coach's open slots + the client's booked calls with them.
  Future<void> _applyCoach(String coachId, int seq) async {
    final uid = _owner;
    bool stale() => seq != _loadSeq || _signedIn != uid;
    if (uid == null || !mounted || stale()) return;
    final c = _coaches.firstWhere((x) => x['id'] == coachId,
        orElse: () => _coaches.first);
    _coachId          = coachId;
    _coachName        = c['name'] as String?;
    _coachAvatar      = c['avatar'] as String?;
    _coachTitle       = c['title'] as String?;
    _coachBio         = c['bio'] as String?;
    _coachSpecialties = c['specialties'] as String?;

    final now         = DateTime.now();
    final twoWeeksOut = now.add(const Duration(days: 14));
    // `slot_time` and `scheduled_at` are timestamptz and are written as UTC
    // (coach_availability_screen). A zoneless local `now` is read by Postgres as
    // UTC: west of UTC slots that had already started were still offered.
    final slotsData = await _db
        .from('coach_availability').select()
        .eq('coach_id', coachId).eq('is_booked', false)
        .gte('slot_time', now.toUtc().toIso8601String())
        .lt('slot_time', twoWeeksOut.toUtc().toIso8601String())
        // Soonest first, stated: postgrest-dart orders DESCENDING when
        // `ascending` is omitted, which listed these furthest first.
        .order('slot_time', ascending: true);
    if (!mounted || stale()) return;
    final bookedData = await _db
        .from('coaching_calls').select()
        .eq('client_id', uid).eq('coach_id', coachId).eq('status', 'scheduled')
        .gte('scheduled_at', now.toUtc().toIso8601String())
        .order('scheduled_at', ascending: true);
    if (!mounted || stale()) return;
    setState(() {
      _slots  = List<Map<String, dynamic>>.from(slotsData as List);
      _booked = List<Map<String, dynamic>>.from(bookedData as List);
      // M18 BK-2: "No Slots" is an answer about the coach's availability. A
      // member's own booked call is not part of it, and is shown (with its
      // Cancel) by the ready state, which also says "0 open" itself.
      _state  = _slots.isEmpty && _booked.isEmpty
          ? _BookingState.noSlots : _BookingState.ready;
    });
  }

  /// Switches to another of the client's coaches. A read that fails here ends
  /// in the screen's error state, as it does on first load: `_applyCoach` was
  /// called without being awaited or caught, so a failed slots read left the
  /// spinner up for good and the error unhandled.
  ///
  /// [owner], here and below: the member the row tapped was drawn for. A row
  /// still up after a switch is not that of [_owner], who is followed at once.
  Future<void> _selectCoach(String coachId, String? owner) async {
    if (coachId == _coachId && owner == _owner) return;
    if (!_stillOwner(owner, 'coach choice')) return;
    final seq = ++_loadSeq;
    setState(() => _state = _BookingState.loading);
    try {
      await _applyCoach(coachId, seq);
    } catch (e, st) {
      reportError('BookingScreen._selectCoach', e, st);
      if (!mounted || seq != _loadSeq || _signedIn != _owner) return;
      setState(() {
        _slots  = [];
        _booked = [];
        _loadError = e;
        _state  = _BookingState.error;
      });
    }
  }

  /// The next step for a thrown failure; the connection hint only when it IS
  /// the connection.
  static String _nextStep(Object e) => isNetworkFailure(e)
      ? 'check your connection and try again.'
      : 'try again in a moment. If it keeps happening, contact support.';

  /// A failure notice: announced (live region), never the exception's text.
  static SnackBar _failureSnack(String text,
          {Duration duration = const Duration(milliseconds: 4000)}) =>
      SnackBar(
          duration: duration,
          content: Semantics(liveRegion: true, child: Text(text)));

  /// How long the 42501 refusal stays up: it is long and has no retry, so
  /// the default 4 s is too short to read it (P0-FL-46 review N5).
  static const _refusalSnackDuration = Duration(seconds: 8);

  Future<void> _cancelBooking(Map<String, dynamic> call, String? owner) async {
    final id = call['id'] as String?;
    if (id == null || _cancelling.contains(id)) return;
    if (!_stillOwner(owner, 'cancel session')) return;
    final coachId = _coachId;
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dctx) {
        _confirmCtx = dctx;
        // Never drawn once its member has left (no frame in between).
        if (_signedIn != owner) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!dctx.mounted) return;
            final route = ModalRoute.of(dctx);
            if (route != null && route.isActive) {
              route.navigator?.removeRoute(route);
            }
          });
          return const SizedBox.shrink();
        }
        return AlertDialog(
        backgroundColor: _card,
        title: const Text('Cancel session?', style: TextStyle(color: _wht, fontWeight: FontWeight.w800)),
        content: const Text('Your coach will be notified and the time slot reopened.',
            style: TextStyle(color: _mut)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dctx, false),
              child: const Text('Keep', style: TextStyle(color: _mut))),
          TextButton(onPressed: () => Navigator.pop(dctx, true),
              child: const Text('Cancel session', style: TextStyle(color: Color(0xFFFFB4AB)))),
        ],
        );
      },
    );
    if (confirmed != true || !mounted || _cancelling.contains(id)) return;
    if (!_stillOwner(owner, 'cancel session')) return;
    setState(() => _cancelling.add(id));
    // P0-FL-42 · cancelled only when the server says the row changed. A 0-row
    // update (already cancelled, not this client's call, RLS) answers 204 like
    // a saved one unless the row is asked back. On failure the coach is not
    // notified.
    try {
      // The slot is reopened by the database (migration 187), not here: a client
      // cannot write coach_availability, so its `is_booked = false` update
      // matched zero rows and reopened nothing.
      // Only a still-scheduled call is cancelled: one the coach already
      // cancelled (or that is otherwise not scheduled) matches no row and
      // takes the 0-row path below — no second "cancelled" notification.
      final rows = await _db
          .from('coaching_calls')
          .update({'status': 'cancelled'})
          .eq('id', id)
          .eq('status', 'scheduled')
          .select('id');
      if ((rows as List).isEmpty) {
        reportError('BookingScreen._cancelBooking',
            StateError('coaching_calls update matched no row'));
        // M27 · D-02: other copies read again; this one does below.
        sayLanded(LandedData.booking, owner, from: this);
        if (!mounted || !_stillOwner(owner, 'cancel session')) return;
        setState(() => _cancelling.remove(id));
        messenger.showSnackBar(_failureSnack(
            "Couldn't cancel this session — it may already be cancelled. "
            'Refreshing your sessions.'));
        _load();
        return;
      }
    } catch (e, st) {
      reportError('BookingScreen._cancelBooking', e, st);
      if (!mounted || !_stillOwner(owner, 'cancel session')) return;
      setState(() => _cancelling.remove(id));
      messenger.showSnackBar(
          _failureSnack("Couldn't cancel this session — ${_nextStep(e)}"));
      return;
    }
    // M27 · D-02: the cancel is saved; other copies read again. This one
    // does at the end (or, after a switch, by following the account).
    sayLanded(LandedData.booking, owner, from: this);
    // Best-effort, and reported: the cancel above is saved, and a failed
    // notification thrown from here read as a failed cancel (N3).
    if (!_stillOwner(owner, 'cancel notification')) return;
    if (coachId != null) {
      try {
        await _db.from('notifications').insert({
          'recipient_id': coachId,
          'type': 'session_cancelled',
          'title': 'Session cancelled',
          'body': 'A client cancelled their scheduled session.',
          'read': false,
        });
      } catch (e) {
        reportError('BookingScreen._cancelBooking.notify', e);
      }
    }
    if (_signedIn != owner) return; // nothing of theirs is said to anyone else
    if (mounted) setState(() => _cancelling.remove(id));
    // Already announced: the SnackBar itself is a live region (proved by
    // the FL-42 test). No extra wrapper, which could announce it twice.
    messenger.showSnackBar(const SnackBar(content: Text('Session cancelled.')));
    _load();
  }

  Future<void> _book(Map<String, dynamic> slot, String? uid) async {
    // The slot is one of THIS member's coach's.
    if (!_stillOwner(uid, 'booking')) return;
    final coachId = _coachId;
    if (uid == null || coachId == null) return;
    // E4: the call's row id, so its award names the call (a reference-checking
    // server refused the slot id this used to send, and the points were lost).
    final callId = newRowId();
    try {
      // One write. The slot is marked booked by the database, which also refuses
      // a slot someone else has just taken (migration 187, 23505). The client's
      // own `is_booked = true` update matched zero rows -- a client cannot write
      // coach_availability -- so the slot stayed on offer and was booked twice.
      await _db.from('coaching_calls').insert({
        'id'                 : callId,
        'client_id'          : uid,
        'coach_id'           : coachId,
        'availability_slot_id': slot['id'],
        'scheduled_at'       : slot['slot_time'],
        'duration_minutes'   : slot['duration_minutes'] ?? 30,
        'call_type'          : slot['type'] ?? 'check_in',
        'status'             : 'scheduled',
      });
    } catch (e, st) {
      if (slotWasTaken(e)) {
        // M27 · D-02: other copies read again; this one does below.
        sayLanded(LandedData.booking, uid, from: this);
        if (!mounted || !_stillOwner(uid, 'booking')) return;
        _showSnack('That time was just taken — pick another.', Colors.redAccent);
        _load();                       // the list still offers it; show what is free
        return;
      }
      // P0-FL-46 · recorded, and said in the house voice: a refusal is
      // neither "try again" nor the connection.
      reportError('BookingScreen._book', e, st);
      if (!mounted || !_stillOwner(uid, 'booking')) return;
      final next = bookingWasRefused(e)
          ? "this booking isn't available for your account. If you think "
              'this is wrong, contact support.'
          : _nextStep(e);
      ScaffoldMessenger.of(context).showSnackBar(
          _failureSnack("Couldn't book this session — $next",
              duration: bookingWasRefused(e)
                  ? _refusalSnackDuration
                  : const Duration(milliseconds: 4000)));
      return;
    }
    // No row check needed here: an INSERT cannot "succeed" with no row the
    // way a filtered UPDATE can. RLS WITH CHECK and every BEFORE INSERT
    // trigger on coaching_calls (187, 195) either return the row or raise
    // (P0-FL-46, item 4).

    // M27 · D-02: the booking is made; other copies read again. This one
    // does at the end (or, after a switch, by following the account).
    sayLanded(LandedData.booking, uid, from: this);

    // Notify the coach about the new booking.
    // Best-effort, and reported: the booking above is saved, and a failed
    // notification thrown from here read as a failed booking — with the slot
    // still offered, so a retry booked it twice (N3).
    var notified = false;
    if (!_stillOwner(uid, 'booking notification')) return;
    try {
      final me = await _db.from('user_profiles')
          .select('first_name, last_name').eq('id', uid).maybeSingle();
      final clientName = '${me?['first_name'] ?? ''} ${me?['last_name'] ?? ''}'.trim();
      if (!_stillOwner(uid, 'booking notification')) return;
      await _db.from('notifications').insert({
        'recipient_id': coachId,
        'type'        : 'session_booked',
        'title'       : 'New session booked',
        'body'        : '${clientName.isEmpty ? 'A client' : clientName} booked a '
            '${(slot['type'] ?? 'check_in').toString().replaceAll('_', ' ')} session.',
        'data'        : {'client_id': uid},
        'read'        : false,
      });
      notified = true;
    } catch (e) {
      reportError('BookingScreen._book.notify', e);
    }

    if (!_stillOwner(uid, 'booking points')) return;
    unawaited(ScoreEngine(forUid: uid)
        .bookSession(callId, slotId: '${slot['id']}')); // +15, once per slot
    if (!mounted) return;
    _showSnack(notified ? 'Call booked! Your coach has been notified.' : 'Call booked!', _tert);
    _load();
  }

  void _showSnack(String msg, Color color) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(
        content: Text(msg, style: const TextStyle(color: _wht)),
        backgroundColor: color, behavior: SnackBarBehavior.floating));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _card,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new_rounded, color: _wht, size: 20),
          tooltip: 'Back',
          onPressed: () => context.canPop() ? context.pop() : context.go('/home')),
        title: const Text('Book a Call',
          style: TextStyle(color: _wht, fontSize: 18, fontWeight: FontWeight.w700)),
        actions: [
          if (_state != _BookingState.loading &&
              _state != _BookingState.signedOut &&
              _state != _BookingState.noCoach)
            IconButton(
              // M17 · UX-41: an IconButton with no tooltip had no name.
              tooltip: 'Refresh',
              icon: const Icon(Icons.refresh_rounded, color: _mut, size: 20),
              onPressed: _load),
        ]),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    // Never drawn for anyone else, however late the change is heard of.
    if (_signedIn != _owner) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _followAccount());
      return const Center(child: CircularProgressIndicator(color: _brand));
    }
    final owner = _owner; // bound into each row's action
    final content = switch (_state) {
      _BookingState.loading  => const Center(child: CircularProgressIndicator(color: _brand)),
      _BookingState.signedOut => const Center(
          child: Padding(
              padding: EdgeInsets.all(32),
              child: Text("You're signed out — sign in again to book a call.",
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _mut, fontSize: 15)))),
      _BookingState.noCoach  => _NoCoachState(),
      _BookingState.pending  => _PendingCoachState(
        coachName:    _coachName    ?? 'Your Coach',
        coachAvatar:  _coachAvatar,
        coachTitle:   _coachTitle,
        coachBio:     _coachBio,
        specialties:  _coachSpecialties,
        pendingAt:    _pendingAt,
        onRefresh:    _load,
      ),
      _BookingState.noSlots  => _NoSlotsState(coachName: _coachName),
      _BookingState.error    => _LoadFailedState(error: _loadError, onRetry: _load),
      _BookingState.ready || _BookingState.booked => _ReadyState(
        coachName: _coachName ?? 'Your Coach',
        coachAvatar: _coachAvatar,
        slots: _slots,
        booked: _booked,
        onBook: (slot) => _book(slot, owner),
        onCancel: (call) => _cancelBooking(call, owner),
        cancelling: _cancelling,
      ),
    };

    // When the client has multiple accepted coaches, let them switch between
    // them to book a call with whichever one they want.
    final showPicker = _coaches.length > 1 &&
        (_state == _BookingState.ready ||
         _state == _BookingState.noSlots ||
         _state == _BookingState.booked ||
         _state == _BookingState.loading);
    if (showPicker) {
      return Column(children: [
        _coachSelector(owner),
        Expanded(child: content),
      ]);
    }
    return content;
  }

  Widget _coachSelector(String? owner) => Container(
    height: 96,
    padding: const EdgeInsets.symmetric(vertical: 10),
    decoration: const BoxDecoration(
      color: _card, border: Border(bottom: BorderSide(color: _brd))),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, 6),
        child: Text('YOUR COACHES', style: TextStyle(color: _mut, fontSize: 10,
            fontWeight: FontWeight.w700, letterSpacing: 1)),
      ),
      Expanded(child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: _coaches.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final c = _coaches[i];
          final selected = c['id'] == _coachId;
          final avatar = c['avatar'] as String?;
          // M26 · W4 · EA-I4-08: says it is a button, and whether it is chosen (one
          // of several); its name stays the drawn text.
          return MergeSemantics(child: Semantics(button: true, selected: selected, inMutuallyExclusiveGroup: true, child: GestureDetector(
            onTap: () => _selectCoach(c['id'] as String, owner),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: selected ? _brand.withValues(alpha: 0.18) : const Color(0xFF08050F),
                borderRadius: BorderRadius.circular(30),
                border: Border.all(color: selected ? _brand : _brd)),
              child: Row(children: [
                CircleAvatar(
                  radius: 14, backgroundColor: const Color(0xFF2A1A4E),
                  backgroundImage: (avatar != null && avatar.isNotEmpty) ? NetworkImage(avatar) : null,
                  child: (avatar == null || avatar.isEmpty)
                      ? const Icon(Icons.person, color: _pri, size: 16) : null),
                const SizedBox(width: 8),
                Text((c['name'] as String? ?? 'Coach').replaceFirst('Coach ', ''),
                    style: TextStyle(color: selected ? _wht : _mut,
                        fontSize: 13, fontWeight: FontWeight.w600)),
                const SizedBox(width: 4),
              ]),
            ),
          )));
        },
      )),
    ]),
  );
}

// ── No Coach ─────────────────────────────────────────────────────────────────
class _NoCoachState extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 72, height: 72,
          decoration: BoxDecoration(
            color: _brand.withValues(alpha: 0.1),
            shape: BoxShape.circle),
          child: const Icon(Icons.person_search_rounded, color: _brand, size: 36)),
        const SizedBox(height: 20),
        const Text('No Coach Selected Yet',
          style: TextStyle(color: _wht, fontSize: 20, fontWeight: FontWeight.w700),
          textAlign: TextAlign.center),
        const SizedBox(height: 10),
        const Text(
          'To book a coaching call you need to first select\n'
          'a coach and wait for them to accept your request.',
          style: TextStyle(color: _mut, fontSize: 14, height: 1.55),
          textAlign: TextAlign.center),
        const SizedBox(height: 28),
        ElevatedButton.icon(
          onPressed: () => context.push('/coach-marketplace'),
          icon: const Icon(Icons.search_rounded, size: 18),
          label: const Text('Browse Coaches', style: TextStyle(fontWeight: FontWeight.w700)),
          style: ElevatedButton.styleFrom(
            backgroundColor: _brand, foregroundColor: _wht,
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)))),
      ]),
    ),
  );
}

// ── Pending Coach ─────────────────────────────────────────────────────────────
class _PendingCoachState extends StatelessWidget {
  final String  coachName;
  final String? coachAvatar;
  final String? coachTitle;
  final String? coachBio;
  final String? specialties;
  final String? pendingAt;
  final VoidCallback onRefresh;

  const _PendingCoachState({
    required this.coachName,
    this.coachAvatar,
    this.coachTitle,
    this.coachBio,
    this.specialties,
    this.pendingAt,
    required this.onRefresh,
  });

  String _formatDate(String? iso) {
    if (iso == null) return '';
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return '';
    return '${dt.day}/${dt.month}/${dt.year}';
  }

  @override
  Widget build(BuildContext context) {
    final sentDate = _formatDate(pendingAt);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.center, children: [
        const SizedBox(height: 16),

        // Status badge
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFFFFD060).withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: const Color(0xFFFFD060).withValues(alpha: 0.4))),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.hourglass_top_rounded,
              color: Color(0xFFFFD060), size: 14),
            const SizedBox(width: 6),
            const Text('Request Pending',
              style: TextStyle(color: Color(0xFFFFD060),
                fontSize: 12, fontWeight: FontWeight.w700)),
          ])),
        const SizedBox(height: 24),

        // Coach avatar
        CircleAvatar(
          radius: 44,
          backgroundColor: _brd,
          backgroundImage: coachAvatar != null ? NetworkImage(coachAvatar!) : null,
          child: coachAvatar == null
              ? Text(coachName.isNotEmpty ? coachName[0] : 'C',
                  style: const TextStyle(color: _pri, fontSize: 28,
                    fontWeight: FontWeight.w700))
              : null),
        const SizedBox(height: 16),

        // Coach name
        Text(coachName,
          style: const TextStyle(color: _wht, fontSize: 22,
            fontWeight: FontWeight.w800),
          textAlign: TextAlign.center),

        if (coachTitle != null && coachTitle!.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(coachTitle!,
            style: const TextStyle(color: _pri, fontSize: 14),
            textAlign: TextAlign.center),
        ],
        const SizedBox(height: 20),

        // Status message card
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: const Color(0xFFFFD060).withValues(alpha: 0.07),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFFFFD060).withValues(alpha: 0.25))),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.schedule_rounded,
                color: Color(0xFFFFD060), size: 16),
              const SizedBox(width: 8),
              const Text('Awaiting Acceptance',
                style: TextStyle(color: Color(0xFFFFD060),
                  fontSize: 13, fontWeight: FontWeight.w700)),
            ]),
            const SizedBox(height: 8),
            Text(
              '$coachName has received your coaching request'
              '${sentDate.isNotEmpty ? ' sent on $sentDate' : ''}. '
              'Once they accept, you will be able to book sessions and '
              'access your personalised coaching plan.',
              style: const TextStyle(color: _mut, fontSize: 13, height: 1.5)),
          ])),
        const SizedBox(height: 16),

        // Coach details card
        if ((coachBio != null && coachBio!.isNotEmpty) ||
            (specialties != null && specialties!.isNotEmpty))
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _card,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: _brd)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('About Your Coach',
                style: TextStyle(color: _mut, fontSize: 11,
                  fontWeight: FontWeight.w700, letterSpacing: 1)),
              if (coachBio != null && coachBio!.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(coachBio!,
                  style: const TextStyle(color: _wht, fontSize: 13, height: 1.5)),
              ],
              if (specialties != null && specialties!.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text('Specialties',
                  style: TextStyle(color: _mut, fontSize: 11,
                    fontWeight: FontWeight.w700, letterSpacing: 1)),
                const SizedBox(height: 6),
                Wrap(spacing: 6, runSpacing: 6,
                  children: specialties!.split(',').map((s) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: _brand.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: _brand.withValues(alpha: 0.3))),
                    child: Text(s.trim(),
                      style: const TextStyle(color: _pri, fontSize: 11,
                        fontWeight: FontWeight.w600)))).toList()),
              ],
            ])),
        const SizedBox(height: 24),

        // Refresh / check status
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: onRefresh,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: const Text('Check Status'),
            style: OutlinedButton.styleFrom(
              foregroundColor: _pri,
              side: BorderSide(color: _pri.withValues(alpha: 0.4)),
              padding: const EdgeInsets.symmetric(vertical: 14),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14))))),
        const SizedBox(height: 12),

        // Browse other coaches
        TextButton(
          onPressed: () => context.push('/coach-marketplace'),
          style: TextButton.styleFrom(foregroundColor: _mut),
          child: const Text('Browse other coaches',
            style: TextStyle(fontSize: 13,
              decoration: TextDecoration.underline))),
      ]),
    );
  }
}

// ── Load failed ───────────────────────────────────────────────────────────────
//
// UIX-1 / M-03. Distinct from `_NoSlotsState` on purpose: "no slots" is an
// answer about the coach's availability, and this is the absence of an answer.
// Collapsing the two is the false-success condition Workstream M recorded.
class _LoadFailedState extends StatelessWidget {
  final Object? error;
  final VoidCallback onRetry;
  const _LoadFailedState({required this.error, required this.onRetry});

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 72, height: 72,
          decoration: BoxDecoration(
            color: _brand.withValues(alpha: 0.1), shape: BoxShape.circle),
          child: const Icon(Icons.cloud_off_rounded, color: _brand, size: 36)),
        const SizedBox(height: 20),
        Semantics(
          liveRegion: true,
          child: const Text("Couldn't load your bookings",
            style: TextStyle(color: _wht, fontSize: 20, fontWeight: FontWeight.w700),
            textAlign: TextAlign.center)),
        const SizedBox(height: 10),
        // P0-FL-53b · it said "This is a connection problem" for every
        // failure; the connection hint is only for one that IS the connection.
        Text(
          isNetworkFailure(error)
              ? 'Check your connection and try again.'
              : 'Try again in a moment. If it keeps happening, contact support.',
          style: const TextStyle(color: _mut, fontSize: 13, height: 1.5),
          textAlign: TextAlign.center),
        const SizedBox(height: 20),
        TextButton.icon(
          onPressed: onRetry,
          icon: const Icon(Icons.refresh_rounded, color: _pri, size: 18),
          label: const Text('Try again',
            style: TextStyle(color: _pri, fontSize: 14, fontWeight: FontWeight.w600))),
      ])));
}

// ── No Slots ──────────────────────────────────────────────────────────────────
class _NoSlotsState extends StatelessWidget {
  final String? coachName;
  const _NoSlotsState({this.coachName});

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 72, height: 72,
          decoration: BoxDecoration(
            color: _tert.withValues(alpha: 0.1), shape: BoxShape.circle),
          child: const Icon(Icons.event_busy_rounded, color: _tert, size: 36)),
        const SizedBox(height: 20),
        Text(coachName != null ? 'No Slots from $coachName' : 'No Slots Available',
          style: const TextStyle(color: _wht, fontSize: 20, fontWeight: FontWeight.w700),
          textAlign: TextAlign.center),
        const SizedBox(height: 10),
        Text(
          coachName != null
            ? '$coachName hasn\'t published any availability yet. '
              'They will notify you when slots open up.'
            : 'No availability slots are published yet.\n'
              'Check back soon or message your coach.',
          style: const TextStyle(color: _mut, fontSize: 14, height: 1.55),
          textAlign: TextAlign.center),
        const SizedBox(height: 28),
        OutlinedButton.icon(
          onPressed: () => context.push('/messages'),
          icon: const Icon(Icons.message_outlined, size: 18),
          label: const Text('Message Coach'),
          style: OutlinedButton.styleFrom(
            foregroundColor: _pri,
            side: BorderSide(color: _pri.withValues(alpha: 0.4)),
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)))),
      ]),
    ),
  );
}

// ── Ready State ───────────────────────────────────────────────────────────────
class _ReadyState extends StatelessWidget {
  final String coachName;
  final String? coachAvatar;
  final List<Map<String, dynamic>> slots;
  final List<Map<String, dynamic>> booked;
  final Future<void> Function(Map<String, dynamic>) onBook;
  final Future<void> Function(Map<String, dynamic>) onCancel;
  /// Ids of calls whose cancel is in flight.
  final Set<String> cancelling;

  const _ReadyState({
    required this.coachName, this.coachAvatar,
    required this.slots, required this.booked, required this.onBook,
    required this.onCancel, this.cancelling = const {}});

  @override
  Widget build(BuildContext context) => CustomScrollView(
    slivers: [
      // Coach header
      SliverToBoxAdapter(child: _CoachHeader(name: coachName, avatarUrl: coachAvatar)),

      // Upcoming booked calls
      if (booked.isNotEmpty) ...[
        SliverToBoxAdapter(child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
          child: Row(children: [
            const Icon(Icons.check_circle_rounded, color: _tert, size: 16),
            const SizedBox(width: 6),
            // Flexible: wraps at large text sizes instead of overflowing.
            const Flexible(child: Text('Your Upcoming Calls',
              style: TextStyle(color: _tert, fontSize: 14, fontWeight: FontWeight.w700))),
          ]))),
        SliverList(delegate: SliverChildBuilderDelegate(
          (_, i) => _BookedCard(
              call: booked[i],
              cancelling: cancelling.contains(booked[i]['id']),
              onCancel: () => onCancel(booked[i])),
          childCount: booked.length)),
        SliverToBoxAdapter(child: const Divider(color: Color(0xFF1A1020), height: 32)),
      ],

      // Available slots
      SliverToBoxAdapter(child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
        child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          const Flexible(child: Text('Available Slots',
            style: TextStyle(color: _wht, fontSize: 16, fontWeight: FontWeight.w700))),
          Text('${slots.length} open',
            style: const TextStyle(color: _mut, fontSize: 12)),
        ]))),

      SliverList(delegate: SliverChildBuilderDelegate(
        (_, i) => _SlotCard(slot: slots[i], onBook: () => onBook(slots[i])),
        childCount: slots.length)),

      const SliverToBoxAdapter(child: SizedBox(height: 40)),
    ],
  );
}

// ── Coach Header ──────────────────────────────────────────────────────────────
class _CoachHeader extends StatelessWidget {
  final String name;
  final String? avatarUrl;
  const _CoachHeader({required this.name, this.avatarUrl});

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.all(20),
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: _card,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: _brand.withValues(alpha: 0.25))),
        // UX-63: 'Active' takes at most 40% of the row (it overflowed at 3x on
        // 320 dp), as a plan card's 'Current' does (UX-61); at 1x it is narrower.
        child: LayoutBuilder(
            builder: (context, row) => Row(children: [
                  CircleAvatar(
                      radius: 24,
                      backgroundColor: _brand.withValues(alpha: 0.15),
                      backgroundImage:
                          avatarUrl != null ? NetworkImage(avatarUrl!) : null,
                      child: avatarUrl == null
                          ? const Icon(Icons.person_rounded,
                              color: _brand, size: 24)
                          : null),
                  const SizedBox(width: 14),
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text(name,
                            style: const TextStyle(
                                color: _wht,
                                fontSize: 16,
                                fontWeight: FontWeight.w700)),
                        const Text('Your assigned coach',
                            style: TextStyle(color: _mut, fontSize: 12)),
                      ])),
                  ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: row.maxWidth * 0.4),
                      child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                              color: _tert.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(8)),
                          child: const Text('Active',
                              style: TextStyle(
                                  color: _tert,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600)))),
                ])),
      );
}

// ── Booked Call Card ──────────────────────────────────────────────────────────
class _BookedCard extends StatelessWidget {
  final Map<String, dynamic> call;
  final VoidCallback onCancel;
  /// The cancel is in flight: the control is busy and cannot fire again.
  final bool cancelling;
  const _BookedCard({
    required this.call, required this.onCancel, this.cancelling = false});

  @override
  Widget build(BuildContext context) {
    final dt   = DateTime.tryParse(call['scheduled_at'] as String? ?? '')?.toLocal()
        ?? DateTime.now();
    final type = call['call_type'] as String? ?? 'check_in';
    return Container(
      margin: const EdgeInsets.fromLTRB(20, 0, 20, 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _tert.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _tert.withValues(alpha: 0.25))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
       Row(children: [
        Container(
          width: 40, height: 40,
          decoration: BoxDecoration(
            color: _tert.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(10)),
          child: const Icon(Icons.video_call_rounded, color: _tert, size: 22)),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_typeLabel(type),
            style: const TextStyle(color: _wht, fontSize: 13, fontWeight: FontWeight.w600)),
          Text('${_dayLabel(dt)} · ${_timeLabel(dt)}',
            style: const TextStyle(color: _mut, fontSize: 12)),
        ])),
       ]),
        // P0-FL-42 (UX-F4) · the badge and the Cancel control sit on their
        // own row under the details, and wrap: beside the details they
        // overflowed a 320px screen at text scale 2.0.
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: _tert.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(8)),
            child: const Text('Confirmed',
              style: TextStyle(color: _tert, fontSize: 11, fontWeight: FontWeight.w600))),
          // P0-FL-42 · a 44px, labelled control that is busy while its
          // cancel is in flight (it was a bare GestureDetector on 12px text,
          // live throughout, so a second tap sent a second cancel).
          if (cancelling)
            Semantics(
              container: true,
              label: 'Cancelling session',
              child: const SizedBox(width: 44, height: 44, child: Center(
                child: SizedBox(width: 16, height: 16,
                  child: CircularProgressIndicator(
                    color: Color(0xFFFFB4AB), strokeWidth: 2)))))
          else
            Semantics(
              container: true,
              button: true,
              label: 'Cancel this session',
              // The label replaces the button's own "Cancel"; the action
              // must then be given here, or a screen reader cannot press it.
              excludeSemantics: true,
              onTap: onCancel,
              child: TextButton(
                onPressed: onCancel,
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFFFB4AB),
                  minimumSize: const Size(44, 44),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.padded),
                child: const Text('Cancel',
                  style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 12,
                      fontWeight: FontWeight.w600)))),
        ]),
      ]),
    );
  }

  String _typeLabel(String t) => switch (t) {
    'check_in'         => 'Weekly Check-In',
    'consultation'     => 'Strategy Consultation',
    'nutrition_review' => 'Nutrition Review',
    _                  => 'Coaching Call',
  };
  String _dayLabel(DateTime dt) {
    const days = ['Mon','Tue','Wed','Thu','Fri','Sat','Sun'];
    const months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    return '${days[dt.weekday - 1]}, ${months[dt.month - 1]} ${dt.day}';
  }
  String _timeLabel(DateTime dt) =>
    '${dt.hour.toString().padLeft(2,'0')}:${dt.minute.toString().padLeft(2,'0')}';
}

// ── Slot Card ─────────────────────────────────────────────────────────────────
class _SlotCard extends StatefulWidget {
  final Map<String, dynamic> slot;
  final Future<void> Function() onBook;
  const _SlotCard({required this.slot, required this.onBook});
  @override
  State<_SlotCard> createState() => _SlotCardState();
}

class _SlotCardState extends State<_SlotCard> {
  bool _booking = false;

  @override
  Widget build(BuildContext context) {
    final dt   = DateTime.tryParse(widget.slot['slot_time'] as String? ?? '')?.toLocal()
        ?? DateTime.now();
    final type = widget.slot['type'] as String? ?? 'check_in';
    final mins = widget.slot['duration_minutes'] as int? ?? 30;

    final details = Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_typeLabel(type),
        style: const TextStyle(color: _wht, fontSize: 14, fontWeight: FontWeight.w600)),
      const SizedBox(height: 2),
      Text('${countLabel(mins, 'minute')} · Video call',
        style: const TextStyle(color: _mut, fontSize: 12)),
    ]));

    return Container(
      margin: const EdgeInsets.fromLTRB(20, 0, 20, 10),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _brd)),
      // P0-FL-46 · at large text on a narrow screen the badge, details and
      // Book did not fit one row (48px overflow at 2.0x on 320px). There,
      // Book moves under the details; otherwise the row is unchanged.
      child: LayoutBuilder(builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final stacked = scale > 1.3 || constraints.maxWidth < 240;
        if (!stacked) {
          return Row(children: [
            _DateBadge(dt: dt),
            const SizedBox(width: 14),
            details,
            _bookControl(),
          ]);
        }
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            _DateBadge(dt: dt),
            const SizedBox(width: 14),
            details,
          ]),
          const SizedBox(height: 12),
          Align(alignment: Alignment.centerRight, child: _bookControl()),
        ]);
      }),
    );
  }

  Widget _bookControl() => _booking
            ? const SizedBox(width: 60, height: 54, child: Center(
                child: SizedBox(width: 20, height: 20,
                  child: CircularProgressIndicator(color: _brand, strokeWidth: 2,
                    semanticsLabel: 'Booking'))))
            : ElevatedButton(
                onPressed: () async {
                  setState(() => _booking = true);
                  await widget.onBook();
                  if (mounted) setState(() => _booking = false);
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: _brand, foregroundColor: _wht,
                  // The app's ElevatedButton theme is the full-width CTA style
                  // (helix_theme_builder.dart:44 — minimumSize
                  // Size(double.infinity, 54)), and an unset property here
                  // falls through to it. In a bounded column that infinite
                  // minWidth clamps harmlessly to the parent's maxWidth; as a
                  // non-flex child of this Row it does not, because RenderFlex
                  // lays inflexible children out with an unbounded main axis —
                  // so the button is asked for BoxConstraints(minWidth:
                  // Infinity) and layout throws "BoxConstraints forces an
                  // infinite width." Overriding only the width component keeps
                  // the themed 54px height and the intended hug-content width,
                  // matching the design system's own non-full-width idiom
                  // (helix_theme_builder.dart:76).
                  minimumSize: const Size(0, 54),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                child: const Text('Book', style: TextStyle(fontWeight: FontWeight.w700)));

  String _typeLabel(String t) => switch (t) {
    'check_in'         => 'Weekly Check-In',
    'consultation'     => 'Strategy Call',
    'nutrition_review' => 'Nutrition Review',
    _                  => 'Coaching Call',
  };
}

class _DateBadge extends StatelessWidget {
  final DateTime dt;
  const _DateBadge({required this.dt});
  static const _days   = ['MON','TUE','WED','THU','FRI','SAT','SUN'];
  static const _months = ['Jan','Feb','Mar','Apr','May','Jun',
                          'Jul','Aug','Sep','Oct','Nov','Dec'];
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
    decoration: BoxDecoration(
      color: _brand.withValues(alpha: 0.1),
      borderRadius: BorderRadius.circular(12)),
    child: Column(children: [
      Text(_days[dt.weekday - 1],
        style: const TextStyle(color: _mut, fontSize: 10, fontWeight: FontWeight.w700)),
      Text('${dt.day}',
        style: const TextStyle(color: _wht, fontSize: 22, fontWeight: FontWeight.w800)),
      Text('${_months[dt.month - 1]}',
        style: const TextStyle(color: _brand, fontSize: 10, fontWeight: FontWeight.w600)),
      Text('${dt.hour.toString().padLeft(2,'0')}:${dt.minute.toString().padLeft(2,'0')}',
        style: const TextStyle(color: _brand, fontSize: 11, fontWeight: FontWeight.w600)),
    ]),
  );
}
