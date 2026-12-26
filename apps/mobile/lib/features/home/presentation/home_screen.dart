import 'dart:math' as math;
import 'dart:ui' show ImageFilter;
import 'package:flutter/material.dart';
import '../../../core/time/local_day.dart' show localWeekStart;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'home_score_state.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../auth/domain/auth_provider.dart';
import '../../workout/domain/workout_provider.dart';
import '../../coach/domain/coach_provider.dart';
import '../../coach/domain/coach_ecosystem_provider.dart';
import '../../dashboard/domain/still_reading.dart'
    show OpenedByAccount, OwnedText, accountLeft, signedInUid, stillSignedIn, stoppedFor;
import '../../payments/domain/payment_provider.dart'
    show ownedReadProvider, paymentAccountProvider;
import '../../workout/presentation/resume_workout_banner.dart';
import '../../coaching_mode/domain/coaching_mode_provider.dart';
import '../../womens_health/domain/cycle_provider.dart';
import '../../womens_health/domain/cycle_phase.dart';
import '../../scoring/domain/score_provider.dart';
import '../../ai_coach/domain/ai_insights.dart';
import '../../ai_coach/presentation/ai_briefing_sheet.dart';
import '../../../core/widgets/app_top_nav.dart';
import '../../../core/widgets/blood_drop.dart';
import '../domain/home_session_card.dart';
import '../../workout/presentation/zone_entry.dart';
import '../../../core/realtime/realtime.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;

// ── Palette ───────────────────────────────────────────────────────────────────
class _C {
  static const bg           = Color(0xFF0A0A0B);
  static const surfContHigh = Color(0xFF222A3D);
  static const primary      = Color(0xFFDDB7FF);
  static const brand        = Color(0xFFA855F7);
  static const onSurface    = Color(0xFFDAE2FD);
  static const onSurfVar    = Color(0xFFCFC2D6);
  static const tertiary     = Color(0xFF6FFBBE);
}

// 7-day activity bars: each value 0.0–1.0 representing relative activity that day.
// Pulls from nutrition_logs (meal count) + coaching_calls (scheduled calls).
// Returns List<double> length 7, index 0 = Monday of current week.
//
// F-15 · ERRORS PROPAGATE. This used to end `catch (_) { return List.filled(7,
// 0.0); }`, so a failed read was indistinguishable from a week with nothing in
// it — and the card does not merely look empty, it answers. A client who had
// logged six meals was shown **"0%"** over seven flat bars and the line "Log
// meals or workouts to see progress". A failure presented as a confident wrong
// number, with a nudge blaming the client for it.
//
// `assignedWorkoutsProvider` in the workout feature carries the same note for
// the same reason; `train_hub_screen`'s three `error: (_, __) => '0'` stats were
// corrected to '—' on the same grounds.
/// This week on Home: Monday 00:00 to the next Monday 00:00, local.
///
/// M18 · WEEK: the start was a 24-hour step back (a Tuesday start late on the
/// Sunday the clocks go back) and the end `start + 7 × 24 h`, which is Sunday
/// 23:00 in the week the clocks go back (meals and calls in Sunday's last
/// hour were in no bar) and Monday 01:00 in the week they go forward.
@visibleForTesting
(DateTime, DateTime) homeWeekWindow(DateTime now) {
  final s = localWeekStart(now);
  return (s, DateTime(s.year, s.month, s.day + 7));
}

final weeklyActivityProvider = FutureProvider<List<double>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  ref.watch(currentUserProvider);
  // A call booked or cancelled -- here, by the coach, or on another device --
  // moves this week's bars. Nothing re-read them: a booked call left its day's
  // bar unchanged until the app restarted. coaching_calls is in the realtime
  // publication; meals refresh through refreshAfterMealLogged.
  watchTableChanges(ref, 'coaching_calls');
  final uid = Supabase.instance.client.auth.currentUser?.id;
  // Signed out is not a failure — there is genuinely nothing to show.
  if (uid == null) return List.filled(7, 0.0);
  {
    final (weekStart, weekEnd) = homeWeekWindow(DateTime.now());
    // Both columns are timestamptz: the local week goes out as UTC instants, or
    // Postgres reads Monday 00:00 local as Monday 00:00 UTC.

    // Nutrition logs this week
    final nutrition = await Supabase.instance.client
        .from('nutrition_logs')
        .select('logged_at')
        .eq('user_id', uid)
        .gte('logged_at', weekStart.toUtc().toIso8601String())
        .lt('logged_at', weekEnd.toUtc().toIso8601String());

    // Coaching calls this week (any status)
    final calls = await Supabase.instance.client
        .from('coaching_calls')
        .select('scheduled_at')
        .eq('client_id', uid)
        .gte('scheduled_at', weekStart.toUtc().toIso8601String())
        .lt('scheduled_at', weekEnd.toUtc().toIso8601String());

    // Count activity per weekday (0=Mon … 6=Sun)
    final counts = List<int>.filled(7, 0);
    for (final r in (nutrition as List)) {
      final dt = DateTime.tryParse(r['logged_at'] as String? ?? '')?.toLocal();
      if (dt == null) continue;
      final dayIdx = dt.weekday - 1;
      counts[dayIdx] += 1;
    }
    for (final r in (calls as List)) {
      final dt = DateTime.tryParse(r['scheduled_at'] as String? ?? '')?.toLocal();
      if (dt == null) continue;
      final dayIdx = dt.weekday - 1;
      counts[dayIdx] += 3; // calls count more
    }

    // Normalize to 0.0–1.0 (cap at ~10 actions per day)
    final maxCount = counts.reduce((a, b) => a > b ? a : b);
    if (maxCount == 0) return List.filled(7, 0.0);
    return counts.map((c) => (c / maxCount).clamp(0.05, 1.0)).toList();
  }
});

/// What "This Week's Progress" should say, derived from the read's state rather
/// than from a value the read never produced.
///
/// Extracted because `home_screen.dart` reaches `Supabase.instance` at the top
/// level, so the card cannot be mounted in a widget test. Same reason
/// `plan_summary.dart` and `extendRest()` were extracted.
typedef WeekProgress = ({
  /// What goes where the percentage goes. `'—'` when the read failed: the
  /// screen does not know, and a number would be a claim it cannot support.
  String headline,

  /// The nudge under the title, or null when there is nothing honest to say.
  /// **Null on failure is the point** — "Log meals or workouts to see progress"
  /// told a client who had logged meals that they had not.
  String? nudge,

  /// Bar heights, 0.0–1.0.
  List<double> bars,

  /// True when the read failed, so the card can render the bars as unknown
  /// rather than as zero.
  bool failed,
});

WeekProgress weekProgressFrom(AsyncValue<List<double>> activity) {
  final bars = activity.valueOrNull ?? List.filled(7, 0.0);
  if (activity.hasError) {
    return (headline: '—', nudge: null, bars: List.filled(7, 0.0), failed: true);
  }
  // Security & reliability run 2026-12-02 (review F8): the FIRST read still in
  // flight has no value -- it is not a week with nothing logged. Say nothing
  // yet; a refresh that still holds a value keeps showing it.
  if (!activity.hasValue) {
    return (headline: '—', nudge: null, bars: List.filled(7, 0.0), failed: false);
  }
  final activeDays = bars.where((v) => v > 0.05).length;
  final pct = (activeDays / 7 * 100).round();
  return (
    headline: '$pct%',
    nudge: pct == 0
        ? 'Log meals or workouts to see progress'
        : pct >= 70
            ? 'Excellent consistency!'
            : 'Keep building your streak',
    bars: bars,
    failed: false,
  );
}

