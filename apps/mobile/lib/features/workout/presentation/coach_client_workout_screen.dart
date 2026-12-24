import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../domain/workout_day.dart';
import '../domain/workout_provider.dart';
import '../../../core/widgets/chip_strip.dart';
import '../../../core/widgets/named_icon_button.dart';
import 'widgets/section_load_failure.dart';

// ── Palette ───────────────────────────────────────────────────────────────────
const _bg      = Color(0xFF030303);
const _card    = Color(0xFF0E0B16);
const _border  = Color(0xFF1A1020);
const _brand   = Color(0xFFA855F7);
const _primary = Color(0xFFDDB7FF);
const _white   = Colors.white;
const _muted   = Color(0xFFCFC2D6);
const _teal    = Color(0xFF6FFBBE);
const _amber   = Color(0xFFFFD580);
const _error   = Color(0xFFFFB4AB);

class CoachClientWorkoutScreen extends ConsumerStatefulWidget {
  const CoachClientWorkoutScreen({super.key});
  @override
  ConsumerState<CoachClientWorkoutScreen> createState() => _CoachClientWorkoutScreenState();
}

class _CoachClientWorkoutScreenState extends ConsumerState<CoachClientWorkoutScreen> {
  String? _expandedClientId;

  /// The coach [_expandedClientId] was opened by.
  String? _expandedBy;

  @override
  Widget build(BuildContext context) {
    // Watched, not read once: this screen can stay mounted while the account
    // changes, and it listed the previous coach's clients (P0-FL-59b).
    final coachId = ref.watch(restoringUserIdProvider);
    if (_expandedBy != coachId) {
      _expandedBy = coachId;
      _expandedClientId = null;
    }
    if (coachId == null) {
      return Scaffold(
        backgroundColor: _bg,
        body: Center(child: Text('Not logged in', style: TextStyle(color: _muted))));
    }

    final topPad = MediaQuery.of(context).padding.top;
    final statsAsync = ref.watch(clientWorkoutStatsProvider(coachId));

    // ── Header ──────────────────────────────────────────────────────────────
    final header = Container(
      padding: EdgeInsets.only(top: topPad + 12, left: 16, right: 16, bottom: 16),
      decoration: const BoxDecoration(color: _card, border: Border(bottom: BorderSide(color: _border))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          NamedIconButton(
            label: 'Back',
            // P5-APP-05: opened with go (or cold), there is nothing to pop.
            onTap: () => context.canPop() ? context.pop() : context.go('/coach-dashboard'),
            child: const Icon(Icons.arrow_back_ios_new_rounded, color: _primary, size: 20)),
          const SizedBox(width: 14),
          const Expanded(child: Text('Client Workout Stats',
            maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: _white, fontSize: 20, fontWeight: FontWeight.w700))),
        ]),
        const SizedBox(height: 4),
        Text('Training overview across all active clients',
          style: TextStyle(color: _muted.withValues(alpha: 0.6), fontSize: 12)),
      ]));

    // ── Content ─────────────────────────────────────────────────────────────
    const loading = Center(child: CircularProgressIndicator(color: _brand));
    // M15: a failed load had no way back but leaving the screen. The
    // shared failure card reads the stats again; `.when` keeps this arm
    // while that refresh is out, so the card stays up, busy. The heading
    // is the line this screen always drew; the card speaks for both.
    Widget failure(Object e) => Column(mainAxisSize: MainAxisSize.min, children: [
      ExcludeSemantics(
        child: Text('Error loading stats', style: TextStyle(color: _error))),
      const SizedBox(height: 12),
      SectionLoadFailure(
        what: "your clients' workout stats",
        error: e,
        busy: statsAsync.isLoading,
        onRetry: () => ref.invalidate(clientWorkoutStatsProvider(coachId))),
    ]);
    Widget card(Map<String, dynamic> client) {
      final clientId = client['client_id'] as String? ?? '';
      final isExpanded = _expandedClientId == clientId;
      return _ClientCard(
        client: client,
        isExpanded: isExpanded,
        onTap: () => setState(() =>
          _expandedClientId = isExpanded ? null : clientId),
      );
    }

    // Mission 17 · WK-9 · past 1.3× the header scrolls away with the list. Held
    // fixed, it grew to 476 of a 320×568 phone's 568 px at 3× and left the
    // clients a 92 px window. At normal sizes nothing changes.
    if (_largeText(context)) {
      Widget fill(Widget child) => SliverFillRemaining(
        hasScrollBody: false,
        child: Center(child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20), child: child)));
      return Scaffold(
        backgroundColor: _bg,
        body: CustomScrollView(slivers: [
          SliverToBoxAdapter(child: header),
          statsAsync.when(
            loading: () => fill(loading),
            error: (e, _) => fill(failure(e)),
            data: (stats) => stats.isEmpty
                ? fill(const _EmptyState())
                : SliverPadding(
                    padding: const EdgeInsets.all(16),
                    sliver: SliverList.builder(
                      itemCount: stats.length,
                      itemBuilder: (context, i) => card(stats[i]))),
          ),
        ]),
      );
    }

    return Scaffold(
      backgroundColor: _bg,
      body: Column(children: [
        header,
        Expanded(child: statsAsync.when(
          loading: () => loading,
          error: (e, _) => Center(child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: failure(e))),
          data: (stats) {
            if (stats.isEmpty) {
              return const _EmptyState();
            }
            return ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: stats.length,
              itemBuilder: (context, i) => card(stats[i]));
          },
        )),
      ]),
    );
  }
}

