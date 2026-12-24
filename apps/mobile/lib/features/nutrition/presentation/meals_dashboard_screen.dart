import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import '../../../core/widgets/chip_strip.dart';
import '../../../core/widgets/named_icon_button.dart';
import 'widgets/nutrition_load_failed.dart';
import 'widgets/pill_tab.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthState, Supabase;
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/utils/decimal_input.dart';
import '../../auth/domain/auth_provider.dart';
import '../data/nutrition_service.dart';
import '../data/models/food_model.dart';
import '../domain/meal_row.dart' show mealTypeLabel, mealTypeOrder;
import '../domain/nutrition_provider.dart' hide nutritionServiceProvider;
import '../../coaching_mode/domain/coaching_mode_provider.dart';
import 'widgets/food_added_dialog.dart';
import 'widgets/ai_scan_view.dart';
import 'widgets/barcode_scan_view.dart';
import 'nutrition_palette.dart';
import 'widgets/meal_row_tile.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';
import '../../../core/widgets/spread_wrap.dart';
import '../../../core/time/local_day.dart';

// ── Colors ─────────────────────────────────────────────────────────────────
// The palette moved to `nutrition_palette.dart` so `MealRowTile` could be
// extracted without copying it into a 78th file that declares its own colours
// (H-D2). Aliased so the 1,490 lines below are untouched.
const _bg    = nutBg;
const _card  = nutCard;
const _brand = nutBrand;
const _white = nutWhite;
const _grey  = nutGrey;
const _blue  = nutBlue;

// ── Providers ──────────────────────────────────────────────────────────────
final _svcProvider = Provider<NutritionService>((ref) => NutritionService());

/// Public so FIT-022's failure card can retry it.
/// Today's totals: the shared read (`todayNutritionProvider`), so a meal logged
/// on any screen refreshes this one too.
final nutritionTotalsProvider = todayNutritionProvider;

// Read again on each visit: a meal logged on another screen appears here.
final _logsForDateProvider =
    FutureProvider.autoDispose.family<List<Map<String, dynamic>>, DateTime>((ref, date) async {
  final svc = ref.watch(_svcProvider);
  return readForMember(ref, () => svc.getLogsForDate(date));
});

// ── Screen ─────────────────────────────────────────────────────────────────
class MealsDashboardScreen extends ConsumerStatefulWidget {
  const MealsDashboardScreen({super.key});
  @override
  ConsumerState<MealsDashboardScreen> createState() =>
      _MealsDashboardScreenState();
}

class _MealsDashboardScreenState
    extends ConsumerState<MealsDashboardScreen> {
  late DateTime _selectedDate;
  String _mealFilter = 'breakfast';
  // Glasses tapped on this screen. It began at 3, so every visit showed
  // "3 / 8" glasses drunk before the member had tapped anything. Not saved.
  // Theirs alone: whoever taps next starts from none.
  ({String? uid, int glasses}) _water = (uid: null, glasses: 0);

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  // M18 · NP-5: the day is the app's (`localDayProvider`, CL-9), not the
  // one this screen opened on. Left open over midnight, Meals stayed on
  // yesterday: no totals or water card (drawn only for today), no chip for
  // the new day, a breakfast logged then not in the list shown. When the
  // day moves, a screen that was showing today moves with it; a past day
  // the member chose stays chosen.
  @override
  void initState() {
    super.initState();
    // Review F3: the app's day moves on a resume only, so an app kept in the
    // foreground across midnight still holds yesterday. Meals opens on the
    // clock's day and moves the app's day on — after this frame, as a
    // provider is not written while widgets build.
    final day = ProviderScope.containerOf(context, listen: false)
        .read(localDayProvider.notifier);
    final now = localDayOf(localNow());
    _selectedDate = now;
    if (day.state != now) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (day.state != now) day.state = now;
      });
    }
  }

  bool get _isToday => _selectedDate == ref.watch(localDayProvider);

  List<Widget> _innerChildren(BuildContext context) {
    // Drawn for the member signed in, and only what was read for them.
    ref.watch(currentUserProvider.select((u) => u?.id));
    final logs    = ownRead(ref.watch(_logsForDateProvider(_selectedDate)));
    final totals  = ownRead(ref.watch(nutritionTotalsProvider));
    final goals   = ownRead(ref.watch(nutritionGoalsProvider));
    final today   = totals.value;
    final targets = goals.value;
    final owner   = _signedIn;
    final glasses = _water.uid == owner ? _water.glasses : 0;
    final items = <Widget>[
      _MealTabs(
        active: _mealFilter,
        onSelect: (t) => setState(() => _mealFilter = t)),
      const SizedBox(height: 16),
    ];
    // This member's read failed, and nothing of theirs was read before it.
    final totalsFailed = today == null && totals.error != null;
    if (_isToday && totalsFailed) {
      // FIT-022 · "Loading & failure". Until now a failed totals read rendered
      // `?? 0.0` — a client who had logged three meals was shown **zero
      // calories**, and may well have logged them again.
      //
      // The board's own words for this exact frame, and its annotation: "the
      // failure state names what did NOT happen … because the fear a failed
      // screen creates is data loss, not inconvenience."
      items.addAll([
        const NutritionLoadFailed(),
        const SizedBox(height: 12),
      ]);
    } else if (_isToday) {
      items.addAll([
        // A refresh that failed: what was read for them stays up, and it is said.
        if (totals.error != null)
          SectionLoadFailure(
            what: "today's totals",
            error: totals.error,
            busy: totals.busy,
            detail: 'Showing what was last loaded.',
            onRetry: () => ref.invalidate(nutritionTotalsProvider)),
        if (targets != null && goals.error != null)
          SectionLoadFailure(
            what: 'your targets',
            error: goals.error,
            busy: goals.busy,
            detail: 'Showing what was last loaded.',
            onRetry: () => ref.invalidate(nutritionGoalsProvider)),
        // Targets that could not be read are not shown -- not replaced by
        // defaults that read as the client's plan (nor advice built on them).
        if (targets == null && goals.error != null) ...[
          const NutritionTargetsLoadFailed(),
          const SizedBox(height: 12),
        ] else if (today == null || targets == null)
          const Padding(
            padding: EdgeInsets.all(40),
            child: Center(child: CircularProgressIndicator(color: _brand)))
        else ...[
          _CalorieCard(
            cal:     today['calories'] ?? 0.0,
            protein: today['protein']  ?? 0.0,
            carbs:   today['carbs']    ?? 0.0,
            fat:     today['fat']      ?? 0.0,
            calGoal:     targets['calories'] ?? 2000.0,
            proteinGoal: targets['protein']  ?? 120.0,
            carbGoal:    targets['carbs']    ?? 220.0,
            fatGoal:     targets['fat']      ?? 65.0),
          const SizedBox(height: 12),
          _CoachCard(
            protein: today['protein']  ?? 0.0,
            cal:     today['calories'] ?? 0.0,
            proteinGoal: targets['protein']  ?? 120.0,
            calGoal:     targets['calories'] ?? 2000.0),
          const SizedBox(height: 12),
        ],
        _WaterCard(
          glasses: glasses,
          onTap: (i) {
            if (_signedIn != owner) {
              reportError('MealsDashboard.water.identity',
                  StateError('water: the signed-in account changed'));
              return;
            }
            setState(() => _water =
                (uid: owner, glasses: i + 1 == glasses ? i : i + 1));
          }),
        const SizedBox(height: 12),
      ]);
    }
    final all = logs.value;
    if (logs.error != null) {
      items.add(SectionLoadFailure(
        what: 'your meals',
        error: logs.error,
        busy: logs.busy,
        detail: all == null ? null : 'Showing what was last loaded.',
        onRetry: () => ref.invalidate(_logsForDateProvider(_selectedDate))));
    } else if (all == null) {
      items.add(const Padding(
        padding: EdgeInsets.all(40),
        child: Center(child: CircularProgressIndicator(color: _brand))));
    }
    if (all != null) {
      final meals = all
        .where((m) => (m['meal_type'] as String?) == _mealFilter)
        .toList();
      items.add(meals.isEmpty
        ? _EmptyMeals(
            mealType: mealTypeLabel(_mealFilter)!.toLowerCase(),
            onAdd: () => _showAddSheet(context))
        : Column(
            children: meals.map((m) => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: MealRowTile(meal: m))).toList()));
    }
    items.add(const SizedBox(height: 16));
    return items;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<DateTime>(localDayProvider, (was, now) {
      if (was != null && now != was && _selectedDate == was) {
        setState(() => _selectedDate = now);
      }
    });
    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: Column(
          children: [
            _Header(
              onAdd: () => _showAddSheet(context),
              onScan: () => _showAddSheet(context, mode: 'ai_scan')),
            Expanded(
              child: RefreshIndicator(
                color: _brand,
                backgroundColor: _card,
                onRefresh: () async {
                  ref.invalidate(nutritionTotalsProvider);
                  ref.invalidate(_logsForDateProvider(_selectedDate));
                },
                child: SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _DateStrip(
                        // A new day is a new strip, ending on it (NP-5).
                        key: ValueKey(ref.watch(localDayProvider)),
                        today: ref.watch(localDayProvider),
                        selected: _selectedDate,
                        onSelect: (d) => setState(() {
                          _selectedDate = d;
                          ref.invalidate(_logsForDateProvider(d));
                        })),
                      // Modality banner
                      Builder(builder: (ctx) {
                        final mode = ref.watch(coachingModeProvider);
                        if (mode == CoachingMode.aiGuided) {
                          return GestureDetector(
                            onTap: () => context.push('/ai-nutrition'),
                            child: Container(
                              margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              decoration: BoxDecoration(
                                color: const Color(0xFF06B6D4).withValues(alpha: 0.08),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFF06B6D4).withValues(alpha: 0.25))),
                              child: Row(children: [
                                const Icon(Icons.auto_awesome, color: Color(0xFF06B6D4), size: 14),
                                const SizedBox(width: 8),
                                const Expanded(child: Text(
                                  'AI-Guided — get an AI meal plan & smart suggestions',
                                  style: TextStyle(color: Color(0xFF06B6D4), fontSize: 12))),
                                const Icon(Icons.chevron_right_rounded, color: Color(0xFF06B6D4), size: 16),
                              ])));
                        }
                        if (mode == CoachingMode.coachGuided) {
                          return Container(
                            margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                            decoration: BoxDecoration(
                              color: const Color(0xFF6FFBBE).withValues(alpha: 0.06),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: const Color(0xFF6FFBBE).withValues(alpha: 0.2))),
                            child: const Row(children: [
                              Icon(Icons.person_outline_rounded, color: Color(0xFF6FFBBE), size: 14),
                              SizedBox(width: 8),
                              Expanded(child: Text(
                                'Coach-Guided — your coach can view your nutrition logs',
                                style: TextStyle(color: Color(0xFF6FFBBE), fontSize: 12))),
                            ]));
                        }
                        return const SizedBox.shrink();
                      }),
                      const Divider(
                        height: 1, thickness: 1,
                        color: Color(0xFF1E1E30)),
                      const SizedBox(height: 16),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: _innerChildren(context))),
                    ])))),
          ])));
  }

  void _showAddSheet(BuildContext context, {String mode = 'manual'}) {
    // M26 · W4 · M26-TRI-04: taken before the meal is written. The refresh
    // follows the account (refreshForAccount): after A -> B -> A this screen
    // and the sheet are gone, and `if (mounted)` skipped A's new generation.
    // Every open day's list is re-read: A's new screen draws its own day.
    final container = ProviderScope.containerOf(context, listen: false);
    final owner = _signedIn;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      // Opened on the tab the member is on: a meal added from Dinner is a dinner.
      builder: (_) => AddMealSheet(
          initialMode: mode, initialMealType: _mealFilter, onLogged: () async {
        await Future.delayed(const Duration(milliseconds: 300));
        refreshForAccount(container, owner, (live) {
          live.invalidate(_logsForDateProvider);
          refreshAfterMealLogged(live.invalidate);
        });
      }));
  }
}

