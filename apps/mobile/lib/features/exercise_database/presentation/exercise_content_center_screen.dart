// Exercise Content Management Center — admin / content-manager tool for driving
// the global `exercises` library to content-completeness. Shows live per-field
// completion and runs the bulk AI enricher (enrich-exercise-content) in a loop,
// streaming progress. Access-gated: role must be admin or content_manager.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show FunctionException;
import '../data/custom_exercise_service.dart';
import '../../../core/identity/landed_writes.dart';
import '../../dashboard/domain/still_reading.dart'
    show signedInUid, stillSignedIn, stoppedFor;
import '../../../core/widgets/role_gate.dart';
import '../../../core/router/app_router.dart' show kQaToolingEnabled;
import '../../../core/utils/count_label.dart';
import '../../../core/utils/finite_number.dart';
import '../../../core/observability/app_failure.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';

const _bg     = Color(0xFF0A0A0B);
const _panel2 = Color(0xFF1B1526);
const _brand  = Color(0xFFB76DFF);
const _text   = Color(0xFFEDE7F3);
const _muted  = Color(0xFF9A93A6);
const _pass   = Color(0xFF10B981);
const _warn   = Color(0xFFF59E0B);
const _fail   = Color(0xFFEF4444);

class ExerciseContentCenterScreen extends ConsumerStatefulWidget {
  const ExerciseContentCenterScreen({super.key});
  @override
  ConsumerState<ExerciseContentCenterScreen> createState() => _State();
}

class _State extends ConsumerState<ExerciseContentCenterScreen> {
  final _svc = CustomExerciseService();
  int _total = 0;
  Map<String, int> _filled = {};
  Map<String, dynamic>? _pipeline; // lifecycle counts (null = migration 083 absent)
  Map<String, dynamic>? _cert;     // per-module certified counts (null = 084 absent)
  Map<String, dynamic>? _graph;    // movement graph stats (null = 085 absent)
  Map<String, dynamic>? _intel;    // intelligence-layer coverage (null = 087 absent)
  bool _graphBusy = false;
  bool _intelBusy = false;
  bool _loading = true;
  // OW-2 fix round 2 (UX F1): whether this member's figures have been read
  // once; a first read stopped by an account switch is "not loaded" (no
  // zeros drawn as figures) and is read again at the next build.
  bool _figuresRead = false;
  bool _readAgain = false;
  // M18 · AW-12: the library read failed — said, not drawn as 0% / complete.
  Object? _statsError;
  // M19 · AJ-4: a section's summary that FAILED to load (not "not migrated").
  Object? _pipelineError, _certError, _graphError, _intelError;
  bool _running = false;
  bool _stop = false;
  final List<String> _log = [];

  static const _labels = <String, String>{
    'image_url': 'Cover images',
    'video': 'Demo videos',
    'instructions': 'Instructions',
    'coaching_cues': 'Coaching cues',
    'common_mistakes': 'Common mistakes',
    'beginner_modification': 'Beginner modification',
    'advanced_progression': 'Advanced progression',
    'alternatives': 'Alternatives',
    'ai_ready': 'AI-ready',
  };

  // P0-FL-45a: the content-only read starts once the gate has confirmed this
  // member's role (see build), not in initState before the role is known;
  // what it loaded belongs to that member. The next member starts from
  // nothing, a running batch loop stops, and late answers are dropped.
  final _firstLoad = RoleConfirmedLoad();

  /// M27 · D-02: an enrichment batch, a rebuild or a seed made by another
  /// copy of this screen (one that may be gone: closed, or an account switch
  /// A -> B -> A) reads the figures again when it lands. Before the gate has
  /// let the member in there is nothing to read again: the first read comes
  /// after it.
  late final StreamSubscription<void> _landed;

  /// M27 · D-02: numbers each read; only the newest is applied (the first
  /// read can still be out when a write lands).
  int _reads = 0;

  @override
  void initState() {
    super.initState();
    _landed = onLanded(LandedData.contentCenter, () {
      if (mounted && _firstLoad.started) _refresh();
    }, self: this);
  }

  @override
  void dispose() {
    _landed.cancel();
    super.dispose();
  }

  void _resetForMember() {
    _total = 0; _filled = {}; _pipeline = null; _cert = null; _graph = null;
    _intel = null; _graphBusy = false; _intelBusy = false; _loading = true;
    _figuresRead = false; _readAgain = false;
    _statsError = null;
    _pipelineError = null; _certError = null; _graphError = null; _intelError = null;
    _running = false; _stop = true; _log.clear();
  }

