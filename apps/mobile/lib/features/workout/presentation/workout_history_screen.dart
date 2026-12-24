import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/utils/finite_number.dart';
import '../../../shared/widgets/app_scaffold.dart';
import '../domain/load_format.dart';
import '../domain/workout_provider.dart';
import 'widgets/section_load_failure.dart';

class _C {
  static const card                 = Color(0xFF131314);
  static const cardBorder           = Color(0xFF1A1020);
  static const elevated             = Color(0xFF201F20);
  static const primary              = Color(0xFFDDB7FF);
  static const brand                = Color(0xFFA855F7);
  static const inversePrimary       = Color(0xFF842BD2);
  static const onSurface            = Color(0xFFE5E2E3);
  static const muted                = Color(0xFFCFC2D6);
  static const tertiary             = Color(0xFF6FFBBE);
  static const outline              = Color(0xFF968E99);
  static const outlineVar           = Color(0xFF4B444F);
}

// Provider for per-session set logs (keyed by sessionId)
final _sessionLogsProvider = FutureProvider.family<List<Map<String, dynamic>>, String>(
  (ref, sessionId) async {
    final logs =
        await ref.watch(workoutServiceProvider).getSessionSetLogs(sessionId);
    // M24 · NUM-06: `weight_kg` and `rpe` are numeric with no CHECK, so a row
    // can hold NaN/±Infinity (sent as strings; 1e400 decodes to Infinity).
    // The RPE cell drew "NaN"/"Infinity", and an Infinity weight threw in
    // formatLoad, failing the session's sets. Unreadable is read as missing
    // ('—', the cells' own text for it), recorded once per read; a readable
    // value is kept as it came, so it is shown exactly as before.
    Object? readable(Map<String, dynamic> log, String column) {
      final what = 'workout_set_logs.$column ${log['id']}';
      return finiteNumberOrNull(log[column], what) == null ? null : log[column];
    }
    return [
      for (final log in logs)
        {
          ...log,
          'weight_kg': readable(log, 'weight_kg'),
          'rpe': readable(log, 'rpe'),
        },
    ];
  },
);

class WorkoutHistoryScreen extends ConsumerWidget {
  const WorkoutHistoryScreen({super.key});

  Widget _historyFailed(WidgetRef ref) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('Could not load history',
            style: TextStyle(color: _C.muted.withValues(alpha: 0.5))),
          TextButton(
            onPressed: () => ref.invalidate(workoutHistoryProvider),
            child: const Text('Try again',
              style: TextStyle(color: _C.primary))),
        ]));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final historyAsync = ref.watch(workoutHistoryProvider);
    final limit = ref.watch(workoutHistoryLimitProvider);

    return AppScaffold(
      showBackButton: true,
      body: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        // ── Header ──
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Workout History',
              style: TextStyle(color: _C.onSurface, fontSize: 28,
                fontWeight: FontWeight.w800, letterSpacing: -0.5)),
            const SizedBox(height: 4),
            Text('All completed sessions', style: TextStyle(
              color: _C.muted.withValues(alpha: 0.6), fontSize: 13)),
          ])),

        // ── Sessions list ──
        Expanded(
          // Kept on screen while a further page is read (C-APP-01).
          child: historyAsync.when(
            skipLoadingOnReload: true,
            // J8 · a failed reload (a further page, or a refresh) keeps the
            // sessions already read: the whole-list error is only for a read
            // with nothing to show — never the empty state — and the failure
            // is said in the footer, with its own Try again.
            skipError: true,
            loading: () => const Center(
              child: CircularProgressIndicator(color: _C.brand, strokeWidth: 2)),
            error: (e, _) => _historyFailed(ref),
            data: (sessions) {
              final pageFailed = historyAsync.hasError;
              if (sessions.isEmpty) {
                return pageFailed ? _historyFailed(ref) : _EmptyState();
              }
              // A full page may have more behind it; fewer means that was all.
              // A failed read keeps the footer, which then says so.
              final more = sessions.length >= limit || pageFailed;
              return ListView.separated(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 100),
                itemCount: sessions.length + (more ? 1 : 0),
                separatorBuilder: (_, __) => const SizedBox(height: 12),
                itemBuilder: (ctx, i) => i < sessions.length
                    ? _SessionCard(session: sessions[i])
                    : pageFailed
                        ? SectionLoadFailure(
                            what: 'sessions',
                            error: historyAsync.error,
                            busy: historyAsync.isLoading,
                            onRetry: () => ref.invalidate(workoutHistoryProvider),
                            accent: _C.primary,
                            textColor: _C.onSurface,
                            mutedColor: _C.muted)
                        : Center(
                        child: historyAsync.isLoading
                            ? const Padding(
                                padding: EdgeInsets.all(12),
                                child: SizedBox(width: 20, height: 20,
                                  child: CircularProgressIndicator(
                                    color: _C.brand, strokeWidth: 2)))
                            : TextButton(
                                onPressed: () => ref
                                    .read(workoutHistoryLimitProvider.notifier)
                                    .state = limit + workoutHistoryPageSize,
                                child: const Text('Show older sessions',
                                  style: TextStyle(color: _C.primary,
                                    fontWeight: FontWeight.w600)))));
            },
          )),
      ]),
    );
  }
}