// ── Header ─────────────────────────────────────────────────────────────────
class _Header extends StatelessWidget {
  final VoidCallback onAdd;
  final VoidCallback onScan;
  const _Header({required this.onAdd, required this.onScan});

  @override
  Widget build(BuildContext context) => Container(
    color: _bg,
    padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
    child: Row(children: [
      // Was an unnamed 30 px chevron — an A-G8 site. `Back` is the package's
      // own word, declared 69 times.
      NamedIconButton(
        label: 'Back',
        onTap: () => context.canPop() ? context.pop() : context.go('/home'),
        child: const Icon(Icons.chevron_left, color: _brand, size: 30)),
      const Expanded(
        child: Text('Nutrition',
          textAlign: TextAlign.center,
          style: TextStyle(color: _white, fontSize: 18,
            fontWeight: FontWeight.w700))),
      // FIT-003's header declares two icon-only controls that were not on the
      // screen at all:
      //
      //   <button class="ph ph-scan"        aria-label="Scan a meal">
      //   <button class="ph ph-list-checks" aria-label="Meal plan">
      //
      // `Meal plan` opens `/meal-plan`, which is REGISTERED and which nothing
      // in the app navigated to — an orphaned route, the same shape `/activity`
      // was in before FIT-001's nav work. This is its door.
      NamedIconButton(
        label: 'Scan a meal',
        onTap: onScan,
        child: const Icon(Icons.qr_code_scanner, color: _brand, size: 22)),
      NamedIconButton(
        label: 'Meal plan',
        onTap: () => context.go('/meal-plan'),
        child: const Icon(Icons.checklist_rtl, color: _brand, size: 22)),
      // F-22: an unnamed 44 dp circle. FIT-003 declares "Log a meal" for this
      // control, and that is what `onAdd` opens — the add-meal sheet — so the
      // name is the package's own and describes what happens.
      Semantics(
        button: true,
        label: 'Log a meal',
        child: GestureDetector(
        onTap: onAdd,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 44, height: 44,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _brand,
            boxShadow: [BoxShadow(
              color: _brand.withValues(alpha: 0.55),
              blurRadius: 18, spreadRadius: 2)]),
          child: const Icon(Icons.add, color: _white, size: 26)))),
    ]));
}

// ── Date strip ─────────────────────────────────────────────────────────────
class _DateStrip extends StatefulWidget {
  final DateTime today, selected;
  final ValueChanged<DateTime> onSelect;
  const _DateStrip({super.key, required this.today, required this.selected,
    required this.onSelect});

  @override
  State<_DateStrip> createState() => _DateStripState();
}

class _DateStripState extends State<_DateStrip> {
  static const _months = ['Jan','Feb','Mar','Apr','May','Jun',
    'Jul','Aug','Sep','Oct','Nov','Dec'];
  // How far back the quick-scroll strip reaches; the calendar button below jumps
  // to any earlier date, so history is never truncated.
  static const _spanDays = 120;
  static const _itemW = 64.0;

  final ScrollController _sc = ScrollController();
  late final List<DateTime> _days; // oldest → today

  @override
  void initState() {
    super.initState();
    _days = mealStripDays(widget.today, _spanDays);
    // Land on "today" (the right edge) on first paint.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_sc.hasClients) _sc.jumpTo(_sc.position.maxScrollExtent);
    });
  }

  @override
  void dispose() { _sc.dispose(); super.dispose(); }

  bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  String _label(DateTime d) => '${_months[d.month - 1]} ${d.day}';

  Future<void> _pickDate() async {
    // M19 · RS-N3: the calendar ends where the strip ends (the app's day,
    // `localDayProvider`), not at `DateTime.now()`: left open over midnight it
    // offered a day the strip then drew as past, with no totals.
    final last = widget.today;
    final picked = await showDatePicker(
      context: context,
      initialDate: widget.selected.isAfter(last) ? last : widget.selected,
      firstDate: DateTime(2020),
      lastDate: last,
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.dark(
            primary: _brand, onPrimary: _white, surface: _card, onSurface: _white),
          dialogTheme: const DialogThemeData(backgroundColor: _bg)),
        child: child!),
    );
    if (picked != null) {
      widget.onSelect(DateTime(picked.year, picked.month, picked.day));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Mission 17 · UX-48: a fixed 64 x 40 cut the date off at large text (it
    // wrapped to two lines in a one-line box). Each chip is as wide as the
    // widest date needs (bold, as the selected one is) and as tall as a line,
    // never smaller than before.
    const widest = TextStyle(fontSize: 13, fontWeight: FontWeight.w700);
    var textW = 0.0;
    for (final label in {for (final d in _days) _label(d)}) {
      textW = max(textW, textLineSize(context, label, widest).width);
    }
    final itemW = max(_itemW, textW + 8 + 4);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(children: [
        Expanded(
          child: SizedBox(
            height: chipStripHeight(context, base: 40, style: widest, padding: 8),
            child: ListView.builder(
              controller: _sc,
              scrollDirection: Axis.horizontal,
              padding: EdgeInsets.zero,
              itemCount: _days.length,
              itemBuilder: (_, i) {
                final d = _days[i];
                final active = _sameDay(d, widget.selected);
                // M19 · NP-11: a button; the day shown says so (it was
                // shown by colour only).
                return MergeSemantics(child: Semantics(
                  button: true, selected: active,
                  child: GestureDetector(
                  onTap: () => widget.onSelect(d),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    width: itemW,
                    margin: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                    decoration: BoxDecoration(
                      color: active ? _brand : Colors.transparent,
                      borderRadius: BorderRadius.circular(22)),
                    alignment: Alignment.center,
                    child: Text(
                      _label(d),
                      style: TextStyle(
                        color: active ? _white : _grey,
                        fontSize: 13,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w400))))));
              }))),
        const SizedBox(width: 4),
        // Jump to any past date — history isn't limited to the visible strip.
        GestureDetector(
          onTap: _pickDate,
          child: Container(
            width: 40, height: 40,
            decoration: BoxDecoration(
              color: _card,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08))),
            alignment: Alignment.center,
            child: const Icon(Icons.calendar_month_rounded, color: _brand, size: 20))),
      ]));
  }
}

