// Per-Attribute Knowledge Review — the editorial workflow for intelligence
// profiles. Instead of approve/reject the whole profile, the reviewer sees each
// attribute group with its AI confidence and acts on it independently. High-
// confidence attributes auto-pass (green); the reviewer focuses on the low-
// confidence ones, then Finalizes — the profile is approved only when every
// attribute is resolved. Admin / content-manager.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/identity/landed_writes.dart';
import '../../dashboard/domain/still_reading.dart' show signedInUid, stoppedFor;
import '../data/custom_exercise_service.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/widgets/role_gate.dart';
import '../../../core/utils/count_label.dart';
import '../../../core/utils/finite_number.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';

const _bg     = Color(0xFF0A0A0B);
const _panel  = Color(0xFF14101E);
const _panel2 = Color(0xFF1B1526);
const _brand  = Color(0xFFB76DFF);
const _text   = Color(0xFFEDE7F3);
const _muted  = Color(0xFF9A93A6);
const _pass   = Color(0xFF10B981);
const _warn   = Color(0xFFF59E0B);
const _fail   = Color(0xFFEF4444);

class IntelligenceReviewScreen extends ConsumerStatefulWidget {
  const IntelligenceReviewScreen({super.key});
  @override
  ConsumerState<IntelligenceReviewScreen> createState() => _State();
}

class _State extends ConsumerState<IntelligenceReviewScreen> {
  final _svc = CustomExerciseService();
  List<Map<String, dynamic>>? _queue;
  bool _loading = true, _notMigrated = false, _busy = false;
  /// M19 · AW-12: the queue's read failed (not "not migrated").
  Object? _failure;
  int _i = 0, _reviewed = 0;
  Map<String, dynamic>? _attrs; // attribute_review_state of current profile
  String? _attrsFor;
  /// M19 · AJ-3: the current profile's attribute read failed.
  Object? _attrsError;

  // P0-FL-45a: the content-only read starts once the gate has confirmed this
  // member's role (see build), not in initState before the role is known;
  // what it loaded belongs to that member (cleared for the next one, and a
  // late answer for a member no longer admitted is dropped).
  final _firstLoad = RoleConfirmedLoad();

  /// M27 · D-02: a Finalize made by another copy of this screen (one that may
  /// be gone: closed, or an account switch A -> B -> A) reads the queue again
  /// when it lands; an attribute review made there reads the attributes of
  /// the profile shown here again. Before the gate has let the member in
  /// there is nothing to read again: the first read comes after it.
  late final StreamSubscription<void> _queueLanded, _attrsLanded;

  /// M27 · D-02: number each read of the queue and of the attributes; only
  /// the newest of each is applied (an earlier one can still be out when a
  /// write lands).
  int _reads = 0, _attrReads = 0;

  /// M27 · D-02 (REVIEW_B2 F2): a write landed while this copy's own write
  /// was out; what it changed is read again once that one has settled (a
  /// queue read in between would move this copy's place under its Finalize).
  bool _queueAgain = false, _attrsAgain = false;

  @override
  void initState() {
    super.initState();
    _queueLanded = onLanded(LandedData.intelligenceReview, () {
      if (!mounted || !_firstLoad.started) return;
      if (_busy) {
        _queueAgain = true;
      } else {
        _load();
      }
    }, self: this);
    _attrsLanded = onLanded(LandedData.intelligenceAttributes, () {
      if (!mounted || !_firstLoad.started) return;
      if (_busy) {
        _attrsAgain = true;
      } else {
        setState(() => _attrsFor = null);
      }
    }, self: this);
  }

  /// The reads [_queueAgain] and [_attrsAgain] held back, once this copy's
  /// own write has settled. [ownAttrsRead]: that write already read the
  /// attributes again.
  void _readHeldBack({bool ownAttrsRead = false}) {
    final queue = _queueAgain, attrs = _attrsAgain && !ownAttrsRead;
    _queueAgain = _attrsAgain = false;
    if (queue) {
      _load();
    } else if (attrs) {
      setState(() => _attrsFor = null);
    }
  }