// ── Session card ──────────────────────────────────────────────────────────────
class _SessionCard extends ConsumerStatefulWidget {
  final Map<String, dynamic> session;
  const _SessionCard({required this.session});
  @override
  ConsumerState<_SessionCard> createState() => _SessionCardState();
}

class _SessionCardState extends ConsumerState<_SessionCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final title = s['workout_title'] as String? ?? 'Workout';
    final completedAt = s['completed_at'] as String?;
    final duration = s['duration_seconds'] as int? ?? 0;
    final calories = s['calories_burned'] as int? ?? 0;
    final sessionId = s['id'] as String;

    // `completed_at` is a timestamptz and comes back in UTC: its own month and
    // day are the UTC date, which put an evening session west of UTC on the
    // next day and an early one east of UTC on the day before.
    final date = completedAt != null
        ? _formatDate(DateTime.parse(completedAt).toLocal())
        : 'Unknown date';
    final durationStr = '${duration ~/ 60}:${(duration % 60).toString().padLeft(2, '0')}';

    return Container(
      decoration: BoxDecoration(
        color: _C.card,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _C.cardBorder)),
      child: Column(children: [
        // Card header
        GestureDetector(
          onTap: () => setState(() => _expanded = !_expanded),
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(children: [
              Container(
                width: 44, height: 44,
                decoration: BoxDecoration(
                  color: _C.brand.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: _C.brand.withValues(alpha: 0.3))),
                child: const Icon(Icons.fitness_center, color: _C.brand, size: 22)),
              const SizedBox(width: 14),
              // M17 · UX-20: the time / kcal chips stay beside the title
              // while the title keeps room for its longest word, else go
              // under the date (beside it, unbounded, they overflowed from
              // 2x, or broke the title mid-word).
              Expanded(child: LayoutBuilder(builder: (context, box) {
                final chips = Wrap(spacing: 8, runSpacing: 4, children: [
                  _MiniChip(icon: Icons.timer_outlined, label: durationStr, color: _C.primary),
                  _MiniChip(icon: Icons.local_fire_department_outlined,
                    label: '$calories', color: _C.tertiary),
                ]);
                final chipsWidth = _MiniChip.width(context, durationStr) + 8 +
                    _MiniChip.width(context, '$calories');
                final longestWord = title.split(' ').map((w) =>
                    _MiniChip.textWidth(context, w, _titleStyle))
                    .fold<double>(0, (a, b) => a > b ? a : b);
                final under = longestWord + 8 + chipsWidth > box.maxWidth;
                final text = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: _titleStyle),
                  const SizedBox(height: 4),
                  Text(date, style: TextStyle(
                    color: _C.muted.withValues(alpha: 0.6), fontSize: 12)),
                  if (under) ...[
                    const SizedBox(height: 6),
                    chips,
                  ],
                ]);
                if (under) return text;
                return Row(children: [
                  Expanded(child: text),
                  const SizedBox(width: 8),
                  chips,
                ]);
              })),
              const SizedBox(width: 8),
              Icon(_expanded ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
                color: _C.outline, size: 20),
            ]))),

        // Expanded set logs
        if (_expanded) _SessionLogs(sessionId: sessionId),
      ]));
  }

  String _formatDate(DateTime dt) {
    const months = ['Jan','Feb','Mar','Apr','May','Jun',
                    'Jul','Aug','Sep','Oct','Nov','Dec'];
    return '${months[dt.month - 1]} ${dt.day}, ${dt.year}';
  }
}