// ── Meal type tabs ─────────────────────────────────────────────────────────
// One tab per meal type `nutrition_logs.meal_type` allows. There were three
// (Breakfast, Lunch, Dinner) while the add sheet offers all five, and the list
// shows one tab's meals: a Snack or a Protein shake was logged, counted in the
// day's totals and never listed anywhere.
//
// Equal widths filling the card, as the three were; where five labels do not
// fit (a narrow phone, large text) each is as wide as the widest label and the
// row scrolls, rather than squeezing a label into broken lines.
class _MealTabs extends StatelessWidget {
  final String active;
  final ValueChanged<String> onSelect;
  const _MealTabs({required this.active, required this.onSelect});

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: _card,
      borderRadius: BorderRadius.circular(14)),
    padding: const EdgeInsets.all(4),
    child: LayoutBuilder(builder: (_, box) => SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: box.maxWidth),
        child: IntrinsicWidth(
          child: Row(children: [
            for (var i = 0; i < mealTypeOrder.length; i++)
              _MealTab(mealTypeLabel(mealTypeOrder[i])!, mealTypeOrder[i],
                active, onSelect,
                leftDivider: i > 0 &&
                    active != mealTypeOrder[i - 1] &&
                    active != mealTypeOrder[i]),
          ]))))));
}

class _MealTab extends StatelessWidget {
  final String label, value, active;
  final ValueChanged<String> onSelect;
  final bool leftDivider;
  const _MealTab(this.label, this.value, this.active, this.onSelect,
    {this.leftDivider = false});

  @override
  Widget build(BuildContext context) {
    final isActive = value == active;
    return Expanded(
      child: Row(children: [
        if (leftDivider)
          Container(width: 1, height: 20,
            color: _grey.withValues(alpha: 0.35)),
        // M18 · NP-11: a tab that says which is shown (as the Progress tabs).
        Expanded(
          child: MergeSemantics(child: Semantics(button: true, selected: isActive,
            child: GestureDetector(
            onTap: () => onSelect(value),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 10),
              decoration: BoxDecoration(
                gradient: isActive
                  ? const LinearGradient(
                      colors: [Color(0xFF7C3AED), Color(0xFFA855F7)])
                  : null,
                borderRadius: BorderRadius.circular(10)),
              alignment: Alignment.center,
              child: Text(label,
                style: TextStyle(
                  color: isActive ? _white : _grey,
                  fontSize: 14,
                  fontWeight: isActive
                    ? FontWeight.w700
                    : FontWeight.w500))))))),
      ]));
  }
}

// ── Calorie + macro card ───────────────────────────────────────────────────
class _CalorieCard extends StatelessWidget {
  final double cal, protein, carbs, fat;
  final double calGoal, proteinGoal, carbGoal, fatGoal;
  const _CalorieCard({required this.cal, required this.protein,
    required this.carbs, required this.fat,
    required this.calGoal, required this.proteinGoal,
    required this.carbGoal, required this.fatGoal});

  // M17 · UX-17: above 1.3× the figure goes under the ring and the macros
  // under both (the figure overflowed the 120 dp ring from 2×, and the macro
  // rows beside it had no room), as Home's score ring (UX-1).
  @override
  Widget build(BuildContext context) {
    final large = MediaQuery.textScalerOf(context).scale(12) > 12 * 1.3;
    final figure = <Widget>[
      // M18 · NP-3: rounded, as each meal row is (mealCalories): 379.6 read
      // "380" in its row and "379" here.
      Text(cal.round().toString(),
        style: const TextStyle(color: _white, fontSize: 28,
          fontWeight: FontWeight.w800, height: 1.0)),
      const Text('kcal',
        style: TextStyle(color: _grey, fontSize: 12)),
    ];
    final ring = SizedBox(width: 120, height: 120,
      child: Stack(alignment: Alignment.center, children: [
        CustomPaint(
          size: const Size(120, 120),
          painter: _HorseshoeRing(
            progress: calGoal == 0 ? 0 : (cal / calGoal).clamp(0.0, 1.0))),
        if (!large) Column(mainAxisSize: MainAxisSize.min, children: figure),
      ]));
    final macros = Column(children: [
      _MacroRow('Protein', protein, proteinGoal, 'g'),
      const SizedBox(height: 16),
      _MacroRow('Carbs',   carbs,   carbGoal,    'g'),
      const SizedBox(height: 16),
      _MacroRow('Fat',     fat,     fatGoal,     'g'),
    ]);
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(20)),
      child: large
          ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              // Horseshoe ring
              Center(child: ring),
              const SizedBox(height: 8),
              ...figure.map((w) => Center(child: w)),
              const SizedBox(height: 20),
              macros,
            ])
          : Row(children: [
              // Horseshoe ring
              ring,
              const SizedBox(width: 20),
              // Macro bars
              Expanded(child: macros),
            ]));
  }
}

class _MacroRow extends StatelessWidget {
  final String label, unit;
  final double value, goal;
  const _MacroRow(this.label, this.value, this.goal, this.unit);

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      // M17 · UX-17: the figures go under the name when both do not fit (a
      // Row: it overflowed, at 1× on 390 dp in the test font).
      SpreadWrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 2,
        children: [
        Text(label,
          style: const TextStyle(color: _white, fontSize: 13)),
        Text('${value.round()}/${goal.round()}$unit',
          style: const TextStyle(color: _grey, fontSize: 12)),
      ]),
      const SizedBox(height: 6),
      ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: LinearProgressIndicator(
          value: goal == 0 ? 0 : (value / goal).clamp(0.0, 1.0),
          backgroundColor: Colors.white.withValues(alpha: 0.08),
          valueColor: const AlwaysStoppedAnimation(_brand),
          minHeight: 5)),
    ]);
}

// ── Horseshoe ring painter ─────────────────────────────────────────────────
class _HorseshoeRing extends CustomPainter {
  final double progress;
  const _HorseshoeRing({required this.progress});

  // 270° arc, gap at bottom (7:30 → 4:30 clockwise over the top)
  static const _start = 3 * pi / 4;  // 135°
  static const _sweep = 3 * pi / 2;  // 270°
  static const _sw    = 13.0;

  @override
  void paint(Canvas canvas, Size size) {
    final c    = Offset(size.width / 2, size.height / 2);
    final r    = size.width / 2 - _sw / 2 - 2;
    final rect = Rect.fromCircle(center: c, radius: r);

    // Dark track
    canvas.drawArc(rect, _start, _sweep, false,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.07)
        ..strokeWidth = _sw
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round);

    // Gradient arc (always full — represents goal boundary)
    canvas.drawArc(rect, _start, _sweep, false,
      Paint()
        ..shader = SweepGradient(
          startAngle: _start,
          endAngle: _start + _sweep,
          colors: const [Color(0xFF6366F1), Color(0xFFC084FC)],
        ).createShader(rect)
        ..strokeWidth = _sw
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round);
  }

  @override
  bool shouldRepaint(_HorseshoeRing old) => old.progress != progress;
}

// ── Coach card ─────────────────────────────────────────────────────────────
class _CoachCard extends StatelessWidget {
  final double protein, cal, proteinGoal, calGoal;
  const _CoachCard({required this.protein, required this.cal,
    required this.proteinGoal, required this.calGoal});