  @override
  void dispose() {
    _queueLanded.cancel();
    _attrsLanded.cancel();
    super.dispose();
  }

  void _resetForMember() {
    _queue = null; _loading = true; _notMigrated = false; _failure = null; _busy = false;
    _i = 0; _reviewed = 0; _attrs = null; _attrsFor = null; _attrsError = null;
    _queueAgain = _attrsAgain = false;
  }

  Future<void> _load() async {
    final session = _firstLoad.session;
    final read = ++_reads;
    setState(() => _loading = true);
    final q = await _svc.intelligenceReviewQueue(limit: 100);
    if (!mounted || !_firstLoad.isCurrent(session) || read != _reads) return;
    final error = q == null ? _svc.lastError : null;
    setState(() {
      // M19 · AW-12: "not migrated" only when the database says so; any other
      // failure is said, with Try again (it read "Apply migration 091").
      _notMigrated = q == null && CustomExerciseService.schemaAbsent(error);
      _failure = q == null && !_notMigrated
          ? (error ?? StateError('the review queue was not read'))
          : null;
      _loading = false; _queue = q ?? []; _i = 0;
      _attrs = null; _attrsFor = null; _attrsError = null;
    });
  }

  void _ensureAttrs(String id) {
    if (_attrsFor == id) return;
    _attrsFor = id; _attrs = null; _attrsError = null;
    final session = _firstLoad.session;
    final read = ++_attrReads;
    _svc.lastError = null;
    _svc.attributeReviewState(id).then((a) {
      if (mounted && _attrsFor == id && _firstLoad.isCurrent(session) &&
          read == _attrReads) {
        // M19 · AJ-3: a failed read spun for ever, with no retry and no
        // record; it is now said, recorded once, with Try again.
        final error = a == null
            ? (_svc.lastError ?? StateError('attribute_review_state answered nothing'))
            : null;
        if (error != null) reportError('IntelligenceReview.attributes', error);
        setState(() { _attrs = a; _attrsError = error; });
      }
    });
  }