// ── Set log expansion ─────────────────────────────────────────────────────────
class _SessionLogs extends ConsumerWidget {
  final String sessionId;
  const _SessionLogs({required this.sessionId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final logsAsync = ref.watch(_sessionLogsProvider(sessionId));
    // J8 · a failed read of the sets says so with a Try again. It was a dead
    // "Failed to load sets", and the failure stayed cached in the provider, so
    // collapsing and re-opening the session showed it again: the sets of that
    // session could not be seen until the app restarted.
    Widget failed() => Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: SectionLoadFailure(
        what: "this session's sets",
        error: logsAsync.error,
        busy: logsAsync.isLoading,
        onRetry: () => ref.invalidate(_sessionLogsProvider(sessionId)),
        accent: _C.primary,
        textColor: _C.onSurface,
        mutedColor: _C.muted));
    return logsAsync.when(
      loading: () => logsAsync.hasError ? failed() : const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: Center(child: SizedBox(width: 20, height: 20,
          child: CircularProgressIndicator(color: _C.brand, strokeWidth: 2)))),
      error: (_, __) => failed(),
      data: (logs) {
        if (logs.isEmpty) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Text('No per-set data recorded',
              style: TextStyle(color: _C.muted.withValues(alpha: 0.5), fontSize: 12)));
        }
        // One section per exercise INSTANCE (C-APP-03): a workout may
        // prescribe a movement twice, and grouping by name merged the two
        // into one list numbered 1 2 3 1 2 3. Rows from before instance ids
        // fall back to the name. Sections follow the order they were done.
        final grouped = <String, List<Map<String, dynamic>>>{};
        final names = <String, String>{};
        final firstAt = <String, String>{};
        for (final log in logs) {
          final name = log['exercise_name'] as String? ?? 'Exercise';
          final key = log['exercise_instance_id'] as String? ?? 'name:$name';
          grouped.putIfAbsent(key, () => []).add(log);
          names.putIfAbsent(key, () => name);
          final at = log['logged_at'] as String? ?? '';
          final seen = firstAt[key];
          if (seen == null || at.compareTo(seen) < 0) firstAt[key] = at;
        }
        final order = grouped.keys.toList()
          ..sort((a, b) => firstAt[a]!.compareTo(firstAt[b]!));
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Divider(color: _C.outlineVar.withValues(alpha: 0.4)),
              const SizedBox(height: 8),
              for (final key in order)
                _ExerciseLogSection(name: names[key]!, sets: grouped[key]!),
            ]));
      });
  }
}