  String get _message {
    // M24 · M23-NF-07: a negative upper bound threw ArgumentError here. The
    // bound is floored at 0 (-0.0 too, REVIEW_M M-6); `need` is then the
    // existing lower bound, 0.
    final need = (proteinGoal - protein)
        .clamp(0, proteinGoal > 0 ? proteinGoal : 0).round();
    if (protein < proteinGoal * 0.3) {
      return 'You still need ${need}g protein today. Try adding '
          'chicken, Greek yogurt, or a protein shake.';
    }
    if (cal < calGoal * 0.5) {
      return 'You\'re halfway there! Keep fueling up with '
          'balanced, protein-rich meals.';
    }
    return 'Great progress today! Stay consistent and hit your '
        'remaining macro targets.';
  }

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: _card,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: _brand.withValues(alpha: 0.45)),
      boxShadow: [
        BoxShadow(
          color: _brand.withValues(alpha: 0.18),
          blurRadius: 20, spreadRadius: -4),
      ]),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      // M17 · UX-17: the title wraps (it overflowed from 1.3× on 360 dp).
      Row(children: const [
        Icon(Icons.auto_awesome, color: Color(0xFFA855F7), size: 16),
        SizedBox(width: 6),
        Flexible(
          child: Text('Nutrition Insight',
            style: TextStyle(color: Color(0xFFA855F7), fontSize: 13,
              fontWeight: FontWeight.w700, letterSpacing: 0.3))),
      ]),
      const SizedBox(height: 6),
      Text(_message,
        style: const TextStyle(color: _grey, fontSize: 14, height: 1.45)),
    ]));
}

// ── Water card ─────────────────────────────────────────────────────────────
class _WaterCard extends StatelessWidget {
  final int glasses;
  final ValueChanged<int> onTap;
  const _WaterCard({required this.glasses, required this.onTap});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: _card,
      borderRadius: BorderRadius.circular(16)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Water',
        style: TextStyle(color: _white, fontSize: 16,
          fontWeight: FontWeight.w700)),
      const SizedBox(height: 12),
      Row(children: [
        Expanded(
          child: Row(
            children: List.generate(8, (i) => Expanded(
              child: GestureDetector(
                onTap: () => onTap(i),
                child: Icon(
                  i < glasses
                    ? Icons.water_drop
                    : Icons.water_drop_outlined,
                  color: i < glasses
                    ? _blue
                    : _grey.withValues(alpha: 0.35),
                  size: 24)))))),
        const SizedBox(width: 8),
        Text('$glasses / 8',
          style: const TextStyle(color: _grey, fontSize: 12)),
      ]),
    ]));
}

// ── Meal card ──────────────────────────────────────────────────────────────
class _EmptyMeals extends StatelessWidget {
  final String mealType;
  final VoidCallback onAdd;
  const _EmptyMeals({required this.mealType, required this.onAdd});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(28),
    decoration: BoxDecoration(
      color: _card,
      borderRadius: BorderRadius.circular(16)),
    child: Column(children: [
      Icon(Icons.restaurant_outlined,
        color: _brand.withValues(alpha: 0.4), size: 36),
      const SizedBox(height: 12),
      // M18 · NP-4: an appended "s" read "No lunchs logged".
      Text('No ${mealType.endsWith('ch') ? '${mealType}es' : '${mealType}s'} logged',
        style: const TextStyle(color: _white, fontSize: 15,
          fontWeight: FontWeight.w600)),
      const SizedBox(height: 4),
      Text('Track your $mealType to hit your goals',
        style: TextStyle(color: _grey.withValues(alpha: 0.7), fontSize: 12)),
      const SizedBox(height: 14),
      // M19 · NP-11: a button.
      MergeSemantics(child: Semantics(button: true, child: GestureDetector(
        onTap: onAdd,
        child: Text('+ Log a meal',
          style: const TextStyle(color: _brand, fontSize: 13,
            fontWeight: FontWeight.w600))))),
    ]));
}

// ── Add Meal Sheet ─────────────────────────────────────────────────────────
class AddMealSheet extends ConsumerStatefulWidget {
  final VoidCallback onLogged;

  /// Which input the sheet opens on. FIT-003 declares a header `Scan a meal`
  /// control **and** a `Scan` tab inside this sheet; the header one is the
  /// short way to the same place, so it opens the sheet already on it rather
  /// than asking the client to find the tab.
  final String initialMode;

  /// The meal type the sheet opens on: the dashboard tab the member was on.
  /// One `nutrition_logs.meal_type` does not allow opens on breakfast.
  final String initialMealType;

  /// Injectable for widget tests; production passes null and the state
  /// constructs its own.
  @visibleForTesting
  final NutritionService? service;

  const AddMealSheet({
    super.key,
    required this.onLogged,
    this.initialMode = 'manual',
    this.initialMealType = 'breakfast',
    this.service,
  });
  @override
  ConsumerState<AddMealSheet> createState() => AddMealSheetState();
}

class AddMealSheetState extends ConsumerState<AddMealSheet> {
  late final NutritionService _svc =
      widget.service ?? NutritionService(forUid: _owner);
  final _searchCtrl = TextEditingController();
  late String _inputMode = widget.initialMode;
  Food?  _selected;
  late String _mealType = mealTypeOrder.contains(widget.initialMealType)
      ? widget.initialMealType
      : 'breakfast';
  bool   _saving    = false;

  /// The product last scanned, when it does not give all its values: not
  /// logged (a value not given is not 0), said, and offered for manual entry.
  ({Food known, String missing})? _incomplete;
  List<Food> _filtered = [];
  bool   _searchingOnline = false;

  /// M17 · NUT-2: why the food database could not be searched for the text
  /// in the field; null when it was (or nothing was asked). It looked like a
  /// search that found nothing.
  String? _searchFailed;
  Timer? _debounce;
  final _meals = ['breakfast', 'lunch', 'dinner', 'snack', 'protein_shake'];
  final _logged = <String>{};   // names of items logged this session

  /// P0-FL-59e · the member who opened this sheet: the food picked or scanned
  /// in it is theirs, and so is the meal. It closes with them.
  late final String? _owner;
  StreamSubscription<AuthState>? _authSub;

  // An injected service (tests of the sheet alone) comes with no session.
  String? get _signedIn => widget.service != null
      ? null
      : Supabase.instance.client.auth.currentUser?.id;

  /// Whose meal the "Food Added!" dialog is (nobody's to follow, injected).
  ({String? uid})? get _dialogOwner =>
      widget.service != null ? null : (uid: _owner);

  void _followAccount() {
    if (!mounted || _signedIn == _owner) return;
    _debounce?.cancel();
    setState(() => _selected = _incomplete = null);
    final route = ModalRoute.of(context);
    final navigator = route?.navigator;
    if (route == null || navigator == null || !route.isActive) return;
    // With whatever this member opened over it.
    final root = Navigator.of(context, rootNavigator: true);
    if (!identical(root, navigator)) root.popUntil((r) => r is! PopupRoute);
    navigator.popUntil((r) => identical(r, route));
    if (!route.isFirst) navigator.removeRoute(route);
  }

  /// False (recorded, sheet closed) once someone else is signed in.
  bool _stillOwner(String what) {
    if (_signedIn == _owner) return true;
    reportError('AddMealSheet.identity',
        StateError('$what: the signed-in account changed'));
    _followAccount();
    return false;
  }

  @override
  void initState() {
    super.initState();
    if (widget.service == null) {
      _authSub = Supabase.instance.client.auth.onAuthStateChange.listen(
          (_) => _followAccount(),
          onError: (Object e, StackTrace s) =>
              reportError('AddMealSheet.onAuthStateChange', e, s));
    }
    _owner = _signedIn;
    _filtered = _svc.getSampleFoods();
    _searchCtrl.addListener(_onSearchChanged);
  }