// ── Home Screen ───────────────────────────────────────────────────────────────
class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});
  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

// Home session-card hero images — rotates on each visit (first two as requested).
const _heroImages = [
  'assets/images/workout_hero.png',
  'assets/images/workout-glute.jpg',
  'assets/images/workout-full-body.jpg',
  'assets/images/workout-hiit.jpg',
  'assets/images/train-squat.jpg',
];

class _HomeScreenState extends ConsumerState<HomeScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _panelCtrl;
  late final Animation<double> _panelAnim;
  // Picked once when the home screen is (re)entered, so it changes each visit.
  final String _heroImage = _heroImages[math.Random().nextInt(_heroImages.length)];
  // Whether the body scrolls (it does when it does not fit: UX-1). The score
  // card's swipe-down then gives way to the page (review of UX-1).
  bool _bodyScrolls = false;

  @override
  void initState() {
    super.initState();
    _panelCtrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 420));
    _panelAnim = CurvedAnimation(
      parent: _panelCtrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic);
  }

  @override
  void dispose() { _panelCtrl.dispose(); super.dispose(); }

  void _openPanel() {
    HapticFeedback.mediumImpact();
    _panelCtrl.forward();
  }

  void _closePanel() => _panelCtrl.reverse();

  @override
  Widget build(BuildContext context) {
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle.light.copyWith(statusBarColor: Colors.transparent));
    final topPad  = MediaQuery.of(context).padding.top;
    final screenH = MediaQuery.of(context).size.height;

    final panelH     = screenH * 0.86;
    // Watched here, not in the LayoutBuilder below, so the subscription is
    // not re-made on every layout (review of UX-1, F5).
    final mode = ref.watch(coachingModeProvider);
    // M18 AW-5: the bottom card is chosen by the mode as READ; while it is
    // unread or failed none is drawn (it was the self-guided card).
    final knownMode = ref.watch(knownCoachingModeProvider);

    return Scaffold(
      backgroundColor: _C.bg,
      body: Stack(fit: StackFit.expand, children: [
       Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [

        // ── Header ─────────────────────────────────────────────────────────
        // UX-1: grows with large text (as AppScaffold's, P0-FL-61). A fixed
        // 64 cut the greeting off from 1.3× on.
        ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
              child: Container(
                constraints: BoxConstraints(minHeight: topPad + 64),
                padding: EdgeInsets.only(top: topPad, left: 16, right: 16),
                decoration: BoxDecoration(
                  color: _C.bg.withValues(alpha: 0.6),
                  border: Border(bottom: BorderSide(
                    color: Colors.white.withValues(alpha: 0.06)))),
                child: const Center(child: AppTopNavRow()),
              ),
            ),
          ),

        // ── Body — fills the space below the header ───────────────────────
        // UX-1: when it all fits (most phones at normal text) nothing moves:
        // the hero takes the space the rest leaves. When it does not fit (a
        // 320×568 phone, large text) the body scrolls instead of overflowing,
        // and the hero keeps a usable height ([_heroImageMinHeight]).
        Expanded(child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: LayoutBuilder(builder: (context, box) {
            return NotificationListener<ScrollMetricsNotification>(
             onNotification: (n) {
              final scrolls = n.depth == 0 && n.metrics.maxScrollExtent > 0;
              if (n.depth == 0 && scrolls != _bodyScrolls) {
                setState(() => _bodyScrolls = scrolls);
              }
              return false;
             },
             child: SingleChildScrollView(
             child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight),
              child: IntrinsicHeight(child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const SizedBox(height: 10),
                const ResumeWorkoutBanner(),
                // Hero — Today's Session (image + badges + title/Start section).
                Expanded(child: _FitnessSessionCard(mode: mode, heroImage: _heroImage)),
                const SizedBox(height: 11),
                // 12 Circle Score — chevron pulls down the Wellness Pulse panel.
                _ScoreCard(onExpand: _openPanel, swipeToOpen: !_bodyScrolls),
                const SizedBox(height: 11),
                // Quick actions — 2×2 grid.
                const _QuickGrid(),
                const SizedBox(height: 11),
                // Mode-specific bottom card
                if (knownMode == CoachingMode.coachGuided) ...[
                  _CoachCard(),
                  const SizedBox(height: 10),
                ] else if (knownMode == CoachingMode.aiGuided) ...[
                  _AIInsightCard(),
                  const SizedBox(height: 10),
                ] else if (knownMode == CoachingMode.selfGuided) ...[
                  _MyPlanCard(),
                  const SizedBox(height: 10),
                ],
              ],
            )))));
          }),
        )),
       ]),

        // ── Scrim ──────────────────────────────────────────────────────────
        AnimatedBuilder(
          animation: _panelAnim,
          builder: (_, __) => IgnorePointer(
            ignoring: _panelAnim.value < 0.05,
            child: GestureDetector(
              onTap: _closePanel,
              child: Container(
                color: Colors.black.withValues(
                  alpha: 0.55 * _panelAnim.value))))),

        // ── Slide-down panel ───────────────────────────────────────────────
        AnimatedBuilder(
          animation: _panelAnim,
          builder: (_, child) => Transform.translate(
            offset: Offset(0, panelH * (_panelAnim.value - 1)),
            child: child!),
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: panelH,
              child: _WellnessPulsePanel(onClose: _closePanel)))),
      ]),
    );
  }
}

// ── Fit helpers (UX-1, as Activity's and Directory's, P0-FL-58) ───────────────

/// Text is scaled past 1.3×: side-by-side pieces go under one another instead
/// of being squeezed, clipped or shrunk.
bool _largeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(12) > 12 * 1.3;

/// How wide [text] is on one line, as it will be drawn (style and scale).
double _lineWidth(BuildContext context, String text, TextStyle style) {
  final p = TextPainter(
    // bodyMedium: what a Scaffold's Text inherits.
    text: TextSpan(text: text,
      style: Theme.of(context).textTheme.bodyMedium?.merge(style) ?? style),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context))..layout();
  final w = p.width;
  p.dispose();
  return w;
}

/// The least height the hero's photo keeps when Home has to scroll.
const double _heroImageMinHeight = 140;

// ── 12 Circle Score Card ──────────────────────────────────────────────────────
// Lives in the body now; the chevron pulls down the full Wellness Pulse panel.
class _ScoreCard extends ConsumerWidget {
  final VoidCallback onExpand;
  /// A swipe down opens the panel only while the body does not scroll: on a
  /// body that scrolls, a vertical drag on the card is the page's (it would
  /// otherwise win the drag, and scrolling up would open the panel). A tap
  /// opens it either way.
  final bool swipeToOpen;
  const _ScoreCard({required this.onExpand, this.swipeToOpen = true});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // DD-F4: '—' while loading or after a failed read, never 0.
    final total = shownPoints(ref.watch(myScoreProvider), cycleScoreOf);
    final large = _largeText(context);