// ── Client card ───────────────────────────────────────────────────────────────
class _ClientCard extends ConsumerWidget {
  final Map<String, dynamic> client;
  final bool isExpanded;
  final VoidCallback onTap;
  const _ClientCard({required this.client, required this.isExpanded, required this.onTap});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final clientId        = client['client_id'] as String? ?? '';
    final name            = client['client_name'] as String? ?? 'Client';
    final completed       = (client['total_completed'] as int?) ?? 0;
    final inProgress      = (client['total_in_progress'] as int?) ?? 0;
    final abandoned       = (client['total_abandoned'] as int?) ?? 0;
    // Mission 17 · WK-6 · NULL when the client has no sessions at all (the
    // view divides by NULLIF(count, 0)): not 0%, which reads as "quit
    // everything". Shown as "—", in the muted colour.
    final completionRate  = (client['completion_rate_pct'] as num?)?.toDouble();
    final workoutsThisWeek = (client['workouts_this_week'] as int?) ?? 0;
    final lastWorkout     = client['last_workout_at'] as String?;

    final rateColor = completionRate == null ? _muted
        : completionRate >= 70 ? _teal
        : completionRate >= 40 ? _amber
        : _error;
    final large = _largeText(context);
    // Completion rate badge
    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: rateColor.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: rateColor.withValues(alpha: 0.3))),
      child: Text(completionRate == null ? '—' : '${completionRate.toStringAsFixed(0)}%',
        style: TextStyle(color: rateColor, fontSize: 13, fontWeight: FontWeight.w800)));

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: isExpanded ? _brand.withValues(alpha: 0.4) : _border)),
      child: Column(children: [
        // ── Summary row ────────────────────────────────────────────────────
        GestureDetector(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
            child: Row(children: [
              // Avatar
              // M17 · UX-51: grows with its letter (a fixed 44 cut it off
              // from 2x).
              TextFitSquare(
                base: 44,
                padding: 6,
                decoration: BoxDecoration(
                  color: _brand.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                  border: Border.all(color: _brand.withValues(alpha: 0.3))),
                text: name.isNotEmpty ? name[0].toUpperCase() : '?',
                style: const TextStyle(color: _primary, fontSize: 18, fontWeight: FontWeight.w800)),
              const SizedBox(width: 12),
              // Name + last workout (+ the rate, under them at large text:
              // WK-9, as Activity's and Directory's rows, P0-FL-58)
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name, style: const TextStyle(color: _white, fontSize: 15, fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(_formatLastWorkout(lastWorkout),
                  style: TextStyle(color: _muted.withValues(alpha: 0.5), fontSize: 11)),
                if (large) ...[const SizedBox(height: 6), badge],
              ])),
              if (!large) badge,
              const SizedBox(width: 8),
              Icon(
                isExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                color: _muted.withValues(alpha: 0.4), size: 20),
            ]))),

        // ── Stat chips ────────────────────────────────────────────────────
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          // Mission 17 · WK-9 · wraps: a fixed row overflowed on a narrow
          // phone or at large text. Unchanged where the chips fit.
          child: Align(
            alignment: Alignment.centerLeft,
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              _Chip(label: '$completed done', color: _teal),
              _Chip(label: '$inProgress active', color: _amber),
              _Chip(label: '$workoutsThisWeek this wk', color: _primary),
              if (abandoned > 0) _Chip(label: '$abandoned quit', color: _error),
            ]))),

        // ── Expanded: PRs + Recent Sessions ──────────────────────────────
        if (isExpanded) _ExpandedDetails(clientId: clientId),
      ]),
    );
  }

  // Calendar days, not elapsed hours: 23:59 last night is "Yesterday" at 09:00.
  String _formatLastWorkout(String? raw) {
    if (raw == null) return 'No workouts yet';
    return workoutDaysAgo(raw) ?? localWorkoutDate(raw);
  }
}