  void _onSearchChanged() {
    final q = _searchCtrl.text;
    // Instant local results from the common-foods list.
    setState(() {
      _filtered = _svc.searchFoods(q);
      _searchFailed = null;
    });
    _debounce?.cancel();
    if (q.trim().length < 2) {
      setState(() => _searchingOnline = false);
      return;
    }
    // Debounced search: cached foods table first (instant/offline), then the
    // OpenFoodFacts network results — each merged in without duplicates.
    setState(() => _searchingOnline = true);
    _debounce = Timer(const Duration(milliseconds: 350), () async {
      // What one member typed is never searched for as another.
      if (!_stillOwner('food search')) return;
      void merge(List<Food> more) {
        if (!mounted || _signedIn != _owner || _searchCtrl.text != q) return;
        final seen = _filtered.map((f) => f.name.toLowerCase()).toSet();
        setState(() => _filtered = [..._filtered, ...more.where((f) => seen.add(f.name.toLowerCase()))]);
      }
      // Each failure is recorded by the search. A failed cache read alone is
      // not said: OpenFoodFacts' results include what the cache holds.
      try {
        merge(await _svc.searchFoodsCached(q));
      } catch (_) {}
      if (!mounted || !_stillOwner('food search')) return;
      Object? failure;
      try {
        merge(await _svc.searchFoodsOnline(q));
      } catch (e) {
        failure = e;
      }
      if (mounted && _searchCtrl.text == q) {
        setState(() {
          _searchingOnline = false;
          final error = failure;
          if (error != null && _signedIn == _owner) {
            _searchFailed = "Couldn't search the food database. "
                '${foodDatabaseUnreachable(error) ? 'Check your connection and try again.' : 'Try again in a moment.'}';
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  String _label(String m) =>
    m == 'protein_shake' ? 'Protein Shake'
      : m[0].toUpperCase() + m.substring(1);

  void _showMealError(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      backgroundColor: const Color(0xFFFFB4AB),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 5)));
  }

  Future<void> _logFood(Food f, double servings) async {
    // One tap, one meal (QAX-COR-05): _saving is set synchronously below, so a
    // second tap while the first save is in flight is ignored.
    if (_saving || !_stillOwner('meal')) return;
    // M18 · CL-1: a food with a value the database does not give is never
    // logged with it as 0; it is completed first (as a scanned product is).
    if (_unknownValues(f)) {
      _showAddCustomSheet(scanned: f);
      return;
    }
    setState(() => _saving = true);
    try {
      await _svc.logMeal(
        mealType:    _mealType,
        foodName:    f.name,
        calories:    f.calories * servings,
        protein:     f.protein  * servings,
        carbs:       f.carbs    * servings,
        fat:         f.fat      * servings,
        servingSize: f.servingSize * servings,
        servingUnit: f.servingUnit);
      // M26 · W4 · M26-TRI-04: the meal is in. While its member is signed in,
      // the screen's refresh runs whether this sheet is still open or not (it
      // follows the account); what the sheet does next needs it open too.
      if (_signedIn == _owner) widget.onLogged();
      if (!mounted || !_stillOwner('meal logged')) return;
      setState(() { _saving = false; _selected = null; _logged.add(f.name); });
      await FoodAddedDialog.show(context, owner: _dialogOwner,
        foodName: f.name,
        protein:  (f.protein * servings).round(),
        carbs:    (f.carbs   * servings).round(),
        fat:      (f.fat     * servings).round());
    } catch (e, st) {
      reportError('AddMealSheet._logFood', e, st);
      if (!mounted || !_stillOwner('meal')) return;
      // Mission 17 · CN-2 · the food, and the servings set for it, stay on
      // screen: nothing was logged, so Log is one tap again. It used to drop
      // back to the list and the member had to find the food again.
      setState(() => _saving = false);
      _showMealError('Could not log meal.');
    }
  }

  Future<void> _logFromScan(ScanResult r) async {
    // One tap, one meal (QAX-COR-05): _saving is set synchronously below, so a
    // second tap while the first save is in flight is ignored.
    if (_saving || !_stillOwner('meal')) return;
    setState(() => _saving = true);
    try {
      await _svc.logMeal(
        mealType:    _mealType,
        foodName:    r.name,
        calories:    r.calories,
        protein:     r.protein,
        carbs:       r.carbs,
        fat:         r.fat,
        servingSize: 1,
        servingUnit: 'serving');
      // M26 · W4 · M26-TRI-04: the meal is in. While its member is signed in,
      // the screen's refresh runs whether this sheet is still open or not (it
      // follows the account); what the sheet does next needs it open too.
      if (_signedIn == _owner) widget.onLogged();
      if (!mounted || !_stillOwner('meal logged')) return;
      setState(() => _saving = false);
      // Navigator's context, not this route's — see nutrition_screen.dart for
      // the reasoning. Popping deactivates this element; the NavigatorState's
      // context outlives the route it popped, and FoodAddedDialog reads no
      // inherited widget through the context it is handed.
      final navigator = Navigator.of(context);
      navigator.pop();
      FoodAddedDialog.show(navigator.context, owner: _dialogOwner,
        foodName: r.name,
        protein:  r.protein.round(),
        carbs:    r.carbs.round(),
        fat:      r.fat.round());
    } catch (e, st) {
      reportError('AddMealSheet._logScanned', e, st);
      if (!mounted || !_stillOwner('meal')) return;
      setState(() => _saving = false);
      _showMealError('Could not log meal.');
    }
  }

  /// Whether the product was taken (see [BarcodeFoundCallback]).
  bool _logFromBarcode(Map<String, dynamic> food) {
    // Nothing is logged here (see below); a scan while a meal is being saved
    // does not replace the food on screen. Not taken: the scanner scans again
    // (it waited for ever before: Mission 18, R6-F3).
    if (_saving || !_stillOwner('meal')) return false;
    final name    = food['name'] as String? ?? 'Scanned Food';
    double? given(String key) => (food[key] as num?)?.toDouble();
    final cal     = given('calories');
    final protein = given('protein');
    final carbs   = given('carbs');
    final fat     = given('fat');
    // A value the product does not give was logged as 0: a 0 kcal meal.
    if (cal == null || protein == null || carbs == null || fat == null) {
      final missing = [
        if (cal == null) 'calories',
        if (protein == null) 'protein',
        if (carbs == null) 'carbs',
        if (fat == null) 'fat',
      ];
      reportError('nutrition.barcode.incomplete',
          StateError('the product gives no ${missing.join(', ')}'));
      setState(() => _incomplete = (
            known: Food(
                id: 'barcode', name: name, brand: 'Custom',
                calories: cal ?? double.nan, protein: protein ?? double.nan,
                carbs: carbs ?? double.nan, fat: fat ?? double.nan,
                fiber: 0, sugar: 0, servingSize: 100, servingUnit: 'g'),
            missing: missing.length == 1
                ? missing.single
                : '${missing.sublist(0, missing.length - 1).join(', ')} and '
                    '${missing.last}',
          ));
      return true; // shown as incomplete: the view is replaced
    }
    // Its values are per 100 g (`lookupBarcode`). It was logged here, on the
    // scan, as "1 serving" of them: no amount asked, and a 100 g figure
    // recorded as a serving of any size. Picked instead, as a search result is
    // — 100 g a serving — and logged by the Log button at the servings chosen.
    setState(() {
      _incomplete = null;
      _inputMode = 'manual';
      _selected = Food(
          id: 'barcode', name: name, brand: 'Custom',
          calories: cal, protein: protein, carbs: carbs, fat: fat,
          fiber: 0, sugar: 0, servingSize: 100, servingUnit: 'g');
    });
    return true;
  }

  /// [scanned]: a product to complete (its values not given are NaN). It is
  /// picked once they are, ready to be logged.
  ///
  /// [name]: what the row offered to add ('Add "granola" manually') — it
  /// opened with the name blank (M17 · CN-12).
  void _showAddCustomSheet({Food? scanned, String? name}) {
    if (!_stillOwner('custom food')) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _CustomFoodSheet(
        mealType: _mealType,
        scanned: scanned,
        name: name,
        onSaved: (f) {
          if (!mounted || !_stillOwner('custom food')) return;
          setState(() {
            _svc.addCustomFood(f);
            // M17 · CN-4 · the list was reset to every sample food under the
            // query still in the search box. It keeps what the search found,
            // and the new food is listed last, to be picked.
            // M18 · review_post PL-5: a search result completed here takes its
            // incomplete row's place; it was listed twice (the "—" row kept,
            // and both marked logged once it was).
            final at = scanned == null
                ? -1
                : _filtered.indexWhere((x) => identical(x, scanned));
            _filtered = at < 0 ? [..._filtered, f] : ([..._filtered]..[at] = f);
            if (scanned == null) return;
            _incomplete = null;
            _inputMode = 'manual';
            _selected = f;
          });
        }));
  }

  @override
  Widget build(BuildContext context) =>
      // Nothing picked or scanned by one member is drawn for another.
      _signedIn == _owner ? _buildSheet(context) : const SizedBox.shrink();

  Widget _buildSheet(BuildContext context) => DraggableScrollableSheet(
    initialChildSize: 0.88,
    maxChildSize: 0.96,
    minChildSize: 0.5,
    builder: (_, scroll) => ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      child: Stack(children: [
        // Purple radial glow at top
        Positioned(
          top: -60, left: 0, right: 0,
          child: Container(
            height: 220,
            decoration: const BoxDecoration(
              gradient: RadialGradient(
                center: Alignment.topCenter,
                radius: 0.8,
                colors: [Color(0x55A855F7), Colors.transparent])))),

        // Sheet content
        Container(
          color: const Color(0xFF0A0A18),
          child: LayoutBuilder(builder: (context, box) {
            final large = _largeText(context);
            // A meal-type chip.
            Widget mealChip(String m) {
              final active = m == _mealType;
              // M19 · NP-11: a button; the chosen type says so.
              return MergeSemantics(child: Semantics(
                button: true, selected: active,
                child: GestureDetector(
                onTap: () => setState(() => _mealType = m),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 7),
                  decoration: BoxDecoration(
                    color: active
                      ? Colors.transparent
                      : const Color(0xFF1A1A2E),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: active
                        ? _brand
                        : Colors.white.withValues(alpha: 0.12),
                      width: active ? 1.5 : 1.0)),
                  child: Text(_label(m),
                    style: TextStyle(
                      color: active ? _brand : _grey,
                      fontSize: 13,
                      fontWeight: FontWeight.w600))))));
            }
            final top = Column(mainAxisSize: MainAxisSize.min, children: [
              // ── Title row ──────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                child: Row(children: [
                  const SizedBox(width: 36),
                  Expanded(
                    child: const Text('Log Meal',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: _white, fontSize: 26,
                        fontWeight: FontWeight.w800))),
                  // FIT-019 declares "Close". It was an unnamed 36 dp cross.
                  NamedIconButton(
                    label: 'Close',
                    onTap: () => Navigator.pop(context),
                    child: Container(
                      width: 36, height: 36,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: 0.1),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.2))),
                      child: const Icon(Icons.close,
                        color: _white, size: 18))),
                ])),
              const SizedBox(height: 20),