    // UX-1: the points badge grows with the text (a fixed 48×48 circle cut
    // "PTS" off from 2× on); with large text it becomes a pill, and the card
    // stacks its words under the badge.
    final badge = Container(
      constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
      padding: large
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6)
          : EdgeInsets.zero,
      decoration: BoxDecoration(
        shape: large ? BoxShape.rectangle : BoxShape.circle,
        borderRadius: large ? BorderRadius.circular(999) : null,
        border: Border.all(color: Colors.white.withValues(alpha: 0.16), width: 2)),
      alignment: large ? null : Alignment.center,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Text(total,
          style: const TextStyle(color: Colors.white, fontSize: 16,
            fontWeight: FontWeight.w800, height: 1)),
        Text('PTS',
          style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.5),
            fontSize: 8.5, fontWeight: FontWeight.w600, letterSpacing: 1.2)),
      ]));
    final words = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('12 CIRCLE SCORE',
        style: TextStyle(color: _C.primary, fontSize: 13,
          fontWeight: FontWeight.w700, letterSpacing: 0.9)),
      const SizedBox(height: 2),
      Text("Complete today's goals to earn points.",
        style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.72), fontSize: 12.5)),
    ]);
    final chevron = Icon(Icons.keyboard_arrow_down_rounded,
      color: _C.onSurfVar.withValues(alpha: 0.55), size: 22);

    return GestureDetector(
      onTap: onExpand,
      onVerticalDragEnd: swipeToOpen
          ? (d) {
              if ((d.primaryVelocity ?? 0) > 80) onExpand();
            }
          : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: [
              _C.brand.withValues(alpha: 0.14),
              Colors.white.withValues(alpha: 0.03),
            ]),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFFB06BFF).withValues(alpha: 0.18))),
        child: large
            ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [Flexible(child: badge), chevron]),
                const SizedBox(height: 8),
                words,
              ])
            : Row(children: [
                SizedBox(width: 48, height: 48, child: badge),
                const SizedBox(width: 13),
                Expanded(child: words),
                chevron,
              ])));
  }
}

// ── Wellness Pulse Panel ──────────────────────────────────────────────────────
class _WellnessPulsePanel extends ConsumerWidget {
  final VoidCallback onClose;
  const _WellnessPulsePanel({required this.onClose});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final score     = ref.watch(todayScoreProvider).valueOrNull ?? {};
    final total     = score['total_score']      as int? ?? 0;
    final workout   = score['workout_points']   as int? ?? 0;
    final nutrition = score['nutrition_points'] as int? ?? 0;
    final habits    = score['habits_points']    as int? ?? 0;
    final checkins  = score['checkin_points']   as int? ?? 0;
    final community = score['community_points'] as int? ?? 0;
    final streak    = ref.watch(currentStreakProvider).valueOrNull ?? 0;
    final cSummary  = scoreSummaryLine(ref.watch(myScoreProvider)); // DD-F4
    final topPad    = MediaQuery.of(context).padding.top;
    final now       = DateTime.now();
    const months    = ['JAN','FEB','MAR','APR','MAY','JUN',
      'JUL','AUG','SEP','OCT','NOV','DEC'];
    final dateStr   = '${months[now.month - 1]} ${now.day}';

    return ClipRRect(
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(44)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 40, sigmaY: 40),
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xF0131B2E),
            borderRadius: const BorderRadius.vertical(bottom: Radius.circular(44)),
            border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
            boxShadow: [
              BoxShadow(color: Colors.black.withValues(alpha: 0.7),
                blurRadius: 50, offset: const Offset(0, 20)),
              BoxShadow(color: _C.brand.withValues(alpha: 0.12), blurRadius: 80),
            ]),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(24, topPad + 20, 24, 32),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [

              // Header. UX-1: the title takes the room the date leaves and
              // wraps (it overflowed by 60 at 430 dp); with large text the
              // date and streak go under it.
              Builder(builder: (context) {
                final large = _largeText(context);
                Widget streakText(int n) => Text('STREAK: $n DAYS',
                  style: const TextStyle(color: _C.primary, fontSize: 10,
                    fontWeight: FontWeight.w700, letterSpacing: 1));
                final title = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('DAILY FOCUS',
                    style: TextStyle(color: _C.primary, fontSize: 10,
                      fontWeight: FontWeight.w700, letterSpacing: 2.5)),
                  const Text('Wellness Pulse',
                    style: TextStyle(color: _C.onSurface, fontSize: 28,
                      fontWeight: FontWeight.w900, letterSpacing: -0.5, height: 1.1)),
                ]);
                final when = Column(
                  crossAxisAlignment:
                      large ? CrossAxisAlignment.start : CrossAxisAlignment.end,
                  children: [
                  Text(dateStr,
                    style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.5),
                      fontSize: 10, fontWeight: FontWeight.w600, letterSpacing: 1)),
                  if (streak > 0)
                    Row(mainAxisSize: MainAxisSize.min, children: [
                      const _StreakFlame(),
                      const SizedBox(width: 3),
                      // Bounded only when stacked (a Row's own child is not).
                      if (large)
                        Flexible(child: streakText(streak))
                      else
                        streakText(streak),
                    ]),
                ]);
                if (large) {
                  return Column(crossAxisAlignment: CrossAxisAlignment.start,
                    children: [title, const SizedBox(height: 6), when]);
                }
                return Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  Expanded(child: title),
                  const SizedBox(width: 12),
                  when,
                ]);
              }),
              const SizedBox(height: 16),

              // 12 Circle Score — tap for full dashboard, badges & leaderboard.
              GestureDetector(
                onTap: () => context.push('/score'),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(colors: [
                      const Color(0xFFFFD479).withValues(alpha: 0.18), const Color(0xFF0C0911)]),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFFFD479).withValues(alpha: 0.35))),
                  child: Row(children: [
                    const Icon(Icons.military_tech_rounded, color: Color(0xFFFFD479), size: 26),
                    const SizedBox(width: 12),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      const Text('12 CIRCLE SCORE', style: TextStyle(color: Color(0xFFFFD479),
                        fontSize: 10, fontWeight: FontWeight.w800, letterSpacing: 1.5)),
                      Text(cSummary,
                        style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w700)),
                    ])),
                    const Icon(Icons.chevron_right_rounded, color: Color(0xFFFFD479), size: 22),
                  ]),
                ),
              ),
              const SizedBox(height: 16),

              Text('TODAY’S ACTIVITY', style: TextStyle(color: _C.primary.withValues(alpha: 0.6),
                fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 2)),
              const SizedBox(height: 10),
              // DD-F4: the ring and cards only once today's score is in;
              // a spinner while it loads, a retry when it failed (not zeros).
              TodayActivityState(ready: (_) => Column(children: [
              // Daily wellness ring (today's points by category)
              _PanelScoreSection(total: total,
                workout: workout, nutrition: nutrition, habits: habits),
              const SizedBox(height: 14),

              // Mini cards
              Row(children: [
                Expanded(child: _MiniMetricCard(
                  icon: Icons.event_available_rounded,
                  label: 'CHECK-INS',
                  value: checkins, max: 10, color: _C.primary)),
                const SizedBox(width: 12),
                Expanded(child: _MiniMetricCard(
                  icon: Icons.groups_rounded,
                  label: 'COMMUNITY',
                  value: community, max: 10, color: _C.tertiary)),
              ]),
              ])),
              const SizedBox(height: 14),

              // Week bars
              const _PanelWeekProgress(),
              const SizedBox(height: 20),

              // Close handle
              GestureDetector(
                onTap: onClose,
                onVerticalDragEnd: (d) {
                  if ((d.primaryVelocity ?? 0) < -80) onClose();
                },
                child: Column(children: [
                  Center(child: Container(
                    width: 44, height: 4,
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(2)))),
                  const SizedBox(height: 6),
                  Center(child: Text('SWIPE UP TO CLOSE',
                    style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.25),
                      fontSize: 9, fontWeight: FontWeight.w700, letterSpacing: 2))),
                ])),
            ]),
          ),
        ),
      ),
    );
  }
}

// ── Animated streak flame (flickers/pulses next to the streak count) ──────────
class _StreakFlame extends StatefulWidget {
  const _StreakFlame();
  @override
  State<_StreakFlame> createState() => _StreakFlameState();
}