// ── Expanded details: PRs + sessions ─────────────────────────────────────────
class _ExpandedDetails extends ConsumerWidget {
  final String clientId;
  const _ExpandedDetails({required this.clientId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final large = _largeText(context);
    final prsAsync     = ref.watch(clientPersonalRecordsProvider(clientId));
    final sessionsAsync = ref.watch(clientRecentSessionsProvider(clientId));
    // P0-FL-18: one failure card per list. The card names only the list — it
    // sits under this client's own row. `.when` takes the loading arm on a
    // reload, so that arm keeps the card (busy) while a failed read retries.
    Widget prsFailure(Object? e) => SectionLoadFailure(
      what: 'personal records',
      error: e,
      busy: prsAsync.isLoading,
      onRetry: () => ref.invalidate(clientPersonalRecordsProvider(clientId)));
    Widget sessionsFailure(Object? e) => SectionLoadFailure(
      what: 'recent sessions',
      error: e,
      busy: sessionsAsync.isLoading,
      onRetry: () => ref.invalidate(clientRecentSessionsProvider(clientId)));

    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFF1A1020)))),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // PRs
          const Text('TOP PERSONAL RECORDS',
            style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1.5)),
          const SizedBox(height: 10),
          prsAsync.when(
            loading: () => prsAsync.hasError
                ? prsFailure(prsAsync.error)
                : const Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: _brand, strokeWidth: 2))),
            // P0-FL-18: a failed read rendered nothing, and the service turned
            // it into [] → "No personal records yet". Scoped to this list.
            error: (e, _) => prsFailure(e),
            data: (prs) {
              if (prs.isEmpty) {
                return Text('No personal records yet', style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 12));
              }
              return Column(children: prs.take(5).map((pr) {
                final exName = pr['exercise_name'] as String? ?? '';
                final weight = (pr['weight_kg'] as num?)?.toDouble() ?? 0;
                final reps   = (pr['reps'] as int?) ?? 0;
                return Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: _amber.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: _amber.withValues(alpha: 0.15))),
                  child: () {
                    final title = Row(children: [
                      const Icon(Icons.emoji_events_rounded, color: _amber, size: 14),
                      const SizedBox(width: 8),
                      Expanded(child: Text(exName, style: const TextStyle(color: _white, fontSize: 12, fontWeight: FontWeight.w600))),
                    ]);
                    final load = Text('${weight.toStringAsFixed(1)}kg × $reps',
                      style: const TextStyle(color: _amber, fontSize: 12, fontWeight: FontWeight.w700));
                    // WK-9 · the load goes under the name at large text.
                    return large
                        ? Column(crossAxisAlignment: CrossAxisAlignment.start,
                            children: [title, const SizedBox(height: 4), load])
                        : Row(children: [Expanded(child: title), load]);
                  }());
              }).toList());
            }),

          const SizedBox(height: 16),
          const Text('RECENT SESSIONS',
            style: TextStyle(color: _muted, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1.5)),
          const SizedBox(height: 10),
          sessionsAsync.when(
            loading: () => sessionsAsync.hasError
                ? sessionsFailure(sessionsAsync.error)
                : const Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: _brand, strokeWidth: 2))),
            // P0-FL-18: was "No sessions recorded" for a failed read (J11).
            error: (e, _) => sessionsFailure(e),
            data: (sessions) {
              if (sessions.isEmpty) {
                return Text('No sessions recorded', style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 12));
              }
              return Column(children: sessions.take(5).map((s) {
                final title    = s['workout_title'] as String? ?? 'Workout';
                final status   = s['status'] as String? ?? '';
                final duration = (s['duration_seconds'] as int?) ?? 0;
                final date     = s['completed_at'] as String? ?? s['started_at'] as String? ?? '';
                final statusColor = status == 'completed' ? _teal
                    : status == 'in_progress' ? _amber : _error;
                return Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: _border.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(10)),
                  child: () {
                    final words = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(title, style: const TextStyle(color: _white, fontSize: 12, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 2),
                      Text(localWorkoutDate(date),
                        style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 10)),
                    ]);
                    final minutes = Text('${duration ~/ 60}m', style: TextStyle(color: _muted.withValues(alpha: 0.6), fontSize: 11));
                    final pill = Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: statusColor.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(999)),
                      child: Text(status, style: TextStyle(color: statusColor, fontSize: 9, fontWeight: FontWeight.w700)));
                    // WK-9 · the minutes and status go under the title at
                    // large text.
                    if (large) {
                      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        words,
                        const SizedBox(height: 6),
                        Wrap(spacing: 8, runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [if (duration > 0) minutes, pill]),
                      ]);
                    }
                    return Row(children: [
                      Expanded(child: words),
                      if (duration > 0) minutes,
                      const SizedBox(width: 8),
                      pill,
                    ]);
                  }());
              }).toList());
            }),
        ])));
  }
}

// ── Supporting widgets ────────────────────────────────────────────────────────

/// Text is scaled past 1.3×: side-by-side pieces go under one another instead
/// of being squeezed or clipped (WK-9; as Activity's and Directory's, P0-FL-58).
bool _largeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(12) > 12 * 1.3;
class _Chip extends StatelessWidget {
  final String label;
  final Color color;
  const _Chip({required this.label, required this.color});
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: color.withValues(alpha: 0.2))),
    child: Text(label, style: TextStyle(color: color, fontSize: 10, fontWeight: FontWeight.w600)));
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();
  @override
  Widget build(BuildContext context) {
    return Center(child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.group_outlined, color: _brand, size: 48),
        const SizedBox(height: 16),
        const Text('No Active Clients', style: TextStyle(color: _white, fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Text('Your clients will appear here once they start training.',
          style: TextStyle(color: _muted.withValues(alpha: 0.6), fontSize: 13), textAlign: TextAlign.center),
      ])));
  }
}