              // ── Manual / AI Scan toggle ─────────────────────────────
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Container(
                  // CN-11 · grows with the text (it was a fixed 54).
                  constraints: const BoxConstraints(minHeight: 54),
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.04),
                    borderRadius: BorderRadius.circular(large ? 28 : 999),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.08))),
                  // FIT-019 names these "Search", "Scan" and "Recent". The first
                  // two are label alignments to the locked design and describe
                  // what the tabs already do — the first searches foods, the
                  // second scans one.
                  //
                  // The third is NOT renamed. The design's slot is "Recent"; this
                  // one is Barcode, and they are different features. Renaming it
                  // would strand barcode scanning behind a label that promises
                  // something else, and deleting it would remove a shipped
                  // capability the design never said to remove. Recorded as
                  // OD-17 rather than resolved by guessing.
                  // CN-11 · past 1.3× the three stack: side by side, "Barcode"
                  // broke mid-word in a third of a narrow phone.
                  child: () {
                    final tabs = [
                      PillTab('Search',
                        _inputMode == 'manual',
                        () => setState(() => _inputMode = 'manual')),
                      PillTab('Scan',
                        _inputMode == 'ai_scan',
                        () => setState(() => _inputMode = 'ai_scan')),
                      PillTab('Barcode',
                        _inputMode == 'barcode',
                        () => setState(() => _inputMode = 'barcode')),
                    ];
                    return large
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: tabs)
                        : Row(children: [
                            for (final tab in tabs) Expanded(child: tab),
                          ]);
                  }())),
              const SizedBox(height: 16),

              // ── Meal type chips ─────────────────────────────────────
              // CN-11 · past 1.3× they wrap: the strip was a fixed 36 high.
              if (large)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Wrap(spacing: 8, runSpacing: 8,
                    children: [for (final m in _meals) mealChip(m)]))
              else
                // M17 · UX-51: at exactly 1.3x the strip was still a fixed
                // 36 and cut the chip words off; it now grows with them.
                ChipStrip(
                  base: 36,
                  style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w600),
                  padding: 17,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    itemCount: _meals.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 8),
                    itemBuilder: (_, i) => mealChip(_meals[i]))),
              const SizedBox(height: 14),

              // ── Search bar ──────────────────────────────────────────
              if (_inputMode == 'manual')
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: _brand.withValues(alpha: 0.5), width: 1.2)),
                    child: TextField(
                      controller: _searchCtrl,
                      style: const TextStyle(color: _white, fontSize: 15),
                      decoration: InputDecoration(
                        hintText: 'Search foods',
                        hintStyle: TextStyle(
                          color: _grey.withValues(alpha: 0.45), fontSize: 15),
                        prefixIcon: Icon(Icons.search,
                          color: _grey.withValues(alpha: 0.5), size: 22),
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 14)),
                      onTapOutside: (_) =>
                        FocusScope.of(context).unfocus()))),

              const SizedBox(height: 10),

              if (_searchingOnline && _inputMode == 'manual')
                const Padding(
                  padding: EdgeInsets.only(bottom: 8, left: 20, right: 20),
                  child: Row(children: [
                    SizedBox(width: 12, height: 12,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFA855F7))),
                    SizedBox(width: 8),
                    // M17 · UX-42: it overflowed on a 320 dp phone and from
                    // 1.3x; it takes the rest of the line and wraps.
                    Expanded(
                      child: Text('Searching food database…',
                        style: TextStyle(color: Color(0xFF888898), fontSize: 12))),
                  ])),
              if (!_searchingOnline && _searchFailed != null &&
                  _inputMode == 'manual')
                Padding(
                  padding: const EdgeInsets.only(bottom: 8, left: 20, right: 20),
                  child: Semantics(
                    liveRegion: true,
                    child: Row(children: [
                      const Icon(Icons.cloud_off_rounded,
                          size: 14, color: Color(0xFFFFB4AB)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(_searchFailed!,
                            style: const TextStyle(
                                color: Color(0xFFFFB4AB), fontSize: 12))),
                    ]))),

              // ── Body ────────────────────────────────────────────────
            ]);
            // Mission 17 · CN-11 · past 1.3× the part above the list, scan or
            // food detail is held to 45% of the sheet and scrolls within it:
            // grown with the text it left the list no room at all (a food on
            // a 320 dp phone at 1.3× could not be reached).
            return Column(children: [
              const SizedBox(height: 12),
              if (large)
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: box.maxHeight * 0.45),
                  child: SingleChildScrollView(child: top))
              else
                top,
              Expanded(
                child: _inputMode == 'barcode'
                  ? _incomplete != null
                    ? _IncompleteProduct(
                        name: _incomplete!.known.name,
                        missing: _incomplete!.missing,
                        onManual: () =>
                            _showAddCustomSheet(scanned: _incomplete?.known),
                        // A new scanner: the one before waits for its meal.
                        onScanAgain: () => setState(() => _incomplete = null))
                    : BarcodeScanView(onFound: _logFromBarcode)
                  : _inputMode == 'ai_scan'
                  ? AiScanView(
                      onAccept: _logFromScan,
                      // FIT-020 names the save button after the meal chip the
                      // client selected, and offers a way back to search.
                      mealType: _label(_mealType),
                      onSearchInstead: () => setState(() => _inputMode = 'manual'))
                  : _selected != null
                  ? _FoodDetail(
                      key: ValueKey(_selected!.name),
                      food:   _selected!,
                      saving: _saving,
                      onLog:  (s) => _logFood(_selected!, s),
                      onBack: () => setState(() => _selected = null))
                  : ListView.builder(
                      controller: scroll,
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                      itemCount: _filtered.length + 1,
                      itemBuilder: (_, i) {
                        if (i == _filtered.length) {
                          return _AddCustomRow(
                            query: _searchCtrl.text,
                            onTap: () => _showAddCustomSheet(
                                name: _searchCtrl.text.trim()));
                        }
                        final f = _filtered[i];
                        return _FoodRow(
                          food: f,
                          logged: _logged.contains(f.name),
                          // M18 · CL-1: one with an unknown value is
                          // completed first, as a scanned product is.
                          onSelect: () => _unknownValues(f)
                              ? _showAddCustomSheet(scanned: f)
                              : setState(() => _selected = f),
                          onQuickAdd: () => _logFood(f, 1.0));
                      })),
            ]);
          })),
      ])));
}

// ── A scanned product that does not give all its values ────────────────────
/// Text is scaled past 1.3×: side-by-side pieces go under one another instead
/// of being squeezed or clipped (CN-11; as Activity's and Directory's,
/// P0-FL-58).
bool _largeText(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(12) > 12 * 1.3;

/// How wide [text] is on one line, as it will be drawn (style and scale).
/// As Home's (UX-1).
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

class _IncompleteProduct extends StatelessWidget {
  final String name, missing;
  final VoidCallback onManual, onScanAgain;
  const _IncompleteProduct({required this.name, required this.missing,
    required this.onManual, required this.onScanAgain});

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(24),
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Semantics(
        liveRegion: true,
        container: true,
        child: Text(
          "Couldn't read the $missing for $name — add it manually, or scan it "
          'again. Nothing was logged.',
          textAlign: TextAlign.center,
          style: const TextStyle(color: _white, fontSize: 15, height: 1.4))),
      const SizedBox(height: 20),
      ElevatedButton(
        onPressed: onManual,
        style: ElevatedButton.styleFrom(minimumSize: const Size(44, 48)),
        child: const Text('Add manually', textAlign: TextAlign.center)),
      const SizedBox(height: 8),
      TextButton(
        onPressed: onScanAgain,
        style: TextButton.styleFrom(
          minimumSize: const Size(44, 48), foregroundColor: _brand),
        child: const Text('Scan again', textAlign: TextAlign.center)),
    ]));
}