class _StreakFlameState extends State<_StreakFlame>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 850))
      ..repeat(reverse: true);
  }
  @override
  void dispose() { _c.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _c,
      builder: (_, __) {
        final t = Curves.easeInOut.transform(_c.value);
        return Transform.scale(
          scale: 0.9 + t * 0.22, // gentle swell
          child: Opacity(
            opacity: 0.7 + t * 0.3,
            child: Icon(Icons.local_fire_department_rounded,
              color: Color.lerp(const Color(0xFFFF8A3D), const Color(0xFFFFC24B), t),
              size: 13),
          ),
        );
      },
    );
  }
}

// ── Panel Score Section ───────────────────────────────────────────────────────
class _PanelScoreSection extends StatelessWidget {
  final int total, workout, nutrition, habits;
  const _PanelScoreSection({required this.total, required this.workout,
    required this.nutrition, required this.habits});

  @override
  Widget build(BuildContext context) {
    // UX-1: with large text the score is written under the ring, which it
    // overflowed at 3× (the ring is a drawing and keeps its size).
    final large = _largeText(context);
    final figure = Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('12Circle Score',
              style: TextStyle(color: Color(0xFFCFC2D6),
                fontSize: 11, fontWeight: FontWeight.w500)),
            ShaderMask(
              shaderCallback: (b) => const LinearGradient(
                colors: [Color(0xFFDDB7FF), Color(0xFFB76DFF)],
                begin: Alignment.topLeft, end: Alignment.bottomRight,
              ).createShader(b),
              child: Text('$total',
                style: const TextStyle(color: Colors.white,
                  fontSize: 52, fontWeight: FontWeight.w900, height: 1.0))),
            // No trend line. This drew a constant "+4%" (rising, green) under
            // every member's score — the same figure for everyone, measured
            // from nothing. A trend belongs here only once one is computed.
          ]);
    return Container(
    padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 20),
    decoration: BoxDecoration(
      color: _C.brand.withValues(alpha: 0.05),
      borderRadius: BorderRadius.circular(28),
      border: Border.all(color: Colors.white.withValues(alpha: 0.07))),
    child: Column(children: [
      SizedBox(
        width: 180, height: 180,
        child: Stack(alignment: Alignment.center, children: [
          CustomPaint(
            size: const Size(180, 180),
            painter: _ScoreRingPainter(progress: total / 100.0)),
          if (!large) figure,
          _RingDot(progress: total / 100.0),
        ])),
      if (large) ...[const SizedBox(height: 12), figure],
      const SizedBox(height: 20),
      Row(children: [
        Expanded(child: _SubMetric(
          icon: Icons.fitness_center_rounded, label: 'WORKOUT', value: workout)),
        Container(width: 0.5, height: 52,
          color: Colors.white.withValues(alpha: 0.07)),
        Expanded(child: _SubMetric(
          icon: Icons.local_dining_rounded, label: 'NUTRITION', value: nutrition)),
        Container(width: 0.5, height: 52,
          color: Colors.white.withValues(alpha: 0.07)),
        Expanded(child: _SubMetric(
          icon: Icons.task_alt_rounded, label: 'HABITS', value: habits)),
      ]),
    ]));
  }
}

// ── Score Ring Painter ────────────────────────────────────────────────────────
class _ScoreRingPainter extends CustomPainter {
  final double progress;
  const _ScoreRingPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 10;
    final rect   = Rect.fromCircle(center: center, radius: radius);

    canvas.drawArc(rect, -math.pi / 2, 2 * math.pi, false,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.05)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 10);

    if (progress > 0) {
      canvas.drawArc(rect, -math.pi / 2, progress * 2 * math.pi, false,
        Paint()
          ..shader = const LinearGradient(
            colors: [Color(0xFFDDB7FF), Color(0xFFB76DFF)],
            begin: Alignment.topLeft, end: Alignment.bottomRight,
          ).createShader(rect)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 10
          ..strokeCap = StrokeCap.round);
    }
  }

  @override
  bool shouldRepaint(_ScoreRingPainter old) => old.progress != progress;
}

// ── Ring Dot ──────────────────────────────────────────────────────────────────
class _RingDot extends StatelessWidget {
  final double progress;
  const _RingDot({required this.progress});

  @override
  Widget build(BuildContext context) {
    const r = 80.0;
    final angle = -math.pi / 2 + progress * 2 * math.pi;
    return Transform.translate(
      offset: Offset(r * math.cos(angle), r * math.sin(angle)),
      child: Container(
        width: 14, height: 14,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.white,
          boxShadow: [
            BoxShadow(color: Colors.white.withValues(alpha: 0.9), blurRadius: 10),
            BoxShadow(color: _C.primary.withValues(alpha: 0.7), blurRadius: 20),
          ])));
  }
}

// ── Sub Metric ────────────────────────────────────────────────────────────────
class _SubMetric extends StatelessWidget {
  final IconData icon;
  final String label;
  final int value;
  const _SubMetric({required this.icon, required this.label, required this.value});

  @override
  Widget build(BuildContext context) => Column(children: [
    Icon(icon, color: _C.onSurfVar.withValues(alpha: 0.6), size: 22),
    const SizedBox(height: 6),
    Text('$value',
      style: const TextStyle(color: _C.onSurface, fontSize: 26,
        fontWeight: FontWeight.w900)),
    Text(label,
      style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.45),
        fontSize: 9, fontWeight: FontWeight.w700, letterSpacing: 1.2)),
  ]);
}

// ── Mini Metric Card ──────────────────────────────────────────────────────────
class _MiniMetricCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final int value, max;
  final Color color;
  const _MiniMetricCard({required this.icon, required this.label,
    required this.value, required this.max, required this.color});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: 0.04),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: Colors.white.withValues(alpha: 0.07))),
    child: Row(children: [
      Container(
        width: 36, height: 36,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(10)),
        child: Icon(icon, color: color, size: 18)),
      const SizedBox(width: 10),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label,
          style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.5),
            fontSize: 8, fontWeight: FontWeight.w700, letterSpacing: 1)),
        Text('$value / $max',
          style: TextStyle(color: color, fontSize: 15,
            fontWeight: FontWeight.w800)),
      ])),
    ]));
}