class _ExerciseLogSection extends ConsumerWidget {
  final String name;
  final List<Map<String, dynamic>> sets;
  const _ExerciseLogSection({required this.name, required this.sets});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final metric = ref.watch(memberPrefersMetricProvider);
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(name, style: const TextStyle(color: _C.primary,
          fontSize: 13, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        // Header
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(children: [
            SizedBox(width: 40,
              child: Text('SET', style: TextStyle(
                color: _C.muted.withValues(alpha: 0.4), fontSize: 9,
                fontWeight: FontWeight.w700, letterSpacing: 1))),
            Expanded(child: Text('WEIGHT', textAlign: TextAlign.center,
              style: TextStyle(color: _C.muted.withValues(alpha: 0.4), fontSize: 9,
                fontWeight: FontWeight.w700, letterSpacing: 1))),
            Expanded(child: Text('REPS', textAlign: TextAlign.center,
              style: TextStyle(color: _C.muted.withValues(alpha: 0.4), fontSize: 9,
                fontWeight: FontWeight.w700, letterSpacing: 1))),
            Expanded(child: Text('RPE', textAlign: TextAlign.center,
              style: TextStyle(color: _C.muted.withValues(alpha: 0.4), fontSize: 9,
                fontWeight: FontWeight.w700, letterSpacing: 1))),
          ])),
        // Rows
        ...sets.map((set) {
          final setNum = set['set_number'] as int? ?? 0;
          final weight = set['weight_kg'];
          final reps = set['reps'] as int? ?? 0;
          final rpe = set['rpe'];
          final notes = set['notes'] as String?;
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Container(
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
              margin: const EdgeInsets.only(bottom: 2),
              decoration: BoxDecoration(
                color: _C.elevated,
                borderRadius: BorderRadius.circular(8)),
              child: Row(children: [
                SizedBox(width: 40,
                  child: Text('$setNum',
                    style: const TextStyle(color: _C.tertiary, fontSize: 13,
                      fontWeight: FontWeight.w700))),
                Expanded(child: Text(
                  weight is num ? formatLoad(weight, metric: metric) : '—',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: _C.onSurface, fontSize: 13))),
                Expanded(child: Text('$reps',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: _C.onSurface, fontSize: 13))),
                Expanded(child: Text(
                  rpe != null ? '$rpe' : '—',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: _C.onSurface, fontSize: 13))),
              ])),
            if (notes != null && notes.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: 48, bottom: 4),
                child: Text('↳ $notes',
                  style: TextStyle(color: _C.muted.withValues(alpha: 0.5),
                    fontSize: 11, fontStyle: FontStyle.italic))),
          ]);
        }),
      ]));
  }
}

// ── Mini chip ────────────────────────────────────────────────────────────────
class _MiniChip extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  const _MiniChip({required this.icon, required this.label, required this.color});

  static const _style = TextStyle(fontSize: 11, fontWeight: FontWeight.w600);

  /// This chip's width at the screen's text size.
  static double width(BuildContext context, String label) =>
      13 + 3 + textWidth(context, label, _style);

  /// One line of [text] at the screen's text size.
  static double textWidth(BuildContext context, String text, TextStyle style) {
    final p = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1)
      ..layout();
    final w = p.width;
    p.dispose();
    return w;
  }

  @override
  Widget build(BuildContext context) {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, color: color, size: 13),
      const SizedBox(width: 3),
      // M17 · UX-20: wraps inside the chip (unbounded, it overflowed at 3x).
      Flexible(
        child: Text(label, style: TextStyle(color: color, fontSize: 11,
          fontWeight: FontWeight.w600))),
    ]);
  }
}

// ── Empty state ───────────────────────────────────────────────────────────────
class _EmptyState extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.fitness_center, color: _C.brand.withValues(alpha: 0.3), size: 56),
        const SizedBox(height: 16),
        const Text('No workouts yet',
          style: TextStyle(color: _C.onSurface, fontSize: 18,
            fontWeight: FontWeight.w700)),
        const SizedBox(height: 8),
        Text('Complete your first workout to see it here',
          style: TextStyle(color: _C.muted.withValues(alpha: 0.5), fontSize: 13)),
        const SizedBox(height: 24),
        GestureDetector(
          onTap: () => context.go('/workouts'),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              gradient: const LinearGradient(
                colors: [_C.inversePrimary, _C.brand],
                begin: Alignment.topLeft, end: Alignment.bottomRight)),
            child: const Text('Browse Workouts',
              style: TextStyle(color: Colors.white, fontSize: 14,
                fontWeight: FontWeight.w700)))),
      ]));
  }
}

const _titleStyle = TextStyle(color: _C.onSurface, fontSize: 15,
  fontWeight: FontWeight.w700);