/// The date strip's days, oldest first, ending on [now]'s date: [span] days
/// back, then today. M18 · CL-2: by calendar date: a 24 h step back across a
/// spring DST change landed on 23:00 the date before (one date twice, one
/// skipped).
@visibleForTesting
List<DateTime> mealStripDays(DateTime now, int span) => List.generate(
    span + 1, (i) => DateTime(now.year, now.month, now.day - (span - i)));

/// M18 · CL-1: a food with a value its source does not give (NaN: search
/// and the cache keep it unknown, as the barcode path does, P0-FL-61).
bool _unknownValues(Food f) =>
    f.calories.isNaN || f.protein.isNaN || f.carbs.isNaN || f.fat.isNaN;

// ── Food list row ──────────────────────────────────────────────────────────
class _FoodRow extends StatelessWidget {
  final Food food;
  final bool logged;
  final VoidCallback onSelect, onQuickAdd;
  const _FoodRow({required this.food, required this.logged,
    required this.onSelect, required this.onQuickAdd});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF111125),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: logged
            ? _brand.withValues(alpha: 0.35)
            : Colors.white.withValues(alpha: 0.08))),
      child: Row(children: [
        Expanded(
          child: GestureDetector(
            onTap: onSelect,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 8, 14),
              child: LayoutBuilder(builder: (context, box) {
                const kcalStyle = TextStyle(color: _brand,
                  fontSize: 14, fontWeight: FontWeight.w700);
                // M18 · CL-1: a value the database does not give is "—"
                // (it was 0; and NaN.toInt() throws).
                final kcalText = food.calories.isNaN
                    ? '— kcal' : '${food.calories.round()} kcal';
                final protText = food.protein.isNaN
                    ? 'P: —' : 'P: ${food.protein.round()}g';
                final kcal = Text(kcalText, style: kcalStyle);
                final prot = Text(protText,
                  style: TextStyle(
                    color: _grey.withValues(alpha: 0.6), fontSize: 12));
                // Mission 17 · CN-11 · kcal and protein go under the name past
                // 1.3×, or where they would leave it less than 96: beside it they
                // squeezed a long name to a letter a line (24 px at 320 dp).
                final figures = max(
                  _lineWidth(context, kcalText, kcalStyle),
                  _lineWidth(context, protText, const TextStyle(fontSize: 12)));
                final stacked = _largeText(context) ||
                    box.maxWidth - 46 - 12 - figures < 96;
                return Row(children: [
                  Container(
                    width: 46, height: 46,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: logged
                        ? _brand.withValues(alpha: 0.3)
                        : _brand.withValues(alpha: 0.18)),
                    alignment: Alignment.center,
                    child: logged
                      ? const Icon(Icons.check, color: _brand, size: 20)
                      : Text(food.name[0],
                          style: const TextStyle(color: _brand,
                            fontSize: 18, fontWeight: FontWeight.w800))),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(food.name,
                          style: const TextStyle(color: _white,
                            fontSize: 16, fontWeight: FontWeight.w700)),
                        const SizedBox(height: 2),
                        Text('${food.brand} · '
                            '${food.servingSize.toInt()}${food.servingUnit}',
                          style: TextStyle(
                            color: _grey.withValues(alpha: 0.6), fontSize: 12)),
                        if (stacked) ...[
                          const SizedBox(height: 4),
                          Wrap(spacing: 10, runSpacing: 2,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [kcal, prot]),
                        ],
                      ])),
                  if (!stacked)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [kcal, const SizedBox(height: 2), prot]),
                ]);
              })))),
        GestureDetector(
          onTap: onQuickAdd,
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(0, 14, 14, 14),
            child: Container(
              width: 32, height: 32,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: _brand.withValues(alpha: 0.15),
                border: Border.all(color: _brand.withValues(alpha: 0.45))),
              child: const Icon(Icons.add, color: _brand, size: 18)))),
      ]));
  }
}

class _AddCustomRow extends StatelessWidget {
  final String query;
  final VoidCallback onTap;
  const _AddCustomRow({required this.query, required this.onTap});

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: onTap,
    child: Container(
      margin: const EdgeInsets.only(top: 4, bottom: 4),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _brand.withValues(alpha: 0.3))),
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(Icons.add_circle_outline,
          color: _brand.withValues(alpha: 0.7), size: 20),
        const SizedBox(width: 8),
        // CN-11 · wraps (a long query, or large text, overflowed the row).
        Flexible(child: Text(
          query.isEmpty ? 'Add custom food' : 'Add "$query" manually',
          style: TextStyle(color: _brand.withValues(alpha: 0.8),
            fontSize: 14, fontWeight: FontWeight.w600))),
      ])));
}

// ── Food Detail ────────────────────────────────────────────────────────────
class _FoodDetail extends StatefulWidget {
  final Food food;
  final bool saving;
  final void Function(double servings) onLog;
  final VoidCallback onBack;
  const _FoodDetail({super.key, required this.food, required this.saving,
    required this.onLog, required this.onBack});
  @override
  State<_FoodDetail> createState() => _FoodDetailState();
}

class _FoodDetailState extends State<_FoodDetail> {
  double _servings = 1.0;

  @override
  Widget build(BuildContext context) {
    final f    = widget.food;
    final cal  = (f.calories * _servings).round();
    final prot = (f.protein  * _servings).round();
    final carb = (f.carbs    * _servings).round();
    final fat  = (f.fat      * _servings).round();

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [

          // ── Header ────────────────────────────────────────────────
          Row(children: [
            // M17 · UX-56: "Back", the design's word for this control (as
            // A-G8's other back arrows); it was an unnamed 30 dp icon.
            NamedIconButton(
              label: 'Back',
              onTap: widget.onBack,
              child: const Icon(Icons.chevron_left, color: _grey, size: 30)),
            Expanded(
              child: Text(f.name,
                textAlign: TextAlign.center,
                style: const TextStyle(color: _white, fontSize: 20,
                  fontWeight: FontWeight.w700))),
            // As wide as Back's 44 dp target, so the name stays centred.
            const SizedBox(width: 44),
          ]),
          const SizedBox(height: 14),

          // ── 2×2 macro grid ────────────────────────────────────────
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF16142A),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white.withValues(alpha: 0.09))),
            child: Column(children: [
              IntrinsicHeight(
                child: Row(children: [
                  Expanded(child: _MacroCell(cal.toString(),  'Calories')),
                  VerticalDivider(width: 1,
                    color: Colors.white.withValues(alpha: 0.08)),
                  Expanded(child: _MacroCell(prot.toString(), 'Protein (g)')),
                ])),
              Divider(height: 1, color: Colors.white.withValues(alpha: 0.08)),
              IntrinsicHeight(
                child: Row(children: [
                  Expanded(child: _MacroCell(carb.toString(), 'Carbs (g)')),
                  VerticalDivider(width: 1,
                    color: Colors.white.withValues(alpha: 0.08)),
                  Expanded(child: _MacroCell(fat.toString(),  'Fat (g)')),
                ])),
            ])),
          const SizedBox(height: 14),

          // ── Servings card ─────────────────────────────────────────
          Container(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 8),
            decoration: BoxDecoration(
              color: const Color(0xFF16142A),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: Colors.white.withValues(alpha: 0.09))),
            child: Column(children: [
              () {
                final label = Text('Servings (${f.servingSize.toInt()}${f.servingUnit})',
                  style: const TextStyle(color: _white, fontSize: 16,
                    fontWeight: FontWeight.w700));
                final count = Text(_servings.toStringAsFixed(1),
                  style: const TextStyle(
                    color: Color(0xFFC4B5FD), fontSize: 30,
                    fontWeight: FontWeight.w700));
                // CN-11 · the label wraps beside the count; past 1.3× the
                // count goes under it (at 3× it alone was wider than the card).
                return _largeText(context)
                    ? Column(crossAxisAlignment: CrossAxisAlignment.start,
                        children: [label, count])
                    : Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Flexible(child: label),
                          const SizedBox(width: 12),
                          count,
                        ]);
              }(),
              SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 5,
                  activeTrackColor: _brand,
                  inactiveTrackColor: Colors.white.withValues(alpha: 0.1),
                  thumbColor: _brand,
                  thumbShape:
                    const RoundSliderThumbShape(enabledThumbRadius: 13),
                  overlayColor: _brand.withValues(alpha: 0.2),
                  showValueIndicator: ShowValueIndicator.never),
                child: Slider(
                  value: _servings, min: 0.5, max: 5, divisions: 9,
                  // M26 · W4 · EA-I4-09: says the figure drawn beside it
                  // ("1.0"), not a percentage of the track; no word is added
                  // to it (§F #24).
                  semanticFormatterCallback: (v) => v.toStringAsFixed(1),
                  onChanged: (v) => setState(() => _servings = v))),
            ])),
          const SizedBox(height: 20),

          // ── Log button ────────────────────────────────────────────
          GestureDetector(
            onTap: widget.saving ? null : () => widget.onLog(_servings),
            // M17 · UX-51: at least 58 high, and taller when a long food
            // name wraps (a fixed 58 cut it off, at 1x on a 320 dp phone).
            // At most two lines, then "…" (a screen reader still reads it
            // whole): unlimited, it outgrew the screen at 3x.
            child: Container(
              constraints: const BoxConstraints(minHeight: 58),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                gradient: widget.saving
                  ? null
                  : const LinearGradient(
                      colors: [Color(0xFF7C3AED), Color(0xFFB44CF0)]),
                color: widget.saving ? _grey.withValues(alpha: 0.3) : null,
                borderRadius: BorderRadius.circular(16),
                boxShadow: widget.saving ? null : [
                  BoxShadow(color: _brand.withValues(alpha: 0.45),
                    blurRadius: 20, offset: const Offset(0, 6))]),
              child: widget.saving
                ? const SizedBox(width: 22, height: 22,
                    child: CircularProgressIndicator(
                      color: _white, strokeWidth: 2.5))
                : Text('Log ${f.name}',
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: _white, fontSize: 17,
                      fontWeight: FontWeight.w800)))),
        ]));
  }
}