// ── Panel Week Progress ───────────────────────────────────────────────────────
class _PanelWeekProgress extends ConsumerWidget {
  static const _days = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];
  const _PanelWeekProgress();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final barsAsync = ref.watch(weeklyActivityProvider);
    final week      = weekProgressFrom(barsAsync);
    final bars      = week.bars;
    final todayIdx  = (DateTime.now().weekday - 1).clamp(0, 6);

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: Colors.white.withValues(alpha: 0.06))),
      child: Column(children: [
        // UX-1: the link takes the room the headline leaves and wraps (it
        // overflowed by 132 at 430 dp); with large text the headline goes
        // under it.
        Builder(builder: (context) {
          final link = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // FIT-001 folds Activity into Home — "Activity folded in ·
            // Directory moved to the top bar" — and the bottom bar no longer
            // carries an Activity tab. That tab was `/activity`'s ONLY
            // entrance, and a 1,089-line screen losing its last door is not
            // what "folded in" means (OD-15). This panel IS the activity
            // content on Home, so it is where the full screen opens from.
            Semantics(
              button: true,
              label: "This Week's Progress",
              hint: 'Opens your activity',
              excludeSemantics: true,
              onTap: () => context.go('/activity'),
              child: GestureDetector(
                onTap: () => context.go('/activity'),
                behavior: HitTestBehavior.opaque,
                // 44 dp tall, as wide as its words and arrow (final review
                // R2-F2: aligned in the Container, it took the whole row).
                child: Container(
                  constraints: const BoxConstraints(minHeight: 44),
                  child: Align(
                  alignment: Alignment.centerLeft,
                  widthFactor: 1,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text("This Week's Progress",
                      style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.8),
                        fontSize: 13, fontWeight: FontWeight.w600))),
                    const SizedBox(width: 4),
                    Icon(Icons.chevron_right,
                        color: _C.onSurfVar.withValues(alpha: 0.5), size: 16),
                  ]),
                  ),
                ),
              ),
            ),
            if (week.nudge != null) ...[
              const SizedBox(height: 2),
              Text(week.nudge!,
                style: TextStyle(color: _C.onSurfVar.withValues(alpha: 0.35), fontSize: 11)),
            ],
          ]);
          final Widget headline = barsAsync.isLoading
            ? const SizedBox(width: 20, height: 20,
                child: CircularProgressIndicator(strokeWidth: 2, color: _C.primary))
            : Text(week.headline,
                style: TextStyle(
                  color: week.failed
                      ? _C.onSurfVar.withValues(alpha: 0.5)
                      : _C.primary,
                  fontSize: 28,
                  fontWeight: FontWeight.w900, letterSpacing: -1, height: 1));
          if (_largeText(context)) {
            return Column(crossAxisAlignment: CrossAxisAlignment.start,
              children: [link, const SizedBox(height: 6), headline]);
          }
          return Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Expanded(child: link),
            const SizedBox(width: 12),
            headline,
          ]);
        }),
        const SizedBox(height: 16),
        SizedBox(
          height: 72,
          child: Row(crossAxisAlignment: CrossAxisAlignment.end,
            children: List.generate(7, (i) {
              // On failure every bar is the flat unknown track and nothing is
              // highlighted — a lit "today" bar over a failed read reads as
              // "you did nothing today", which is exactly the claim the screen
              // cannot make.
              final isToday  = !week.failed && i == todayIdx;
              final isPast   = i < todayIdx;
              final height   = 72 * (bars[i] > 0 ? bars[i] : (isToday ? 0.15 : 0.04));
              return Expanded(child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Container(
                  height: height,
                  decoration: BoxDecoration(
                    color: isToday ? _C.brand
                      : bars[i] > 0.05
                        ? _C.brand.withValues(alpha: isPast ? 0.55 : 0.2)
                        : Colors.white.withValues(alpha: 0.05),
                    borderRadius: BorderRadius.circular(4),
                    boxShadow: isToday ? [
                      BoxShadow(color: _C.brand.withValues(alpha: 0.4), blurRadius: 14)
                    ] : null))));
            })),
        ),
        const SizedBox(height: 8),
        Row(children: List.generate(7, (i) => Expanded(
          child: Center(
            child: Text(_days[i],
              style: TextStyle(
                color: i == todayIdx
                    ? _C.primary
                    : _C.onSurfVar.withValues(alpha: 0.25),
                fontSize: 9, fontWeight: FontWeight.w700)))))),
      ]));
  }
}

// ── Quick actions — 2×2 grid ──────────────────────────────────────────────────
class _QuickGrid extends ConsumerWidget {
  const _QuickGrid();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Weekly check-in points (matches the +pts shown on the check-in flow).
    const checkinPts = 10;

    // Women's Health tile adapts to the user's cycle data when available.
    final profile  = ref.watch(currentUserProfileProvider).valueOrNull;
    final isFemale = (profile?['gender'] as String?)?.toLowerCase() == 'female';
    final status   = ref.watch(cycleStatusProvider).valueOrNull;
    final guide    = status != null ? phaseGuides[status.phase] : null;
    final whColor  = guide?.color ?? const Color(0xFFFF5D7A);
    final whHasData = isFemale && status != null && status.hasData;
    final whSub    = whHasData
        ? '${guide!.label} · Day ${status.cycleDay}'
        : 'Track your cycle';

    Widget tile({
      required String title, required String subtitle,
      required Widget icon, required List<Color> gradient,
      required Color subColor, required VoidCallback onTap,
      List<Color>? bgGradient, Color? borderColor,
    }) => _HomeTile(
        title: title, subtitle: subtitle, icon: icon,
        gradient: gradient, subColor: subColor, onTap: onTap,
        bgGradient: bgGradient, borderColor: borderColor);

    final wh = tile(
      title: "Women's Health", subtitle: whSub,
      icon: BloodDrop(size: 19, color: Colors.white),
      gradient: const [Color(0xFFFF6B8A), Color(0xFFE84D6A)],
      subColor: whColor,
      // Restore the phase-tinted card background from the old WH banner.
      bgGradient: [whColor.withValues(alpha: 0.16), const Color(0xFF281018)],
      borderColor: whColor.withValues(alpha: 0.28),
      onTap: () => context.push('/womens-health'));

    final aiCoach = tile(
      title: 'AI Coach', subtitle: 'Ask anything',
      icon: const Icon(Icons.auto_awesome, color: Colors.white, size: 20),
      gradient: const [Color(0xFF7CC4FF), Color(0xFFB06BFF)],
      subColor: _C.onSurfVar.withValues(alpha: 0.55),
      onTap: () => context.push('/ai-coach'));

    final checkIn = tile(
      title: 'Weekly Check-In', subtitle: '+$checkinPts pts',
      icon: const Icon(Icons.check_circle_outline_rounded, color: Colors.white, size: 21),
      gradient: const [Color(0xFFB06BFF), Color(0xFF8A3DF0)],
      subColor: _C.primary,
      onTap: () => context.push('/daily-checkin'));
    final bookCall = tile(
      title: 'Book a Call', subtitle: 'With your coach',
      icon: const Icon(Icons.videocam_rounded, color: Colors.white, size: 21),
      gradient: const [Color(0xFF34D399), Color(0xFF10B981)],
      subColor: _C.onSurfVar.withValues(alpha: 0.55),
      onTap: () => context.push('/book-call'));

    // UX-1: with large text, one tile per row: two to a row left each title
    // a few letters wide.
    if (_largeText(context)) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        checkIn, const SizedBox(height: 11),
        wh, const SizedBox(height: 11),
        aiCoach, const SizedBox(height: 11),
        bookCall,
      ]);
    }
    return Column(children: [
      Row(children: [
        Expanded(child: checkIn),
        const SizedBox(width: 11),
        Expanded(child: wh),
      ]),
      const SizedBox(height: 11),
      Row(children: [
        Expanded(child: aiCoach),
        const SizedBox(width: 11),
        Expanded(child: bookCall),
      ]),
    ]);
  }
}

class _HomeTile extends StatelessWidget {
  final String title, subtitle;
  final Widget icon;
  final List<Color> gradient;
  final Color subColor;
  final VoidCallback onTap;
  // Optional tinted card background (e.g. the Women's Health phase colour) — when
  // null the tile uses the default flat translucent surface.
  final List<Color>? bgGradient;
  final Color? borderColor;
  const _HomeTile({
    required this.title, required this.subtitle, required this.icon,
    required this.gradient, required this.subColor, required this.onTap,
    this.bgGradient, this.borderColor});

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Container(
      constraints: const BoxConstraints(minHeight: 62),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      decoration: BoxDecoration(
        color: bgGradient == null ? Colors.white.withValues(alpha: 0.035) : null,
        gradient: bgGradient == null ? null : LinearGradient(
          begin: Alignment.topLeft, end: Alignment.bottomRight, colors: bgGradient!),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: borderColor ?? Colors.white.withValues(alpha: 0.08))),
      child: Row(children: [
        Container(
          width: 42, height: 42,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft, end: Alignment.bottomRight,
              colors: gradient),
            borderRadius: BorderRadius.circular(13),
            boxShadow: [BoxShadow(
              color: Colors.black.withValues(alpha: 0.25),
              blurRadius: 12, offset: const Offset(0, 4))]),
          alignment: Alignment.center,
          child: icon),
        const SizedBox(width: 10),
        Expanded(child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min, children: [
          Text(title, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white, fontSize: 13.5,
              fontWeight: FontWeight.w700, height: 1.12)),
          const SizedBox(height: 3),
          Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
            style: TextStyle(color: subColor, fontSize: 11,
              fontWeight: FontWeight.w600, height: 1.2)),
        ])),
      ]),
    ),
  );
}