  Future<void> _refresh() async {
    // M27 · REVIEW_B3 F4: a screen that is gone reads nothing (its setState
    // threw "called after dispose()": a batch, rebuild or seed answered after
    // it closed). The enrichment loops stop on their own `mounted` (below).
    if (!mounted) return;
    _readAgain = false; // this is the read again
    final session = _firstLoad.session;
    final owner = signedInUid();
    // M32 · OW-2 #8: after every step, not once at the end: another account
    // signed in while one was out, and the next would go out as them (even
    // after the frame that unmounted this screen).
    final read = ++_reads;
    bool left() {
      if (!stoppedFor(owner, 'ExerciseContentCenterScreen.refresh',
          'read the content figures')) {
        return false;
      }
      // OW-2 fix 1: not loading for good when A comes back with no frame
      // between (A -> B -> A); no setState, so no frame for B, nothing said.
      // OW-2 fix round 2 (UX F1): a stopped FIRST read is not figures —
      // still loading, read again at the next build (for whoever it admits).
      if (mounted && read == _reads) {
        if (_figuresRead) {
          _loading = false;
        } else {
          _readAgain = true;
        }
      }
      return true;
    }
    setState(() => _loading = true);
    try {
      final s = await _svc.exerciseContentStats();
      if (left()) return;
      final (p, pErr) = await _optional(_svc.contentPipelineStats);
      if (left()) return;
      final (cert, cErr) = await _optional(_svc.certificationSummary);
      if (left()) return;
      final (graph, gErr) = await _optional(_svc.movementGraphStats);
      if (left()) return;
      final (intel, iErr) = await _optional(_svc.intelligenceStats);
      if (left()) return;
      if (!mounted || !_firstLoad.isCurrent(session) || read != _reads) return;
      for (final (origin, e) in [('pipeline', pErr), ('certification', cErr),
          ('graph', gErr), ('intelligence', iErr)]) {
        if (e != null) reportError('ExerciseContentCenterScreen.$origin', e);
      }
      setState(() {
        _total = s.total; _filled = s.filled; _pipeline = p; _cert = cert;
        _graph = graph; _intel = intel; _loading = false; _statsError = null;
        _figuresRead = true;
        _pipelineError = pErr; _certError = cErr; _graphError = gErr; _intelError = iErr;
      });
    } catch (e, st) {
      // OW-2 fix round 2 (security note 4): a read that failed after another
      // account signed in is neither drawn nor logged into this tree.
      if (left()) return;
      if (!mounted || !_firstLoad.isCurrent(session) || read != _reads) return;
      reportError('ExerciseContentCenterScreen.refresh', e, st);
      setState(() { _loading = false; _statsError = e; });
      _addLog('Failed to load stats.');
    }
  }

  // M19 · AJ-4: these summaries answer null for ANY failure, and null was
  // read as "not migrated" — a timeout told an admin to apply a migration
  // that is applied. The banner is now kept for the database saying the
  // function is not there (`schemaAbsent`); the error of any other failure is
  // returned with the null, to be recorded and said with Try again.
  Future<(Map<String, dynamic>?, Object?)> _optional(
      Future<Map<String, dynamic>?> Function() read) async {
    _svc.lastError = null;
    final v = await read();
    final e = v == null ? _svc.lastError : null;
    return (v, e == null || CustomExerciseService.schemaAbsent(e) ? null : e);
  }