class _MacroCell extends StatelessWidget {
  final String value, label;
  const _MacroCell(this.value, this.label);

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 12),
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      Text(value,
        style: const TextStyle(
          color: Color(0xFFC4B5FD), fontSize: 46,
          fontWeight: FontWeight.w300, height: 1.0)),
      const SizedBox(height: 8),
      Text(label,
        style: TextStyle(color: _grey.withValues(alpha: 0.75), fontSize: 13)),
    ]));
}

// ── Custom food entry sheet ────────────────────────────────────────────────
class _CustomFoodSheet extends StatefulWidget {
  final String mealType;

  /// A scanned product to complete: the values it does not give (NaN) are
  /// asked for. Left empty they would be saved as 0.
  final Food? scanned;
  final void Function(Food) onSaved;

  /// The name to start from (a new food only; a scanned one has its own).
  final String? name;
  const _CustomFoodSheet(
    {required this.mealType, required this.onSaved, this.scanned, this.name});
  @override
  State<_CustomFoodSheet> createState() => _CustomFoodSheetState();
}

class _CustomFoodSheetState extends State<_CustomFoodSheet> {
  late final _name     =
      TextEditingController(text: widget.scanned?.name ?? widget.name);

  /// M17 · CN-3 · a blank name: "Add to List" did nothing and said nothing.
  bool _nameMissing = false;
  late final _cal      = _value(widget.scanned?.calories);
  late final _protein  = _value(widget.scanned?.protein);
  late final _carbs    = _value(widget.scanned?.carbs);
  late final _fat      = _value(widget.scanned?.fat);
  final _serving  = TextEditingController(text: '100');

  /// What is still to be entered for a scanned product.
  String? _asked;

  /// Why a value typed cannot be saved, one line a field (`numberInputProblem`).
  List<String> _problems = const [];

  /// A scanned value as a member could type it (at most two decimals), so it
  /// reads back as what is shown — not "1.6666666666666667", refused.
  static TextEditingController _value(double? v) => TextEditingController(
      text: v == null || v.isNaN
          ? ''
          : v == v.roundToDouble()
              ? '${v.toInt()}'
              : v.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), ''));

  @override
  void dispose() {
    for (final c in [_name, _cal, _protein, _carbs, _fat, _serving]) {
      c.dispose();
    }
    super.dispose();
  }

  void _save() {
    final n = _name.text.trim();
    setState(() => _nameMissing = n.isEmpty);
    if (n.isEmpty) return;
    // Blank: asked for in a scanned food, 0 in a new one. NaN and Infinity
    // parse, and are not an amount: asked for in any food.
    bool missing(TextEditingController field) {
      final t = field.text.trim();
      if (t.isEmpty) return widget.scanned != null;
      final v = double.tryParse(t);
      return v != null && !v.isFinite;
    }

    const fields = ['calories', 'protein', 'carbs', 'fat'];
    final controllers = [_cal, _protein, _carbs, _fat];
    final asked = [
      for (var i = 0; i < fields.length; i++)
        if (missing(controllers[i])) fields[i],
    ];
    // Anything else typed that is not a number ("1,200", "-5", "abc", "12,")
    // was saved as 0 (or as the negative): said, quoted, and not saved.
    final problems = [
      for (var i = 0; i < fields.length; i++)
        if (!asked.contains(fields[i]))
          numberInputProblem(controllers[i].text, what: fields[i]),
    ].whereType<String>().toList();
    setState(() {
      _asked = asked.isEmpty ? null : asked.join(', ');
      _problems = problems;
    });
    if (asked.isNotEmpty || problems.isNotEmpty) return;
    double amount(TextEditingController field) =>
        parseDecimalInput(field.text) ?? 0; // blank: 0
    // A comma decimal is read here too. What cannot be read is still 100, as
    // before (barcode_missing_values_test pins it).
    final serving = parseDecimalInput(_serving.text);
    final food = Food(
      id:          'custom_${DateTime.now().millisecondsSinceEpoch}',
      name:        n,
      brand:       'Custom',
      calories:    amount(_cal),
      protein:     amount(_protein),
      carbs:       amount(_carbs),
      fat:         amount(_fat),
      fiber:       0,
      sugar:       0,
      servingSize: serving ?? 100,
      servingUnit: 'g');
    widget.onSaved(food);
    // Only itself: gone with its member, the route under it is not it.
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(20, 24, 20, 24 + bottom),
      decoration: const BoxDecoration(
        color: Color(0xFF111120),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('Add Custom Food',
          style: TextStyle(color: _white, fontSize: 20,
            fontWeight: FontWeight.w700)),
        const SizedBox(height: 20),
        _CustomField(_name,    'Food name',     TextInputType.text),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(child: _CustomField(_cal,     'Calories',  decimalKeyboard)),
          const SizedBox(width: 10),
          Expanded(child: _CustomField(_serving, 'Serving (g)', decimalKeyboard)),
        ]),
        const SizedBox(height: 10),
        Row(children: [
          Expanded(child: _CustomField(_protein, 'Protein (g)', decimalKeyboard)),
          const SizedBox(width: 10),
          Expanded(child: _CustomField(_carbs,   'Carbs (g)',   decimalKeyboard)),
          const SizedBox(width: 10),
          Expanded(child: _CustomField(_fat,     'Fat (g)',     decimalKeyboard)),
        ]),
        const SizedBox(height: 20),
        if (_nameMissing) ...[
          Semantics(
            liveRegion: true,
            container: true,
            child: const Text('Enter the food name.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 13))),
          const SizedBox(height: 12),
        ],
        if (_asked != null) ...[
          Semantics(
            liveRegion: true,
            container: true,
            child: Text('Enter the $_asked — 0 if there is none.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFFFB4AB), fontSize: 13))),
          const SizedBox(height: 12),
        ],
        for (final problem in _problems) ...[
          Semantics(
            liveRegion: true,
            container: true,
            child: Text(problem,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFFFB4AB), fontSize: 13))),
          const SizedBox(height: 12),
        ],
        // M19 · NP-11: a button.
        MergeSemantics(child: Semantics(button: true, child: GestureDetector(
          onTap: _save,
          child: Container(
            height: 54, alignment: Alignment.center,
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF7C3AED), Color(0xFFB44CF0)]),
              borderRadius: BorderRadius.circular(14)),
            child: const Text('Add to List',
              style: TextStyle(color: _white, fontSize: 16,
                fontWeight: FontWeight.w700)))))),
      ]));
  }
}

class _CustomField extends StatelessWidget {
  final TextEditingController ctrl;
  final String hint;
  final TextInputType type;
  const _CustomField(this.ctrl, this.hint, this.type);

  @override
  Widget build(BuildContext context) => TextField(
    controller: ctrl,
    keyboardType: type,
    style: const TextStyle(color: _white, fontSize: 14),
    decoration: InputDecoration(
      hintText: hint,
      hintStyle: TextStyle(color: _grey.withValues(alpha: 0.45), fontSize: 13),
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.05),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: _brand)),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: 12, vertical: 12)));
}