// ── My Plan Card (Self Guided) ────────────────────────────────────────────────
class _MyPlanCard extends StatelessWidget {
  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: () => context.go('/train'),
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF0E0B16),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _C.primary.withValues(alpha: 0.25))),
      child: Row(children: [
        Container(
          width: 40, height: 40,
          decoration: BoxDecoration(
            color: _C.primary.withValues(alpha: 0.12),
            shape: BoxShape.circle),
          child: const Icon(Icons.grid_view_rounded,
            color: _C.primary, size: 20)),
        const SizedBox(width: 12),
        const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
          children: [
          Text('My Plan', style: TextStyle(color: Colors.white,
            fontSize: 14, fontWeight: FontWeight.w700)),
          Text('View your personalised program and goals',
            style: TextStyle(color: Color(0xFFCFC2D6), fontSize: 12)),
        ])),
        Icon(Icons.chevron_right_rounded,
          color: _C.primary.withValues(alpha: 0.7), size: 20),
      ]),
    ),
  );
}

// ── AI Insight Card (AI Guided) ───────────────────────────────────────────────
class _AIInsightCard extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Data-driven progress insight + a count of today's generated suggestions.
    // Tapping opens the full AI briefing (suggestions + weekly review).
    // DD-F5: no advice from reads that are not in; a failed read is said.
    final reads        = ref.watch(aiBriefingReadsProvider);
    final insightText  = switch (reads) {
      InsightReads.failed  => "Couldn't load your briefing.",
      InsightReads.loading => 'Loading your briefing…',
      InsightReads.ready   => ref.watch(aiProgressInsightProvider) ?? '',
    };
    final suggestCount = ref.watch(aiDailySuggestionsProvider).length;
    return GestureDetector(
      onTap: reads == InsightReads.failed
          ? () => retryBriefingReads(ref)
          : () => showAiBriefingSheet(context),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              const Color(0xFF6FFBBE).withValues(alpha: 0.08),
              _C.brand.withValues(alpha: 0.06),
            ],
            begin: Alignment.topLeft, end: Alignment.bottomRight),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFF6FFBBE).withValues(alpha: 0.2))),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 36, height: 36,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF6FFBBE).withValues(alpha: 0.15)),
            child: const Icon(Icons.auto_awesome,
              color: Color(0xFF6FFBBE), size: 18)),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
            children: [
            const Text('AI BRIEFING',
              style: TextStyle(color: Color(0xFF6FFBBE), fontSize: 9,
                fontWeight: FontWeight.w800, letterSpacing: 1.5)),
            const SizedBox(height: 4),
            Text(insightText,
              style: TextStyle(
                color: _C.onSurfVar.withValues(alpha: 0.9),
                fontSize: 12, height: 1.45)),
            const SizedBox(height: 4),
            Text(reads == InsightReads.failed
                ? 'Tap to try again'
                : reads == InsightReads.loading
                    ? ''
                    : '$suggestCount suggestion${suggestCount == 1 ? '' : 's'} today · tap for weekly review ›',
              style: const TextStyle(color: Color(0xFF6FFBBE), fontSize: 11,
                fontWeight: FontWeight.w600)),
          ])),
        ]),
      ),
    );
  }
}

// ── Fitness Session Card ──────────────────────────────────────────────────────
class _FitnessSessionCard extends ConsumerWidget {
  final CoachingMode mode;
  final String heroImage;
  const _FitnessSessionCard({required this.mode, required this.heroImage});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isAI = mode == CoachingMode.aiGuided;

    // FIT-001's Today card. The rules — and the four defects they replace —
    // are in `domain/home_session_card.dart`. The short version: this read
    // `assigned.isNotEmpty ? assigned : sample` and captioned a DEMO workout
    // "Assigned by your coach", which is F-20 on the front door.
    final session = homeSession(ref.watch(assignedWorkoutsProvider));
    final badges = homeSessionBadges(session.workout);

    final title    = session.title ?? session.emptyLine;
    final subtitle = session.context ??
        (isAI ? 'Personalised by your AI coach' : 'Today');
    // One label, because it is one action. The board gives it on FIT-001 and
    // FIT-014 alike; the card had three words depending on coaching mode.
    const btnLabel = HomeSession.beginLabel;

    Future<void> onStart() async {
      // A session that exists is started. Nothing else is invented: with no
      // assignment the card sends the client to their plan rather than
      // starting a workout that is not theirs.
      final w = session.workout;
      if (w != null) {
        await selectWorkoutForZone(ref, w);
        if (!context.mounted) return;
        context.go('/active-workout');
        return;
      }
      context.go(isAI ? '/ai-coach' : '/train');
    }

    // Start button gradient — purple in the design (blue tint for AI mode).
    final btnGradient = isAI
        ? const [Color(0xFF22B8D6), Color(0xFF0E8FB0)]
        : const [Color(0xFFB06BFF), Color(0xFF8A3DF0)];

    final label = session.canBegin ? btnLabel : 'Go to your plan';
    const labelStyle = TextStyle(color: Colors.white, fontSize: 15,
      fontWeight: FontWeight.w700);
    // The button's own width: padding 19 + 16, the label, 6, the icon 18.
    final startWidth = 59 + _lineWidth(context, label, labelStyle);
    // The row's width: the screen less Home's margins (16 + 16) and this
    // section's (16 + 16). The title keeps at least 96 beside the button.
    final rowWidth = MediaQuery.sizeOf(context).width - 64;
    final stacked = _largeText(context) || startWidth + 12 + 96 > rowWidth;