  Future<void> _act(String exerciseId, String attribute, String status) async {
    final session = _firstLoad.session;
    setState(() => _busy = true);
    final owner = signedInUid();
    final ok = await _svc.reviewAttribute(exerciseId, attribute, status);
    // M27 · D-02: the other copies read the attributes again; this one does
    // below.
    if (ok) sayLanded(LandedData.intelligenceAttributes, owner, from: this);
    // M27 · REVIEW_B3 F5: nothing more on a screen that is gone (it read the
    // attributes again, as whoever was signed in by then).
    if (!mounted || !_firstLoad.isCurrent(session)) return; // another member now
    // M32 · OW-2 #7 (as M27R B1-F9): another account signed in while the
    // review was out, and this tree is not drawn again: nothing more is read
    // (it would go out as them) or said here.
    if (stoppedFor(owner, 'IntelligenceReview._act', 'review $attribute')) {
      // OW-2 fix 1: not busy for good when A comes back with no frame
      // between (A -> B -> A); no setState, so no frame for B, nothing said.
      if (mounted) _busy = false;
      return;
    }
    if (ok) { _attrsFor = null; _ensureAttrs(exerciseId); } // refresh state
    if (mounted) setState(() => _busy = false);
    if (mounted) _readHeldBack(ownAttrsRead: ok);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Action failed — check permissions / migration 091.')));
    }
  }

  Future<void> _finalize(String exerciseId) async {
    final session = _firstLoad.session;
    setState(() => _busy = true);
    _svc.lastError = null;
    final owner = signedInUid();
    final status = await _svc.finalizeIntelligence(exerciseId);
    // M27 · D-02: the other copies of the queue read it again; this one moves
    // on to the next profile below.
    if (status != null) {
      sayLanded(LandedData.intelligenceReview, owner, from: this);
    }
    // M19 · AJ-3: a failed Finalize stopped being busy and said nothing; it
    // is now said and recorded once, and the item does not advance.
    // M27 · REVIEW_B3 F5: recorded whether or not the screen is still open
    // (the service records nothing itself); said only on the open screen.
    final error = status == null
        ? (_svc.lastError ?? StateError('finalize_intelligence answered nothing'))
        : null;
    if (error != null) reportError('IntelligenceReview.finalize', error);
    if (!mounted || !_firstLoad.isCurrent(session)) return;
    // M32 · OW-2 #7: as after an attribute review (above). The error was
    // computed and recorded before this (M27T B3b-F1's order).
    if (stoppedFor(owner, 'IntelligenceReview._finalize', 'finalize this profile')) {
      if (mounted) _busy = false; // OW-2 fix 1: as after a review (above)
      return;
    }
    setState(() { _busy = false; if (status != null) { _reviewed++; _i++; _attrsFor = null; _attrs = null; _attrsError = null; } });
    _readHeldBack();
    if (error != null) {
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(couldntMessage('finalize this profile', error))));
    }
  }

  @override
  Widget build(BuildContext context) {
    // P0-FL-40/45a: the shared gate — only a role confirmed for THIS member
    // opens (or closes) the screen; unread → loading / failure notice.
    final gate = _firstLoad.gate(this, ref,
        title: 'Knowledge Review',
        allowedRoles: const {'admin', 'content_manager'},
        detail: 'Content tools stay closed until it loads.',
        deniedText: 'Admins & content managers only.',
        reset: _resetForMember,
        load: _load);
    if (gate != null) return gate;
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(backgroundColor: _bg, foregroundColor: _text,
        title: const Text('Knowledge Review', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18)),
        actions: [IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh_rounded), onPressed: _loading ? null : _load)]),
      // Kept up, busy, while Try again runs (SectionLoadFailure's contract).
      body: _failure != null
          ? Center(child: Padding(
              padding: const EdgeInsets.all(20),
              child: SectionLoadFailure(
                what: 'the review queue', error: _failure,
                busy: _loading, onRetry: _load, accent: _brand)))
          : _loading
          ? const Center(child: CircularProgressIndicator(color: _brand))
          : _notMigrated
              ? _banner('Apply migration 091 to enable per-attribute knowledge review.')
              : (_queue == null || _i >= _queue!.length)
                  ? _empty()
                  : _profile(_queue![_i]),
    );
  }

  Widget _banner(String m) => Center(child: Padding(padding: const EdgeInsets.all(28),
    child: Text(m, textAlign: TextAlign.center, style: const TextStyle(color: _muted, fontSize: 13))));

  Widget _empty() => Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
    const Icon(Icons.verified_rounded, color: _pass, size: 44), const SizedBox(height: 12),
    Text(_reviewed > 0 ? 'Queue cleared — ${countLabel(_reviewed, 'profile')} finalized 🎉' : 'No profiles awaiting review',
        style: const TextStyle(color: _text, fontSize: 16, fontWeight: FontWeight.w700)),
  ]));

  Widget _profile(Map<String, dynamic> p) {
    final id = p['exercise_id'] as String;
    _ensureAttrs(id);
    final attrs = _attrs;
    // M23 · H-09: a JSON-null confidence reaches here as null (091's
    // `(a.v)::int`); `as num` threw in build. A missing one sorts first, as
    // the lowest ("needs review"); its card already shows 0%.
    // M26 · W1 · M26-TRI-01: not `as num?` (a string threw in build); one that
    // is not a finite number sorts as a missing one (-1), recorded.
    num conf(MapEntry<String, dynamic> e) => finiteNumberOrNull(
            (e.value as Map)['confidence'], 'attribute_review_state.${e.key}.confidence') ??
        -1;
    // Read once each, not once per comparison.
    final entries = (attrs ?? {}).entries.toList();
    final confs = {for (final e in entries) e.key: conf(e)};
    entries.sort((a, b) => confs[a.key]!.compareTo(confs[b.key]!));
    return Column(children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 10, 16, 6), child: Row(children: [
        Text('${_i + 1} of ${_queue!.length}', style: const TextStyle(color: _muted, fontSize: 12, fontWeight: FontWeight.w700)),
        const Spacer(),
        Text('overall ${p['confidence'] ?? '—'}%  ·  ${p['low_conf_count'] ?? 0} to review',
            style: const TextStyle(color: _muted, fontSize: 12)),
      ])),
      Expanded(child: ListView(padding: const EdgeInsets.fromLTRB(16, 6, 16, 16), children: [
        Text(p['name']?.toString() ?? '—',
            style: const TextStyle(color: _text, fontSize: 22, fontWeight: FontWeight.w900)),
        Text('status: ${p['status'] ?? '—'}', style: const TextStyle(color: _muted, fontSize: 12)),
        const SizedBox(height: 14),
        if (_attrsError != null) SectionLoadFailure(
          what: "this profile's attributes", error: _attrsError, busy: false, accent: _brand,
          onRetry: () => setState(() { _attrsFor = null; _attrsError = null; }))
        else if (attrs == null) const Center(child: Padding(padding: EdgeInsets.all(20),
          child: CircularProgressIndicator(color: _brand)))
        else ...entries.map((e) => _attrCard(id, e.key, e.value as Map)),
      ])),
      _finalizeBar(id),
    ]);
  }

  Widget _attrCard(String id, String attr, Map state) {
    final conf = finiteNumberOrNull(
                state['confidence'], 'attribute_review_state.$attr.confidence')
            ?.toInt() ??
        0;
    final rs = state['review_status']?.toString() ?? 'pending';
    final c = conf >= 90 ? _pass : (conf >= 70 ? _warn : _fail);
    final resolved = rs == 'auto' || rs == 'approved';
    final rejected = rs == 'rejected' || rs == 'needs_edit';
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _panel, borderRadius: BorderRadius.circular(14),
        border: Border(left: BorderSide(
          color: resolved ? _pass : (rejected ? _fail : _warn), width: 3))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(attr.replaceAll('_', ' '),
              style: const TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w700))),
          Text('$conf%', style: TextStyle(color: c, fontSize: 13, fontWeight: FontWeight.w800)),
        ]),
        const SizedBox(height: 6),
        ClipRRect(borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(value: conf / 100, minHeight: 5, backgroundColor: _panel2, color: c)),
        const SizedBox(height: 8),
        Row(children: [
          _statusTag(rs),
          const Spacer(),
          if (rs == 'auto')
            const Text('auto-passed (high confidence)', style: TextStyle(color: _muted, fontSize: 10.5))
          else ...[
            _mini('Approve', _pass, () => _act(id, attr, 'approved')),
            const SizedBox(width: 6),
            _mini('Edit', _warn, () => _act(id, attr, 'needs_edit')),
            const SizedBox(width: 6),
            _mini('Reject', _fail, () => _act(id, attr, 'rejected')),
          ],
        ]),
      ]),
    );
  }

  Widget _statusTag(String rs) {
    final col = switch (rs) {
      'auto' || 'approved' => _pass, 'rejected' || 'needs_edit' => _fail, _ => _warn,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: col.withValues(alpha: 0.16), borderRadius: BorderRadius.circular(8)),
      child: Text(rs, style: TextStyle(color: col, fontSize: 10, fontWeight: FontWeight.w800)),
    );
  }

  Widget _mini(String label, Color col, VoidCallback onTap) => GestureDetector(
    onTap: _busy ? null : onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(color: col.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(8),
          border: Border.all(color: col.withValues(alpha: 0.4))),
      child: Text(label, style: TextStyle(color: col, fontSize: 11, fontWeight: FontWeight.w800)),
    ),
  );

  Widget _finalizeBar(String id) => Container(
    padding: EdgeInsets.fromLTRB(12, 10, 12, 12 + MediaQuery.of(context).padding.bottom),
    decoration: const BoxDecoration(color: _panel2),
    child: Row(children: [
      Expanded(child: GestureDetector(
        onTap: _busy ? null : () => _finalize(id),
        child: Container(
          alignment: Alignment.center, padding: const EdgeInsets.symmetric(vertical: 13),
          decoration: BoxDecoration(color: _brand, borderRadius: BorderRadius.circular(12)),
          child: const Text('Finalize profile', style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800)),
        ),
      )),
    ]),
  );
}