  /// "Couldn't load [what]" in place of one section, with Try again.
  Widget _sectionFailure(String what, Object? error) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: SectionLoadFailure(what: what, error: error, busy: _loading, onRetry: _refresh,
        accent: _brand, textColor: _text, mutedColor: _muted));

  /// A failed rebuild: the migration line only when the database says the
  /// function is not there; any other failure is recorded and said.
  String _rebuildFailed(String origin, String doWhat, String absentLine) {
    final e = _svc.lastError;
    if (e == null || CustomExerciseService.schemaAbsent(e)) return absentLine;
    reportError('ExerciseContentCenterScreen.$origin', e);
    return '✗ ${couldntMessage(doWhat, e)}';
  }

  /// M23 · H-08: a failed enrichment batch — what could not be done, the
  /// house next step, and the HTTP status the function answered (a server
  /// fact). It no longer asserts a cause ("check ANTHROPIC_API_KEY") it does
  /// not know. Recorded.
  String _batchFailed(String origin, String doWhat) {
    final e = _svc.lastError;
    if (e != null) reportError('ExerciseContentCenterScreen.$origin', e);
    final status = e is FunctionException ? ' (HTTP ${e.status})' : '';
    return '✗ ${couldntMessage(doWhat, e)}$status';
  }

  double _score() {
    if (_total == 0 || _filled.isEmpty) return 0;
    final keys = _labels.keys.where((k) => k != 'ai_ready');
    final sum = keys.fold<double>(0, (a, k) => a + (_filled[k] ?? 0) / _total);
    return sum / keys.length;
  }

  /// Adds a log line — unless it belongs to [session] and that member is no
  /// longer admitted (P0-FL-45a).
  void _addLog(String s, {int? session}) {
    if (!mounted) return;
    if (session != null && !_firstLoad.isCurrent(session)) return;
    setState(() => _log.insert(0, s));
  }

  Future<void> _enrichAll() async {
    if (_running) return;
    final session = _firstLoad.session;
    final owner = signedInUid();
    void log(String s) => _addLog(s, session: session);
    setState(() { _running = true; _stop = false; _log.clear(); });
    log('Starting AI content enrichment…');
    var totalUpdated = 0;
    var guard = 0; // safety cap: 601 stubs / ~15 per batch ≈ 45 batches
    // M27 · REVIEW_B3 F4: no further batch once the screen has closed (it
    // stopped there before, on the throw in `_refresh`).
    // M32 · OW-2 #8: nor once another account has signed in (`isCurrent`
    // lags the auth client until the next build): the next paid batch would
    // go out as them.
    while (mounted && !_stop && guard < 80 && _firstLoad.isCurrent(session) &&
        stillSignedIn(owner)) {
      guard++;
      _svc.lastError = null;
      final r = await _svc.enrichExerciseContent(limit: 15);
      // M27 · D-02: the other copies read the figures again; this one does
      // below.
      if (r != null) sayLanded(LandedData.contentCenter, owner, from: this);
      if (!_firstLoad.isCurrent(session)) return; // another member now
      // M32 · OW-2 #8 (as M27R B1-F9): nothing more read or said for an
      // account that is no longer signed in.
      if (stoppedFor(owner, 'ExerciseContentCenterScreen.enrichContent',
          'enrich with AI')) {
        // OW-2 fix 1: not running for good when A comes back with no frame
        // between (A -> B -> A); no setState, so no frame for B, nothing said.
        if (mounted) _running = false;
        return;
      }
      if (r == null) {
        log(_batchFailed('enrichContent', 'enrich with AI'));
        break;
      }
      totalUpdated += r.updated;
      log('Batch $guard: +${r.updated} enriched'
          '${r.failed > 0 ? ' · ${r.failed} failed' : ''} · ${countLabel(r.remaining, 'stub')} left');
      await _refresh();
      // M23 · H-11: a batch where nothing was enriched and items failed
      // ends the run too (it went round up to 80 times).
      if (r.remaining == 0 || (r.updated == 0 && r.failed == 0) ||
          (r.updated == 0 && r.failed > 0)) {
        break;
      }
    }
    if (!_firstLoad.isCurrent(session)) return;
    if (stoppedFor(owner, 'ExerciseContentCenterScreen.enrichContent',
        'enrich with AI')) {
      if (mounted) _running = false; // OW-2 fix 1: as in the loop
      return;
    }
    log(_stop ? 'Stopped — $totalUpdated enriched this run.'
                  : 'Done — ${countLabel(totalUpdated, 'exercise')} enriched this run.');
    if (mounted) setState(() => _running = false);
  }

  @override
  Widget build(BuildContext context) {
    // P0-FL-40/45a: the shared gate — only a role confirmed for THIS member
    // opens (or closes) the screen; unread → loading / failure notice.
    final gate = _firstLoad.gate(this, ref,
        title: 'Content Center',
        allowedRoles: const {'admin', 'content_manager'},
        detail: 'Content tools stay closed until it loads.',
        deniedText: 'Admins & content managers only.',
        reset: _resetForMember,
        load: _refresh);
    if (gate != null) return gate;
    // OW-2 fix round 2 (UX F1): the gate admitted the same member again with
    // no reset (A -> B -> A, no frame between); their stopped first read is
    // read again, as them, after this frame.
    if (_readAgain) {
      _readAgain = false;
      final s = _firstLoad.session;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _firstLoad.isCurrent(s)) _refresh();
      });
    }

    final stubs = _total - (_filled['instructions'] ?? 0);
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _bg, foregroundColor: _text,
        title: const Text('Content Center',
            style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18)),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: _loading || _running ? null : _refresh),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: _brand))
          // review_final FL-5: not while an enrichment run is going — its Stop
          // lives in the normal view (the figures there are the last read).
          : _statsError != null && !_running
          ? ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 40), children: [
              SectionLoadFailure(
                what: 'the library stats',
                error: _statsError,
                busy: _loading,
                onRetry: _refresh,
                accent: _brand,
                textColor: _text,
                mutedColor: _muted),
              const SizedBox(height: 20),
              const Text('ACTIVITY LOG',
                  style: TextStyle(color: _muted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
              const SizedBox(height: 10),
              _logPanel(),
            ])
          : ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 40), children: [
              _scoreCard(stubs),
              const SizedBox(height: 16),
              _pipelineStrip(),
              _actions(stubs),
              const SizedBox(height: 20),
              const Text('CONTENT COMPLETION',
                  style: TextStyle(color: _muted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
              const SizedBox(height: 10),
              ..._labels.entries.map((e) => _metricRow(e.value, _filled[e.key] ?? 0)),
              const SizedBox(height: 20),
              _certSection(),
              _graphSection(),
              _intelSection(),
              const Text('ACTIVITY LOG',
                  style: TextStyle(color: _muted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
              const SizedBox(height: 10),
              _logPanel(),
            ]),
    );
  }

  // Lifecycle counts + the review-queue entry (needs migration 083).
  Widget _pipelineStrip() {
    final p = _pipeline;
    // M26 · W1 · M26-TRI-01: the summaries' figures are read as every RPC
    // number is (NUM-08), not `as num?` (a string threw in build).
    int c(String k) =>
        finiteNumberOrNull(p?[k], 'exercise_content_stats.$k')?.toInt() ?? 0;
    final queue = c('ai_generated') + c('under_review') + c('needs_revision');
    // M19 · AJ-4: a failed read is said, and the queue stays reachable (the
    // queue screen says its own state).
    if (p == null && _pipelineError != null) {
      return Column(children: [
        _sectionFailure('the editorial pipeline', _pipelineError),
        _queueEntry('—', false),
      ]);
    }
    if (p == null) {
      return Container(
        margin: const EdgeInsets.only(bottom: 16),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: _panel2, borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _warn.withValues(alpha: 0.35))),
        child: const Row(children: [
          Icon(Icons.build_circle_outlined, color: _warn, size: 16),
          SizedBox(width: 8),
          Expanded(child: Text('Editorial pipeline off — apply migration 083 to enable review workflow.',
              style: TextStyle(color: _muted, fontSize: 12))),
        ]),
      );
    }
    Widget chip(String label, int n, Color col) => Container(
      margin: const EdgeInsets.only(right: 6, bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(color: col.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(20)),
      child: Text('$label $n', style: TextStyle(color: col, fontSize: 11, fontWeight: FontWeight.w700)),
    );
    return Column(children: [
      Wrap(children: [
        chip('Published', c('published'), _pass),
        chip('Approved', c('approved'), _pass),
        chip('Review', c('under_review') + c('ai_generated'), _warn),
        chip('Revise', c('needs_revision'), _fail),
        chip('Draft', c('draft'), _muted),
        chip('AI-certified', c('ai_certified'), _brand),
      ]),
      const SizedBox(height: 8),
      _queueEntry('$queue', queue > 0),
    ]);
  }

  // The way into the review queue; [count] is '—' when it is unknown.
  Widget _queueEntry(String count, bool attention) =>
      GestureDetector(
        onTap: () => context.push('/content-review'),
        child: Container(
          margin: const EdgeInsets.only(bottom: 16),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(12)),
          child: Row(children: [
            const Icon(Icons.reviews_rounded, color: _brand, size: 18),
            const SizedBox(width: 10),
            Expanded(child: Text('Review Queue',
                style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w700))),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
              decoration: BoxDecoration(
                color: attention ? _warn.withValues(alpha: 0.18) : _bg,
                borderRadius: BorderRadius.circular(20)),
              child: Text(count, style: TextStyle(
                  color: attention ? _warn : _muted, fontSize: 12, fontWeight: FontWeight.w800))),
            const SizedBox(width: 6),
            const Icon(Icons.chevron_right_rounded, color: _muted, size: 18),
          ]),
        ),
      );

  Widget _scoreCard(int stubs) {
    final score = _score();
    final c = score >= 0.9 ? _pass : (score >= 0.4 ? _warn : _fail);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: [c.withValues(alpha: 0.20), _panel2],
            begin: Alignment.topLeft, end: Alignment.bottomRight),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.withValues(alpha: 0.45)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('LIBRARY CONTENT QUALITY',
            style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w800, letterSpacing: 1.4)),
        const SizedBox(height: 6),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text('${(score * 100).toStringAsFixed(0)}%',
              style: TextStyle(color: c, fontSize: 40, fontWeight: FontWeight.w900, height: 1)),
          const SizedBox(width: 12),
          Padding(padding: const EdgeInsets.only(bottom: 6),
            child: Text('${countLabel(_total, 'exercise')} · $stubs need content',
                style: const TextStyle(color: _muted, fontSize: 12, fontWeight: FontWeight.w600))),
        ]),
      ]),
    );
  }

  Widget _actions(int stubs) {
    return Row(children: [
      Expanded(child: GestureDetector(
        onTap: _running || stubs == 0 ? null : _enrichAll,
        child: Opacity(opacity: (_running || stubs == 0) ? 0.5 : 1, child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14),
          alignment: Alignment.center,
          decoration: BoxDecoration(color: _brand, borderRadius: BorderRadius.circular(14)),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            if (_running)
              const SizedBox(width: 16, height: 16,
                  child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
            else
              const Icon(Icons.auto_awesome_rounded, color: Colors.white, size: 18),
            const SizedBox(width: 8),
            Text(_running ? 'Enriching…' : (stubs == 0 ? 'Library complete' : 'Enrich $stubs with AI'),
                style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800)),
          ]),
        )),
      )),
      if (_running) ...[
        const SizedBox(width: 10),
        GestureDetector(
          onTap: () => setState(() => _stop = true),
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: _panel2, borderRadius: BorderRadius.circular(14),
              border: Border.all(color: _fail.withValues(alpha: 0.4))),
            child: const Icon(Icons.stop_rounded, color: _fail, size: 20)),
        ),
      ],
    ]);
  }

  // How many exercises each platform module can safely consume (view 084).
  Widget _certSection() {
    final c = _cert;
    if (c == null) {
      return _certError != null
          ? _sectionFailure('the certification summary', _certError)
          : const SizedBox.shrink();
    }
    int v(String k) =>
        finiteNumberOrNull(c[k], 'certification_summary.$k')?.toInt() ?? 0;
    final avg =
        finiteNumberOrNull(c['avg_overall'], 'certification_summary.avg_overall') ??
            0;
    const modules = <String, String>{
      'workout_builder': 'Workout Builder',
      'program_generator': 'Program Generator',
      'ai_coach': 'AI Coach',
      'self_guided': 'Self-Guided',
      'coach_guided': 'Coach-Guided',
      'marketplace': 'Marketplace',
      'premium_content': 'Premium Content',
      'voice_coaching': 'Voice Coaching',
      'wearables': 'Wearables',
    };
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('MODULE CERTIFICATION',
            style: TextStyle(color: _muted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
        const Spacer(),
        Text('avg ${avg.toStringAsFixed(0)}/100',
            style: const TextStyle(color: _brand, fontSize: 12, fontWeight: FontWeight.w800)),
      ]),
      const SizedBox(height: 4),
      const Text('Exercises each module can safely use — the single source of truth.',
          style: TextStyle(color: _muted, fontSize: 11)),
      const SizedBox(height: 10),
      ...modules.entries.map((e) => _metricRow(e.value, v(e.key))),
      const SizedBox(height: 20),
    ]);
  }

  // Movement Intelligence Engine — graph shape + rebuild-from-data control.
  Widget _graphSection() {
    final g = _graph;
    Future<void> rebuild() async {
      final session = _firstLoad.session;
      final owner = signedInUid();
      setState(() => _graphBusy = true);
      _svc.lastError = null;
      final r = await _svc.rebuildMovementGraph();
      // M27 · D-02: the other copies read the figures again; this one does
      // below (whatever the answer, as it does).
      sayLanded(LandedData.contentCenter, owner, from: this);
      if (!_firstLoad.isCurrent(session)) return; // another member now
      // M32 · OW-2 #8: as in _enrichAll.
      if (stoppedFor(owner, 'ExerciseContentCenterScreen.rebuildGraph',
          'rebuild the movement graph')) {
        if (mounted) _graphBusy = false; // OW-2 fix 1: as in _enrichAll
        return;
      }
      _addLog(r == null
          ? _rebuildFailed('rebuildGraph', 'rebuild the movement graph',
              '✗ Graph rebuild failed — apply migration 085 (MIE).')
          : 'Movement graph rebuilt — ${r['nodes']} node${r['nodes'] == 1 ? '' : 's'} · ${r['edges']} edge${r['edges'] == 1 ? '' : 's'}.');
      await _refresh();
      if (mounted && _firstLoad.isCurrent(session)) setState(() => _graphBusy = false);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('MOVEMENT INTELLIGENCE ENGINE',
            style: TextStyle(color: _muted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
        const Spacer(),
        GestureDetector(
          onTap: _graphBusy ? null : rebuild,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(10),
                border: Border.all(color: _brand.withValues(alpha: 0.3))),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (_graphBusy)
                const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(color: _brand, strokeWidth: 2))
              else
                const Icon(Icons.hub_rounded, color: _brand, size: 13),
              const SizedBox(width: 6),
              const Text('Rebuild', style: TextStyle(color: _brand, fontSize: 11, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      ]),
      const SizedBox(height: 10),
      if (g == null && _graphError != null)
        _sectionFailure('the movement graph', _graphError)
      else if (g == null)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _warn.withValues(alpha: 0.35))),
          child: const Row(children: [
            Icon(Icons.hub_outlined, color: _warn, size: 16), SizedBox(width: 8),
            Expanded(child: Text('Graph offline — apply migration 085, then Rebuild to derive it from exercise data.',
                style: TextStyle(color: _muted, fontSize: 12))),
          ]),
        )
      else ...[
        Row(children: [
          Expanded(child: _statTile('Nodes', '${g['nodes'] ?? 0}')),
          const SizedBox(width: 8),
          Expanded(child: _statTile('Edges', '${g['edges'] ?? 0}')),
          const SizedBox(width: 8),
          Expanded(child: _statTile('Pending', '${g['edges_pending'] ?? 0}')),
        ]),
        const SizedBox(height: 8),
        _graphBreakdown('Relationships', g['edges_by_type']),
        const SizedBox(height: 8),
        GestureDetector(
          onTap: _graphBusy ? null : () async {
            final session = _firstLoad.session;
            final owner = signedInUid();
            setState(() => _graphBusy = true);
            _svc.lastError = null;
            final r = await _svc.seedWarmupLibrary();
            // M27 · D-02: as after a rebuild (above).
            sayLanded(LandedData.contentCenter, owner, from: this);
            if (!_firstLoad.isCurrent(session)) return; // another member now
            // M32 · OW-2 #8: as in _enrichAll.
            if (stoppedFor(owner, 'ExerciseContentCenterScreen.seedWarmup',
                'seed warm-up library')) {
              if (mounted) _graphBusy = false; // OW-2 fix 1: as in _enrichAll
              return;
            }
            // M23 · H-08: the migration line only when the database says the
            // function is not there; any other failure is said and recorded.
            _addLog(r == null
                ? _rebuildFailed('seedWarmup', 'seed warm-up library',
                    '✗ Warm-up seed failed — apply migrations 085 + 088.')
                : 'Warm-up library seeded — ${r['warmup_edges']} mobility/activation edges.');
            await _refresh();
            if (mounted && _firstLoad.isCurrent(session)) setState(() => _graphBusy = false);
          },
          child: Container(
            width: double.infinity, alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(vertical: 10),
            decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(10)),
            child: const Text('Seed warm-up library',
                style: TextStyle(color: _brand, fontSize: 12, fontWeight: FontWeight.w700)),
          ),
        ),
      ],
      const SizedBox(height: 20),
    ]);
  }

  // MIE Phase 2 — deterministic programming-intelligence layer coverage.
  Widget _intelSection() {
    final n = _intel;
    Future<void> rebuild() async {
      final session = _firstLoad.session;
      final owner = signedInUid();
      setState(() => _intelBusy = true);
      _svc.lastError = null;
      final r = await _svc.rebuildExerciseIntelligence();
      // M27 · D-02: as after a graph rebuild (above).
      sayLanded(LandedData.contentCenter, owner, from: this);
      if (!_firstLoad.isCurrent(session)) return; // another member now
      // M32 · OW-2 #8: as in _enrichAll.
      if (stoppedFor(owner, 'ExerciseContentCenterScreen.rebuildIntelligence',
          'rebuild the intelligence layer')) {
        if (mounted) _intelBusy = false; // OW-2 fix 1: as in _enrichAll
        return;
      }
      _addLog(r == null
          ? _rebuildFailed('rebuildIntelligence', 'rebuild the intelligence layer',
              '✗ Intelligence rebuild failed — apply migration 087 (MIE Phase 2).')
          : 'Intelligence profiles derived — ${r['profiles']} ${r['profiles'] == 1 ? 'exercise' : 'exercises'}.');
      await _refresh();
      if (mounted && _firstLoad.isCurrent(session)) setState(() => _intelBusy = false);
    }
    int v(String k) =>
        finiteNumberOrNull(n?[k], 'intelligence_stats.$k')?.toInt() ?? 0;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        const Text('PROGRAMMING INTELLIGENCE',
            style: TextStyle(color: _muted, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
        const Spacer(),
        GestureDetector(
          onTap: _intelBusy ? null : rebuild,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(10),
                border: Border.all(color: _brand.withValues(alpha: 0.3))),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              if (_intelBusy)
                const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(color: _brand, strokeWidth: 2))
              else
                const Icon(Icons.insights_rounded, color: _brand, size: 13),
              const SizedBox(width: 6),
              const Text('Rebuild', style: TextStyle(color: _brand, fontSize: 11, fontWeight: FontWeight.w700)),
            ]),
          ),
        ),
      ]),
      const SizedBox(height: 4),
      const Text('Deterministic scoring metadata the AI Coach & builders decide from.',
          style: TextStyle(color: _muted, fontSize: 11)),
      const SizedBox(height: 10),
      if (n == null && _intelError != null)
        _sectionFailure('the intelligence layer', _intelError)
      else if (n == null)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _warn.withValues(alpha: 0.35))),
          child: const Row(children: [
            Icon(Icons.insights_outlined, color: _warn, size: 16), SizedBox(width: 8),
            Expanded(child: Text('Intelligence layer offline — apply migration 087, then Rebuild.',
                style: TextStyle(color: _muted, fontSize: 12))),
          ]),
        )
      else ...[
        Row(children: [
          Expanded(child: _statTile('Profiled', '${v('profiled')} / ${v('total_exercises')}')),
          const SizedBox(width: 8),
          Expanded(child: _statTile('Engine-ready', '${v('engine_ready')}')),
          const SizedBox(width: 8),
          Expanded(child: _statTile('Avg conf', finiteNumberOrNull(n['avg_confidence'], 'intelligence_stats.avg_confidence')?.toStringAsFixed(0) ?? '—')),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 6, runSpacing: 6, children: [
          _pill('AI drafted', v('ai_generated'), _warn),
          _pill('Under review', v('under_review'), _warn),
          _pill('Approved', v('approved'), _pass),
          _pill('Derived draft', v('draft'), _muted),
        ]),
        const SizedBox(height: 8),
        // AI-enrich full profiles (Phase 2b) — loops the edge fn; lands for review.
        GestureDetector(
          onTap: _intelBusy ? null : () async {
            final session = _firstLoad.session;
            final owner = signedInUid();
            void log(String s) => _addLog(s, session: session);
            setState(() => _intelBusy = true);
            log('Starting AI knowledge enrichment…');
            var total = 0; var guard = 0;
            // M27 · REVIEW_B3 F4: as in _enrichAll, none once it has closed.
            // M32 · OW-2 #8: nor once another account has signed in, as in
            // _enrichAll.
            while (mounted && guard < 80 && _firstLoad.isCurrent(session) &&
                stillSignedIn(owner)) {
              guard++;
              _svc.lastError = null;
              final r = await _svc.enrichExerciseIntelligence(limit: 10);
              // M27 · D-02: as after a content batch (_enrichAll).
              if (r != null) sayLanded(LandedData.contentCenter, owner, from: this);
              if (!_firstLoad.isCurrent(session)) return; // another member now
              if (stoppedFor(owner,
                  'ExerciseContentCenterScreen.enrichIntelligence',
                  'AI-enrich full profiles')) {
                if (mounted) _intelBusy = false; // OW-2 fix 1: as in _enrichAll
                return;
              }
              if (r == null) { log(_batchFailed('enrichIntelligence', 'AI-enrich full profiles')); break; } // M23 · H-08
              total += r.updated;
              log('Batch $guard: +${r.updated} profiled${r.failed > 0 ? ' · ${r.failed} failed' : ''} · ${countLabel(r.remaining, 'draft')} left');
              await _refresh();
              // M23 · H-11: nothing enriched and items failed ends the run.
              if (r.remaining == 0 || (r.updated == 0 && r.failed == 0) ||
                  (r.updated == 0 && r.failed > 0)) {
                break;
              }
            }
            if (!_firstLoad.isCurrent(session)) return;
            if (stoppedFor(owner,
                'ExerciseContentCenterScreen.enrichIntelligence',
                'AI-enrich full profiles')) {
              if (mounted) _intelBusy = false; // OW-2 fix 1: as in _enrichAll
              return;
            }
            log('AI knowledge enrichment done — ${countLabel(total, 'profile')} drafted for review.');
            if (mounted) setState(() => _intelBusy = false);
          },
          child: Container(
            width: double.infinity, alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(vertical: 11),
            decoration: BoxDecoration(color: _brand.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(10), border: Border.all(color: _brand.withValues(alpha: 0.4))),
            child: const Text('AI-enrich full profiles',
                style: TextStyle(color: _brand, fontSize: 13, fontWeight: FontWeight.w800)),
          ),
        ),
        const SizedBox(height: 8),
        GestureDetector(
          onTap: () => context.push('/knowledge-review'),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              const Icon(Icons.reviews_rounded, color: _brand, size: 18),
              const SizedBox(width: 10),
              const Expanded(child: Text('Knowledge Review — certify AI profiles per-attribute',
                  style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w700))),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(
                  color: (v('ai_generated') + v('under_review')) > 0 ? _warn.withValues(alpha: 0.18) : _bg,
                  borderRadius: BorderRadius.circular(20)),
                child: Text('${v('ai_generated') + v('under_review')}',
                    style: TextStyle(color: (v('ai_generated') + v('under_review')) > 0 ? _warn : _muted,
                        fontSize: 12, fontWeight: FontWeight.w800))),
              const SizedBox(width: 6),
              const Icon(Icons.chevron_right_rounded, color: _muted, size: 18),
            ]),
          ),
        ),
        const SizedBox(height: 8),
        // REL-3: debug/profile only. The route itself is unregistered in a
        // release build, so an ungated tile here would navigate to nothing.
        if (kQaToolingEnabled) GestureDetector(
          onTap: () => context.push('/mie-debugger'),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(12)),
            child: Row(children: [
              const Icon(Icons.bug_report_rounded, color: _brand, size: 18),
              const SizedBox(width: 10),
              const Expanded(child: Text('MIE Debugger — inspect decision traces',
                  style: TextStyle(color: _text, fontSize: 14, fontWeight: FontWeight.w700))),
              const Icon(Icons.chevron_right_rounded, color: _muted, size: 18),
            ]),
          ),
        ),
      ],
      const SizedBox(height: 20),
    ]);
  }

  Widget _pill(String label, int n, Color col) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(color: col.withValues(alpha: 0.14), borderRadius: BorderRadius.circular(20)),
    child: Text('$label $n', style: TextStyle(color: col, fontSize: 11, fontWeight: FontWeight.w700)),
  );

  Widget _statTile(String label, String value) => Container(
    padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 10),
    decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(12)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(value, style: const TextStyle(color: _text, fontSize: 18, fontWeight: FontWeight.w900)),
      const SizedBox(height: 2),
      Text(label.toUpperCase(),
          style: const TextStyle(color: _muted, fontSize: 8, fontWeight: FontWeight.w700, letterSpacing: .6)),
    ]),
  );

  Widget _graphBreakdown(String label, dynamic map) {
    if (map is! Map || map.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(spacing: 6, runSpacing: 6, children: [
        for (final e in map.entries)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(color: _panel2, borderRadius: BorderRadius.circular(8)),
            child: Text('${e.key.toString().replaceAll('_', ' ').toLowerCase()} ${e.value}',
                style: const TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w600)),
          ),
      ]),
    );
  }

  Widget _metricRow(String label, int count) {
    final frac = _total == 0 ? 0.0 : count / _total;
    final c = frac >= 0.95 ? _pass : (frac >= 0.4 ? _warn : _fail);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(children: [
        SizedBox(width: 150, child: Text(label,
            style: const TextStyle(color: _text, fontSize: 13, fontWeight: FontWeight.w600))),
        Expanded(child: ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: LinearProgressIndicator(
            value: frac, minHeight: 7, backgroundColor: _panel2, color: c),
        )),
        const SizedBox(width: 10),
        SizedBox(width: 78, child: Text('$count / $_total',
            textAlign: TextAlign.right,
            style: TextStyle(color: c, fontSize: 12, fontWeight: FontWeight.w700))),
      ]),
    );
  }

  Widget _logPanel() {
    return Container(
      height: 160,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF07060B), borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _panel2)),
      child: _log.isEmpty
          ? const Center(child: Text('No enrichment runs yet',
              style: TextStyle(color: _muted, fontSize: 12)))
          : ListView.builder(
              itemCount: _log.length,
              itemBuilder: (_, i) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(_log[i], style: const TextStyle(
                    color: Color(0xFF9FE8C4), fontSize: 11, fontFamily: 'monospace')),
              )),
    );
  }
}