    final words = Column(crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min, children: [
      Text(subtitle.toUpperCase(),
        maxLines: stacked ? 2 : 1, overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: _C.primary, fontSize: 11,
          fontWeight: FontWeight.w700, letterSpacing: 0.9)),
      const SizedBox(height: 4),
      Text(title, maxLines: stacked ? 3 : 1, overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.white, fontSize: 23,
          fontWeight: FontWeight.w800, height: 1.05, letterSpacing: -0.2)),
    ]);
    final start = Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      onTap: onStart,
      child: GestureDetector(
      onTap: onStart,
      child: Container(
        padding: const EdgeInsets.fromLTRB(19, 11, 16, 11),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: btnGradient),
          borderRadius: BorderRadius.circular(999),
          boxShadow: [BoxShadow(
            color: btnGradient.last.withValues(alpha: 0.45),
            blurRadius: 18, offset: const Offset(0, 6))]),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          // Stacked, it wraps when even the whole line is too narrow for it
          // (beside the title it is laid out unbounded, and fits: [stacked]).
          if (stacked)
            Flexible(child: Text(label, style: labelStyle))
          else
            Text(label, style: labelStyle),
          const SizedBox(width: 6),
          const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 18),
        ]))));

    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.03),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: Colors.white.withValues(alpha: 0.07))),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          // Image area — hero photo, gradient scrim, stat badges. It keeps
          // [_heroImageMinHeight] when Home has to scroll (UX-1).
          Expanded(child: ConstrainedBox(
           constraints: const BoxConstraints(minHeight: _heroImageMinHeight),
           child: Stack(fit: StackFit.expand, children: [
            // Positioned, so the photo's own proportions never set the hero's
            // height: the space Home leaves does (or the minimum above).
            Positioned.fill(child: ColorFiltered(
              colorFilter: ColorFilter.matrix(isAI
                ? [0.0, 0.0, 0.4, 0, 0,   // AI: tint blue
                   0.0, 0.2, 0.3, 0, 0,
                   0.0, 0.4, 0.6, 0, 0,
                   0,   0,   0,   1, 0,]
                : [1, 0, 0, 0, 0,         // non-AI: actual colour (identity)
                   0, 1, 0, 0, 0,
                   0, 0, 1, 0, 0,
                   0, 0, 0, 1, 0,]),
              child: Image.asset(heroImage,
                fit: BoxFit.cover, alignment: const Alignment(0, -0.5),
                errorBuilder: (_, __, ___) => Container(
                  decoration: BoxDecoration(gradient: LinearGradient(
                    colors: isAI
                      ? [const Color(0xFF003040), const Color(0xFF060814)]
                      : [const Color(0xFF1A0030), const Color(0xFF0A0612)],
                    begin: Alignment.topRight, end: Alignment.bottomLeft)))))),
            const DecoratedBox(decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [Colors.transparent, Color(0x000A0A0B), Color(0xB80C0911)],
                stops: [0.0, 0.5, 1.0],
                begin: Alignment.topCenter, end: Alignment.bottomCenter))),
            // Only what the workout states. `45 min`, `550 kcal` and
            // `2.0K steps` were literals presented as this session's stats;
            // duration is a real field, the other two are recorded nowhere.
            // UX-1: they wrap (upwards) rather than run off the card.
            if (badges.isNotEmpty)
              Positioned(left: 14, right: 14, bottom: 13,
                child: Wrap(spacing: 8, runSpacing: 6, children: [
                  for (final b in badges)
                    _SessionBadge(
                      icon: b.contains('min')
                          ? Icons.schedule_rounded
                          : Icons.fitness_center_rounded,
                      text: b,
                      iconColor: _C.primary),
                ])),
          ]))),
          // Title + Start section. UX-1: the button goes under the title
          // when the two cannot share the line (large text, a narrow phone);
          // side by side the button squeezed the title off the card.
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 13, 16, 14),
            child: stacked
                ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    words,
                    const SizedBox(height: 12),
                    Align(alignment: Alignment.centerRight, child: start),
                  ])
                : Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Expanded(child: words),
                    const SizedBox(width: 12),
                    start,
                  ])),
        ]),
      ),
    );
  }
}

class _SessionBadge extends StatelessWidget {
  final IconData icon;
  final String text;
  final Color iconColor;
  const _SessionBadge({required this.icon, required this.text,
    required this.iconColor});
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: Colors.black.withValues(alpha: 0.35),
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: Colors.white.withValues(alpha: 0.12))),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, color: iconColor, size: 11),
      const SizedBox(width: 4),
      Flexible(child: Text(text, style: const TextStyle(color: Colors.white,
        fontSize: 10, fontWeight: FontWeight.w600))),
    ]));
}

// ── Coach Card ────────────────────────────────────────────────────────────────
// Shows the member's assigned coach and the Rate entry point. It used to carry
// a "tip" attributed to that coach; `coach_tips` has never existed, so the card
// always showed a hard-coded sentence under the coach's name and avatar — text
// the coach never wrote. The tip was retired (PD-B20, I-LEG-03; decision-log
// 2026-10-21); a real tip returns only with a table and an authoring surface.
//
// P0-FL-62a1 (A-15) · the coach drawn is the signed-in member's or none. It
// read `assignedCoachProvider` straight, and Riverpod keeps the last value
// through the next member's read: when B's read FAILED, B was shown A's coach,
// with a Rate button bound to A's coach's id. [_ownedCoach] keeps only the
// answer read for the member signed in now, and records a failed read once.
// (A failed read still draws no card — what it should say is Julia's call.)
class _CoachCard extends ConsumerWidget {
  static final _ownedCoach =
      ownedReadProvider(assignedCoachProvider, origin: 'home.coachCard');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final coachRead  = ref.watch(_ownedCoach);
    final owner      = ref.watch(paymentAccountProvider);
    final coach      = coachRead.value;
    final coachName  = coach == null ? null
        : '${coach['first_name'] ?? ''} ${coach['last_name'] ?? ''}'.trim();
    final avatarUrl  = coach?['avatar_url'] as String?;

    if (coachRead.isLoading || coach == null) return const SizedBox.shrink();

    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.03),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: Colors.white.withValues(alpha: 0.07))),
        child: IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(width: 3, color: const Color(0xFFB06BFF)),
            Expanded(child: Padding(
              padding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
              // UX-1: with large text the Rate button goes under the name;
              // beside it, it pushed the row off the card at 3×.
              child: Builder(builder: (context) {
                final large = _largeText(context);
                final avatar = Container(
                    width: 40, height: 40,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _C.brand.withValues(alpha: 0.14),
                      border: Border.all(
                        color: _C.brand.withValues(alpha: 0.3), width: 1)),
                    child: ClipOval(child: avatarUrl != null
                      ? Image.network(avatarUrl, fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => _CoachAvatar())
                      : _CoachAvatar()));
                final name = Text(
                      coachName != null ? 'Coach $coachName' : 'Your Coach',
                      maxLines: large ? 2 : 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white,
                        fontSize: 14.5, fontWeight: FontWeight.w700));
                final rate = GestureDetector(
                    // Drawn for [owner]; a tap after they left (no frame yet)
                    // opens nothing for whoever is signed in now.
                    onTap: () {
                      if (!stillSignedIn(owner)) return;
                      _showRateCoachDialog(context, coach['id'] as String);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.06),
                        borderRadius: BorderRadius.circular(13),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.10))),
                      child: Row(mainAxisSize: MainAxisSize.min, children: const [
                        Icon(Icons.star_rounded, color: Color(0xFFFFD34D), size: 14),
                        SizedBox(width: 6),
                        Text('Rate', style: TextStyle(color: Colors.white,
                          fontSize: 12.5, fontWeight: FontWeight.w600)),
                      ])));
                if (large) {
                  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      avatar,
                      const SizedBox(width: 11),
                      Expanded(child: name),
                    ]),
                    const SizedBox(height: 8),
                    Align(alignment: Alignment.centerRight, child: rate),
                  ]);
                }
                return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  avatar,
                  const SizedBox(width: 11),
                  Expanded(child: Row(children: [
                    Flexible(child: name),
                  ])),
                  const SizedBox(width: 8),
                  rate,
                ]),
              ]);
              }),
            )),
          ]),
        ),
      ),
    );
  }
}

/// The card is private and drawn deep in the home screen (only in coach-guided
/// mode); tests mount it alone, as they open the dialog below.
@visibleForTesting
Widget coachCardForTest() => _CoachCard();

/// Shown inside the Rate Your Coach dialog when the review was not stored.
const kReviewOfflineMessage =
    "Couldn't submit your review — check your connection and try again.";
const kReviewFailedMessage =
    "Couldn't submit your review — try again in a moment. "
    'If it keeps happening, contact support.';
const kReviewSignedOutMessage =
    "Couldn't submit your review — you're signed out. Sign in and try again.";

/// The dialog is private and opened from deep in the home screen; tests open
/// it directly rather than standing up the whole dashboard.
@visibleForTesting
void showRateCoachDialogForTest(BuildContext context, String coachId) =>
    _showRateCoachDialog(context, coachId);

// P0-FL-62a1 (A-15, W13) · the review is the member's who OPENED the dialog.
// It read the signed-in id at Submit, so A's open dialog (A's coach, A's stars
// and words) was written as B's review of A's coach once B signed in. The
// owner is taken here, as the dialog opens; the dialog closes itself, emptied,
// when they leave ([OpenedByAccount]); the owner is checked again before the
// upsert and after it, and the row is stamped with it. Nothing about A's
// review is said to anybody else.
void _showRateCoachDialog(BuildContext context, String coachId) {
  final owner = signedInUid();
  // M27 · B4 · D-04: the container of the generation the dialog opened in
  // (none where the card or dialog is built with no provider scope).
  final container = context
      .findAncestorWidgetOfExactType<UncontrolledProviderScope>()
      ?.container;
  int selectedStars = 5;
  final textCtrl = TextEditingController();
  bool saving = false;
  String? error;
  showDialog(
    context: context,
    useRootNavigator: true,
    builder: (dialogCtx) => OpenedByAccount(owner: owner, child: StatefulBuilder(
      builder: (dialogCtx, setSt) => AlertDialog(
        // UX-6: with the keyboard up on a short phone (or large text) the
        // stars, the field and Submit did not fit, and the dialog overflowed.
        scrollable: true,
        // Review of UX-6: under 360 dp the default 40 dp margins left the
        // five 44 dp stars too little room; 16 dp fits them at their size.
        insetPadding: EdgeInsets.symmetric(
          horizontal: MediaQuery.sizeOf(dialogCtx).width < 360 ? 16 : 40,
          vertical: 24),
        backgroundColor: const Color(0xFF1E1E20),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text('Rate Your Coach',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('How has your coaching experience been?',
            style: TextStyle(color: Color(0xFFCFC2D6), fontSize: 13)),
          const SizedBox(height: 16),
          // Five 44 × 44 star buttons (220 dp), named "1 star" … "5 stars",
          // the chosen one selected; the whole slot takes a tap, not only
          // the icon (review of UX-6). The dialog's margin above fits them at
          // their size from 320 dp; the FittedBox only guards a narrower
          // window (icons, not text).
          FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: List.generate(5, (i) => Semantics(
              container: true,
              button: true,
              selected: i + 1 == selectedStars,
              label: i == 0 ? '1 star' : '${i + 1} stars',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setSt(() => selectedStars = i + 1),
                child: SizedBox(width: 44, height: 44, child: Center(
                  child: Icon(
                    i < selectedStars
                      ? Icons.star_rounded : Icons.star_outline_rounded,
                    color: const Color(0xFFA855F7), size: 36)))))))),
          const SizedBox(height: 16),
          TextField(
            controller: textCtrl,
            maxLines: 3,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            decoration: InputDecoration(
              hintText: 'Share your experience (optional)',
              hintStyle: const TextStyle(color: Color(0xFF666666)),
              filled: true,
              fillColor: const Color(0xFF0B0B0D),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14, vertical: 10),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Color(0xFF2A2A3D))),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Color(0xFF2A2A3D))))),
          if (error != null) ...[
            const SizedBox(height: 12),
            Semantics(
              liveRegion: true,
              child: Text(error!,
                style: const TextStyle(color: Color(0xFFFFB4AB), fontSize: 12.5))),
          ],
        ]),
        actions: [
          TextButton(
            onPressed: () =>
                Navigator.of(dialogCtx, rootNavigator: true).pop(),
            child: const Text('Cancel',
              style: TextStyle(color: Color(0xFF666666)))),
          TextButton(
            // P0-FL-9. The upsert did not ask for its row back and every
            // failure was `catch (_) { saving = false; }` — the dialog just
            // stopped spinning with nothing said. It now requests the row,
            // treats none as a failure, and says so inside the dialog.
            //
            // THE CLIENT-SIDE RATING RECOMPUTE IS GONE. It re-read every
            // review and wrote the coach's user_profiles.rating_avg /
            // review_count. That write could never take effect: a client has
            // no UPDATE right on another user's profile row, and migration
            // 115's enforce_profile_privilege() pins both columns to OLD for
            // every authenticated caller. The owner of the aggregate is
            // migration 045's coach_review_rollup trigger — but that rollup is
            // currently BLOCKED by the same 115 pin (open backend defect,
            // recorded in the ledger: ratings stop updating after 115). The
            // client must still not write it; the fix belongs server-side.
            onPressed: saving ? null : () async {
              // Opened signed out: there is nobody to write as.
              if (owner == null) {
                setSt(() { saving = false; error = kReviewSignedOutMessage; });
                return;
              }
              // Another member (or nobody) is signed in now: nothing is sent,
              // and the dialog is closing itself with A's words in it.
              if (stoppedFor(owner, 'home.rateCoach', 'Rating your coach')) {
                textCtrl.clear();
                return;
              }
              setSt(() { saving = true; error = null; });
              try {
                final rows = await Supabase.instance.client
                    .from('coach_reviews').upsert({
                  'coach_id': coachId, 'client_id': owner,
                  'rating': selectedStars,
                  'review_text': textCtrl.text.trim().isEmpty
                    ? null : textCtrl.text.trim(),
                  'created_at': DateTime.now().toUtc().toIso8601String(),
                }, onConflict: 'coach_id,client_id').select('id');
                if (stoppedFor(owner, 'home.rateCoach', 'Rating your coach')) {
                  textCtrl.clear();
                  return;
                }
                if (rows.isEmpty) {
                  reportError('home.rateCoach',
                      StateError('coach_reviews upsert returned no row'));
                  setSt(() { saving = false; error = kReviewFailedMessage; });
                  return;
                }
              } catch (e, st) {
                reportError('home.rateCoach', e, st);
                // M32 · M27R · B4-F4: an answer that was lost may hide a
                // stored review: the coach's reviews are read again for its
                // writer (as on success below), so they show what the server
                // holds. The dialog still says it was not submitted.
                if (isNetworkFailure(e) && container != null) {
                  refreshForAccount(container, owner,
                      (live) => live.invalidate(coachReviewsProvider(coachId)));
                }
                if (accountLeft(owner)) { textCtrl.clear(); return; }
                setSt(() {
                  saving = false;
                  error = isNetworkFailure(e)
                      ? kReviewOfflineMessage : kReviewFailedMessage;
                });
                return;
              }
              // M27 · B4 · D-04: the coach's reviews (the marketplace's
              // reviews sheet) hold this review now: read again for the
              // member who wrote it, in their generation now (A -> B -> A
              // included), whether or not the dialog is still open.
              if (container != null) {
                refreshForAccount(container, owner,
                    (live) => live.invalidate(coachReviewsProvider(coachId)));
              }
              if (dialogCtx.mounted) {
                Navigator.of(dialogCtx, rootNavigator: true).pop();
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                  content: OwnedText('Review submitted! Thank you.', owner: owner),
                  backgroundColor: const Color(0xFFA855F7)));
              }
            },
            child: saving
              ? const SizedBox(width: 16, height: 16,
                  child: CircularProgressIndicator(
                    color: Color(0xFFA855F7), strokeWidth: 2))
              : const Text('Submit', style: TextStyle(color: Color(0xFFA855F7),
                  fontWeight: FontWeight.w700))),
        ],
      ),
    )),
  );
}

class _CoachAvatar extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Container(
    color: _C.surfContHigh,
    child: const Icon(Icons.person_rounded, color: _C.primary, size: 22));
}
