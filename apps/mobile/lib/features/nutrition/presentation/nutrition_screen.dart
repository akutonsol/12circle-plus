import 'dart:async' show StreamSubscription;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthState, Supabase;
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/time/local_day.dart';
import '../../../core/utils/finite_number.dart';
import '../../auth/domain/auth_provider.dart';
import '../data/nutrition_service.dart';
import '../data/models/food_model.dart';
import '../domain/nutrition_provider.dart';
import 'widgets/coach_insight_card.dart';
import 'widgets/food_added_dialog.dart';
import '../../../core/widgets/chip_strip.dart';
import '../../../core/widgets/line_width.dart';
import '../../../core/widgets/named_icon_button.dart';
import 'widgets/nutrition_load_failed.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';
import '../../../core/widgets/spread_wrap.dart';

const _bg       = Color(0xFF030303);
const _card     = Color(0xFF0E0B16);
const _border   = Color(0xFF1A1020);
const _brand    = Color(0xFFA855F7);
const _white    = Colors.white;
const _muted    = Color(0xFFCFC2D6);
const _tertiary = Color(0xFF6FFBBE);
const _error    = Color(0xFFFFB4AB);

/// Today's totals: the shared read, refreshed by a meal logged on any screen.
final _totalsProvider = todayNutritionProvider;
// Read again on each visit: a meal logged on another screen appears here.
//
// M18 · review_post PL-1: and again when the day changes while it is open
// (`localDayProvider`, moved on at resume). CL-9 moved the totals above to the
// new day; this list stayed on yesterday's meals beside them. Through the
// shared `nutritionServiceProvider` (it was a private copy of the same
// `NutritionService()`), so a test can stand in for the service.
@visibleForTesting
final overviewTodayLogsProvider =
    FutureProvider.autoDispose<List<Map<String, dynamic>>>((ref) async {
  ref.watch(localDayProvider);
  return readForMember(ref, ref.watch(nutritionServiceProvider).getTodayLogs);
});

class NutritionScreen extends ConsumerStatefulWidget {
  const NutritionScreen({super.key});
  @override
  ConsumerState<NutritionScreen> createState() => _NutritionScreenState();
}

class _NutritionScreenState extends ConsumerState<NutritionScreen> {
  /// Glasses tapped on this screen, by the member who tapped them. Not saved.
  /// From none: it began at 3, so every visit showed "3 / 8 glasses" drunk
  /// before anything was tapped (as the Meals dashboard did until it was fixed).
  ({String? uid, int glasses}) _water = (uid: null, glasses: _firstGlasses);
  static const _firstGlasses = 0;

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  @override
  Widget build(BuildContext context) {
    // Drawn for the member signed in, and only what was read for them.
    ref.watch(currentUserProvider.select((u) => u?.id));
    final totals  = ownRead(ref.watch(_totalsProvider));
    final logs    = ownRead(ref.watch(overviewTodayLogsProvider));
    final goals   = ownRead(ref.watch(nutritionGoalsProvider));
    final today   = totals.value;
    final targets = goals.value;
    final meals   = logs.value;
    final owner   = _signedIn;
    final glasses = _water.uid == owner ? _water.glasses : _firstGlasses;
    final cal     = today?['calories'] ?? 0.0;
    final protein = today?['protein']  ?? 0.0;
    final carbs   = today?['carbs']    ?? 0.0;
    final fat     = today?['fat']      ?? 0.0;
    final calGoal     = targets?['calories'] ?? 2000.0;
    final proteinGoal = targets?['protein']  ?? 120.0;
    final carbGoal    = targets?['carbs']    ?? 220.0;
    final fatGoal     = targets?['fat']      ?? 65.0;

    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(child: Column(children: [
        // Header
        Container(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          decoration: const BoxDecoration(
            color: _card,
            border: Border(bottom: BorderSide(color: _border))),
          // M17 · UX-17: Log Meal goes under the title when both do not fit (a
          // Row: it overflowed, at 1× on 320 dp in the test font).
          child: SpreadWrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
            const Text("Nutrition",
              style: TextStyle(color: _white, fontSize: 19, fontWeight: FontWeight.w700)),
            GestureDetector(
              onTap: () => _showAddMealSheet(context),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                decoration: BoxDecoration(
                  color: _brand,
                  borderRadius: BorderRadius.circular(999),
                  boxShadow: [BoxShadow(color: _brand.withValues(alpha: 0.4), blurRadius: 10)]),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.add, color: _white, size: 16),
                  SizedBox(width: 4),
                  Flexible(
                    child: Text("Log Meal", style: TextStyle(color: _white, fontSize: 12,
                      fontWeight: FontWeight.w700))),
                ]))),
          ])),
        Expanded(
          child: RefreshIndicator(
            color: _brand,
            backgroundColor: _card,
            onRefresh: () async {
              ref.invalidate(_totalsProvider);
              ref.invalidate(overviewTodayLogsProvider);
            },
            child: SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
              child: Column(children: [
                // Totals that could not be read are said, and are not zeros (nor
                // anyone else's); a refresh that failed keeps this member's up.
                if (totals.error != null) ...[
                  SectionLoadFailure(
                    what: "today's totals",
                    error: totals.error,
                    busy: totals.busy,
                    detail: today == null
                      ? "Everything you've already logged is saved."
                      : 'Showing what was last loaded.',
                    onRetry: () => ref.invalidate(_totalsProvider)),
                  const SizedBox(height: 16),
                ],
                if (targets != null && goals.error != null) ...[
                  SectionLoadFailure(
                    what: 'your targets',
                    error: goals.error,
                    busy: goals.busy,
                    detail: 'Showing what was last loaded.',
                    onRetry: () => ref.invalidate(nutritionGoalsProvider)),
                  const SizedBox(height: 16),
                ],
                // Targets that could not be read are not shown -- not replaced by
                // defaults that read as the client's plan (nor advice built on them).
                if (targets == null && goals.error != null) ...[
                  const NutritionTargetsLoadFailed(),
                  const SizedBox(height: 16),
                ] else if (today == null || targets == null) ...[
                  if (totals.error == null)
                    const Padding(
                      padding: EdgeInsets.all(32),
                      child: CircularProgressIndicator(color: _brand)),
                ] else ...[
                // Calorie card
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF1C0D30), Color(0xFF0A0612)],
                      begin: Alignment.topLeft, end: Alignment.bottomRight),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: _brand.withValues(alpha: 0.2))),
                  // M17 · UX-17: above 1.3× the figure goes under the ring and
                  // the details under both (the figure overflowed the 100 dp
                  // ring from 2×, and the details beside it had no room), as
                  // Home's score ring (UX-1).
                  child: Builder(builder: (context) {
                    final large = MediaQuery.textScalerOf(context).scale(12) > 12 * 1.3;
                    final figure = <Widget>[
                      // M18 · review S12-3: rounded, as Meals (NP-3).
                      Text(cal.round().toString(),
                        style: const TextStyle(color: _white, fontSize: 24,
                          fontWeight: FontWeight.w800, height: 1)),
                      Text("kcal",
                        style: TextStyle(color: _muted.withValues(alpha: 0.5),
                          fontSize: 10)),
                    ];
                    final ring = SizedBox(width: 100, height: 100,
                      child: Stack(alignment: Alignment.center, children: [
                        CustomPaint(size: const Size(100, 100),
                          painter: _RingPainter(
                            progress: calGoal == 0 ? 0 : (cal / calGoal).clamp(0, 1))),
                        if (!large) Column(mainAxisSize: MainAxisSize.min, children: figure),
                      ]));
                    final details = Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text("${cal.round()} / ${calGoal.round()} kcal",
                          style: const TextStyle(color: _white, fontSize: 15,
                            fontWeight: FontWeight.w700)),
                        // M24 · M23-NF-07: a negative upper bound threw
                        // ArgumentError here. The bound is floored at 0 (-0.0
                        // too, REVIEW_M M-6); what remains is then the
                        // existing lower bound, 0.
                        Text("${(calGoal - cal).clamp(0, calGoal > 0 ? calGoal : 0).round()} remaining",
                          style: TextStyle(color: _muted.withValues(alpha: 0.5), fontSize: 12)),
                        const SizedBox(height: 14),
                        _MacroBar(label: "Protein", value: protein,
                          goal: proteinGoal, color: _brand, unit: "g"),
                        const SizedBox(height: 8),
                        _MacroBar(label: "Carbs", value: carbs,
                          goal: carbGoal, color: _tertiary, unit: "g"),
                        const SizedBox(height: 8),
                        _MacroBar(label: "Fat", value: fat,
                          goal: fatGoal, color: _error, unit: "g"),
                      ]);
                    if (large) {
                      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Center(child: ring),
                        const SizedBox(height: 8),
                        ...figure.map((w) => Center(child: w)),
                        const SizedBox(height: 16),
                        details,
                      ]);
                    }
                    return Row(children: [
                      ring,
                      const SizedBox(width: 20),
                      Expanded(child: details),
                    ]);
                  })),
                const SizedBox(height: 16),
                // Coach Insight
                CoachInsightCard(
                  protein: protein,
                  proteinGoal: proteinGoal,
                  calories: cal,
                  calorieGoal: calGoal,
                ),
                const SizedBox(height: 16),
                ],
                // Water tracker
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: _card,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: _border)),
                  child: Column(children: [
                    // M17 · UX-17: the count goes under "Water" when both do
                    // not fit (a Row: it overflowed from 1.3× on 390 dp).
                    SpreadWrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 12,
                      runSpacing: 4,
                      children: [
                      const Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.water_drop_outlined,
                          color: Color(0xFFADC6FF), size: 18),
                        SizedBox(width: 8),
                        Flexible(
                          child: Text("Water", style: TextStyle(color: _white,
                            fontSize: 15, fontWeight: FontWeight.w600))),
                      ]),
                      Text("$glasses / 8 glasses",
                        style: TextStyle(color: _muted.withValues(alpha: 0.5), fontSize: 12)),
                    ]),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: List.generate(8, (i) =>
                        GestureDetector(
                          onTap: () {
                            if (_signedIn != owner) {
                              reportError('NutritionScreen.water.identity',
                                  StateError('water: the signed-in account changed'));
                              return;
                            }
                            setState(() => _water = (uid: owner,
                                glasses: i + 1 == glasses ? i : i + 1));
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            width: 28, height: 36,
                            decoration: BoxDecoration(
                              color: i < glasses
                                ? const Color(0xFFADC6FF).withValues(alpha: 0.2)
                                : Colors.white.withValues(alpha: 0.04),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: i < glasses
                                  ? const Color(0xFFADC6FF).withValues(alpha: 0.5)
                                  : Colors.white.withValues(alpha: 0.06))),
                            child: Icon(Icons.water_drop,
                              color: i < glasses
                                ? const Color(0xFFADC6FF)
                                : Colors.white.withValues(alpha: 0.1),
                              size: 16)))),
                    ),
                  ])),
                const SizedBox(height: 16),
                // Today's meals
                // M17 · UX-17: "+ Add" goes under the heading when both do not
                // fit (a Row: it overflowed from 1.3× on 390 dp).
                SpreadWrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                  const Text("Today's Meals",
                    style: TextStyle(color: _white, fontSize: 16,
                      fontWeight: FontWeight.w700)),
                  GestureDetector(
                    onTap: () => _showAddMealSheet(context),
                    child: Text("+ Add", style: TextStyle(color: _brand,
                      fontSize: 13, fontWeight: FontWeight.w600))),
                ]),
                const SizedBox(height: 12),
                if (logs.error != null)
                  SectionLoadFailure(
                    what: 'your meals',
                    error: logs.error,
                    busy: logs.busy,
                    detail: meals == null ? null : 'Showing what was last loaded.',
                    onRetry: () => ref.invalidate(overviewTodayLogsProvider))
                else if (meals == null)
                  const Padding(
                    padding: EdgeInsets.all(32),
                    child: CircularProgressIndicator(color: _brand)),
                if (meals != null)
                  meals.isEmpty
                    ? Container(
                        padding: const EdgeInsets.all(24),
                        decoration: BoxDecoration(
                          color: _card,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: _border)),
                        child: Column(children: [
                          Icon(Icons.restaurant_outlined,
                            color: _brand.withValues(alpha: 0.3), size: 40),
                          const SizedBox(height: 12),
                          Text("No meals logged yet",
                            style: TextStyle(color: _muted.withValues(alpha: 0.5))),
                          const SizedBox(height: 8),
                          GestureDetector(
                            onTap: () => _showAddMealSheet(context),
                            child: Text("Log your first meal →",
                              style: TextStyle(color: _brand, fontSize: 13,
                                fontWeight: FontWeight.w600))),
                        ]))
                    : Column(children: meals.map((m) => _MealTile(meal: m)).toList()),
              ])))),
      ])));
  }

  void _showAddMealSheet(BuildContext context) {
    // M26 · W4 · M26-TRI-04: taken before the meal is written. The refresh
    // follows the account (refreshForAccount): after A -> B -> A this screen
    // and the sheet are gone, and `if (mounted)` skipped A's new generation.
    final container = ProviderScope.containerOf(context, listen: false);
    final owner = _signedIn;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AddMealSheet(onLogged: () async {
        await Future.delayed(const Duration(milliseconds: 300));
        refreshForAccount(container, owner, (live) {
          live.invalidate(overviewTodayLogsProvider);
          refreshAfterMealLogged(live.invalidate);
        });
      }));
  }
}

// ── Add Meal Sheet ─────────────────────────────────────────────────────────────
class _AddMealSheet extends ConsumerStatefulWidget {
  final VoidCallback onLogged;
  const _AddMealSheet({required this.onLogged});
  @override
  ConsumerState<_AddMealSheet> createState() => _AddMealSheetState();
}

class _AddMealSheetState extends ConsumerState<_AddMealSheet> {
  late final _svc = NutritionService(forUid: _owner);
  final _searchCtrl = TextEditingController();
  Food? _selected;
  String _mealType = "breakfast";
  double _servings = 1.0;
  bool _saving = false;
  List<Food> _filtered = [];
  final _meals = ["breakfast", "lunch", "dinner", "snack", "protein_shake"];

  /// P0-FL-59e · the member who opened this sheet: the food picked or scanned
  /// in it is theirs, and so is the meal. It closes with them.
  final String? _owner = _signedIn;
  StreamSubscription<AuthState>? _authSub;

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  void _followAccount() {
    if (!mounted || _signedIn == _owner) return;
    setState(() => _selected = null);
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
    reportError('NutritionScreen.addMeal.identity',
        StateError('$what: the signed-in account changed'));
    _followAccount();
    return false;
  }

  @override
  void initState() {
    super.initState();
    _authSub = Supabase.instance.client.auth.onAuthStateChange.listen(
        (_) => _followAccount(),
        onError: (Object e, StackTrace s) =>
            reportError('NutritionScreen.addMeal.onAuthStateChange', e, s));
    _filtered = _svc.getSampleFoods();
    _searchCtrl.addListener(() =>
      setState(() => _filtered = _svc.searchFoods(_searchCtrl.text)));
  }

  @override
  void dispose() {
    _authSub?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  String _mealTypeLabel(String m) {
    switch (m) {
      case "protein_shake": return "Protein Shake";
      default: return m[0].toUpperCase() + m.substring(1);
    }
  }

  Future<void> _log() async {
    // One press, one meal (QAX-COR-05, as the Meals dashboard's sheet): _saving
    // is set synchronously below, so a second press before the rebuild that
    // disables the button is ignored.
    if (_saving || _selected == null || !_stillOwner('meal')) return;
    setState(() => _saving = true);
    final food = _selected!;
    final servings = _servings;
    try {
      await _svc.logMeal(
        mealType: _mealType,
        foodName: food.name,
        calories: food.calories * servings,
        protein: food.protein * servings,
        carbs: food.carbs * servings,
        fat: food.fat * servings,
        servingSize: food.servingSize * servings,
        servingUnit: food.servingUnit);
      // M26 · W4 · M26-TRI-04: the meal is in. While its member is signed in,
      // the screen's refresh runs whether this sheet is still open or not (it
      // follows the account); what the sheet does next needs it open too.
      if (_signedIn == _owner) widget.onLogged();
      if (!mounted || !_stillOwner('meal logged')) return;
      setState(() => _saving = false);
      // The context is captured as the NAVIGATOR's, not this sheet's. Popping
      // deactivates the sheet's element, and `showDialog` against a deactivated
      // context can raise "Looking up a deactivated widget's ancestor" — it
      // usually appears to work only because the ancestor lookup resolves before
      // the pop animation finishes, which is what makes it latent rather than
      // visible. The NavigatorState's own context outlives the route it popped.
      //
      // Safe here specifically because `FoodAddedDialog.show` uses the context
      // for nothing but `showDialog`'s Navigator/Overlay lookup: its builder is
      // `(_) =>`, and the dialog takes plain values, so no inherited widget is
      // read through it and the ancestor change cannot alter what renders.
      final navigator = Navigator.of(context);
      navigator.pop();
      FoodAddedDialog.show(
        navigator.context,
        owner: (uid: _owner),
        foodName: food.name,
        protein: (food.protein * servings).round(),
        carbs: (food.carbs * servings).round(),
        fat: (food.fat * servings).round(),
      );
    } catch (e, st) {
      reportError('NutritionScreen.addMeal._log', e, st);
      if (!mounted || !_stillOwner('meal')) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Could not log meal.'),
        backgroundColor: const Color(0xFFFFB4AB),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 5)));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Nothing picked by one member is drawn for another.
    if (_signedIn != _owner) return const SizedBox.shrink();
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      minChildSize: 0.5,
      builder: (_, scroll) => Container(
        decoration: const BoxDecoration(
          color: _card,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
        child: Column(children: [
          Container(margin: const EdgeInsets.only(top: 12),
            width: 36, height: 4,
            decoration: BoxDecoration(color: _border,
              borderRadius: BorderRadius.circular(2))),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
            child: Row(children: [
              const Text("Log Meal", style: TextStyle(color: _white,
                fontSize: 18, fontWeight: FontWeight.w700)),
              const Spacer(),
              Semantics(
                button: true,
                label: 'Close',
                child: GestureDetector(
                onTap: () => Navigator.pop(context),
                behavior: HitTestBehavior.opaque,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  alignment: Alignment.center,
                  child: Icon(Icons.close, color: _muted.withValues(alpha: 0.5), size: 22)))),
            ])),
          const SizedBox(height: 12),
          // Meal type tabs
          // M25 · EA-I4-13: a fixed 36 cut the chips' words off from about
          // 1.3x, with no overflow reported. 36 while they fit (at 1x), taller
          // only when they need it (M17 · UX-48, as the Meals sheet, UX-51):
          // the chip's 8 + 8 padding and 1 + 1 border.
          ChipStrip(
            base: 36,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            padding: 18,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 20),
              itemCount: _meals.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, i) {
                final m = _meals[i];
                final active = m == _mealType;
                // M25 · EA-I4-08: a button; the chosen type says so (it was
                // shown by colour only). Flags only, as the Meals sheet's
                // chips (M19 · NP-11).
                return MergeSemantics(child: Semantics(
                  button: true, selected: active,
                  child: GestureDetector(
                  onTap: () => setState(() => _mealType = m),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    decoration: BoxDecoration(
                      color: active ? _brand : Colors.white.withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: active ? _brand : _border)),
                    child: Text(
                      _mealTypeLabel(m),
                      style: TextStyle(
                        color: active ? _white : _muted.withValues(alpha: 0.6),
                        fontSize: 12, fontWeight: FontWeight.w600))))));
              })),
          const SizedBox(height: 12),
          // Search
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: _border)),
              child: TextField(
                controller: _searchCtrl,
                style: const TextStyle(color: _white, fontSize: 14),
                decoration: InputDecoration(
                  hintText: "Search foods...",
                  hintStyle: TextStyle(color: _muted.withValues(alpha: 0.35)),
                  prefixIcon: Icon(Icons.search,
                    color: _muted.withValues(alpha: 0.4), size: 20),
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 16, vertical: 12)),
                onTapOutside: (_) => FocusScope.of(context).unfocus()))),
          const SizedBox(height: 8),
          Expanded(
            child: _selected != null
              ? _FoodDetail(
                  food: _selected!,
                  servings: _servings,
                  saving: _saving,
                  onChanged: (v) => setState(() => _servings = v),
                  onLog: _log,
                  onBack: () => setState(() => _selected = null))
              : ListView.builder(
                  controller: scroll,
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                  itemCount: _filtered.length,
                  itemBuilder: (_, i) {
                    final f = _filtered[i];
                    return GestureDetector(
                      onTap: () => setState(() => _selected = f),
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.04),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: _border)),
                        child: Row(children: [
                          Container(
                            width: 40, height: 40,
                            decoration: BoxDecoration(
                              color: _brand.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(10)),
                            alignment: Alignment.center,
                            child: Text(f.name[0], style: const TextStyle(
                              color: _brand, fontSize: 16, fontWeight: FontWeight.w800))),
                          const SizedBox(width: 12),
                          Expanded(child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(f.name, style: const TextStyle(color: _white,
                                fontSize: 14, fontWeight: FontWeight.w600)),
                              Text("${f.brand} · ${f.servingSize.toInt()}${f.servingUnit}",
                                style: TextStyle(color: _muted.withValues(alpha: 0.5),
                                  fontSize: 11)),
                            ])),
                          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                            Text("${f.calories.round()} kcal",
                              style: const TextStyle(color: _white,
                                fontSize: 13, fontWeight: FontWeight.w700)),
                            Text("P: ${f.protein.round()}g",
                              style: TextStyle(color: _brand, fontSize: 11)),
                          ]),
                        ])));
                  })),
        ])));
  }
}

class _FoodDetail extends StatelessWidget {
  final Food food;
  final double servings;
  final bool saving;
  final ValueChanged<double> onChanged;
  final VoidCallback onLog, onBack;
  const _FoodDetail({required this.food, required this.servings,
    required this.saving, required this.onChanged,
    required this.onLog, required this.onBack});

  @override
  Widget build(BuildContext context) {
    final cal  = (food.calories * servings).round();
    final prot = (food.protein  * servings).round();
    final carb = (food.carbs    * servings).round();
    final fat  = (food.fat      * servings).round();

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(children: [
        Row(children: [
          NamedIconButton(
            label: 'Back',
            onTap: onBack,
            child: Icon(Icons.arrow_back, color: _muted.withValues(alpha: 0.6), size: 20)),
          const SizedBox(width: 10),
          Expanded(child: Text(food.name, style: const TextStyle(color: _white,
            fontSize: 16, fontWeight: FontWeight.w700))),
        ]),
        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _border)),
          child: Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
            _Chip("Calories", "$cal",  "kcal", _white),
            _Chip("Protein",  "$prot", "g",    _brand),
            _Chip("Carbs",    "$carb", "g",    _tertiary),
            _Chip("Fat",      "$fat",  "g",    _error),
          ])),
        const SizedBox(height: 20),
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text("Servings (${food.servingSize.toInt()}${food.servingUnit})",
            style: TextStyle(color: _muted.withValues(alpha: 0.6), fontSize: 13)),
          Text(servings.toStringAsFixed(1),
            style: const TextStyle(color: _white, fontSize: 18,
              fontWeight: FontWeight.w800)),
        ]),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            activeTrackColor: _brand,
            inactiveTrackColor: _border,
            thumbColor: _brand,
            thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 10),
            overlayColor: _brand.withValues(alpha: 0.2)),
          child: Slider(value: servings, min: 0.5, max: 5,
            divisions: 9, onChanged: onChanged,
            // M26 · W4 · EA-I4-09: says the figure drawn above it ("1.0"),
            // not a percentage of the track; no word is added to it (§F #24).
            semanticFormatterCallback: (v) => v.toStringAsFixed(1))),
        const Spacer(),
        SizedBox(width: double.infinity, height: 52,
          child: ElevatedButton(
            onPressed: saving ? null : onLog,
            style: ElevatedButton.styleFrom(
              backgroundColor: _brand, foregroundColor: _white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16)),
              elevation: 0),
            child: saving
              ? const SizedBox(width: 20, height: 20,
                  child: CircularProgressIndicator(color: _white, strokeWidth: 2))
              : Text("Log ${food.name}",
                  style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800)))),
      ]));
  }
}

class _Chip extends StatelessWidget {
  final String label, value, unit;
  final Color color;
  const _Chip(this.label, this.value, this.unit, this.color);

  @override
  Widget build(BuildContext context) => Column(children: [
    Text(value, style: TextStyle(color: color, fontSize: 20,
      fontWeight: FontWeight.w800)),
    Text(unit, style: TextStyle(color: color.withValues(alpha: 0.6), fontSize: 10)),
    const SizedBox(height: 2),
    Text(label, style: TextStyle(color: _muted.withValues(alpha: 0.4), fontSize: 10)),
  ]);
}

class _MealTile extends StatelessWidget {
  final Map<String, dynamic> meal;
  const _MealTile({required this.meal});

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(bottom: 8),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: _card,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: _border)),
    // M17 · UX-17: the figures go under the name when they would take more
    // than 35% of the row (beside it, unbounded, they overflowed from 2× and
    // left the name no room), as the workout cards (UX-16).
    child: LayoutBuilder(builder: (context, box) {
      // M25 · NUM-07: a value that is not a finite number ("NaN" threw the
      // cast, a 1e400 threw .round()) is 0, as a missing one.
      double? read(String column) =>
          finiteNumberOrNull(meal[column], 'nutrition_logs.$column ${meal['id']}');
      final kcal = "${read('calories')?.round() ?? 0} kcal";
      final protein = "P: ${read('protein')?.round() ?? 0}g";
      // M18 · R2-F5: as drawn (merged over the inherited style).
      final figuresWidth = [
        lineWidth(context, kcal, _kcalStyle),
        lineWidth(context, protein, _proteinStyle),
      ].reduce((a, b) => a > b ? a : b);
      final stack = figuresWidth > box.maxWidth * 0.35;
      final lead = Row(children: [
        // Mission 17 · UX-50: a fixed size cut the text off at large text; it grows with it.
        TextFitSquare(
          base: 40, padding: 8,
          decoration: BoxDecoration(
            color: _brand.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(10)),
          // M23 · E-13: an empty name (NOT NULL, not non-empty) has no first
          // letter: the same 'F' as no name, not a RangeError.
          text: switch (meal['food_name']) {
            final String n when n.isNotEmpty => n[0],
            _ => 'F',
          },
          style: const TextStyle(color: _brand, fontSize: 16,
            fontWeight: FontWeight.w800)),
        const SizedBox(width: 12),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(meal['food_name'] ?? '', style: const TextStyle(color: _white,
            fontSize: 14, fontWeight: FontWeight.w600)),
          Text(meal['meal_type'] ?? '',
            style: TextStyle(color: _muted.withValues(alpha: 0.5), fontSize: 11)),
        ])),
      ]);
      final figures = Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Text(kcal, style: _kcalStyle, textAlign: TextAlign.end),
        Text(protein, style: _proteinStyle, textAlign: TextAlign.end),
      ]);
      if (stack) {
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          lead,
          const SizedBox(height: 8),
          figures,
        ]);
      }
      return Row(children: [
        Expanded(child: lead),
        const SizedBox(width: 12),
        figures,
      ]);
    }));
}

const _kcalStyle = TextStyle(color: _white, fontSize: 13, fontWeight: FontWeight.w700);
const _proteinStyle = TextStyle(color: _brand, fontSize: 11);

class _MacroBar extends StatelessWidget {
  final String label, unit;
  final double value, goal;
  final Color color;
  const _MacroBar({required this.label, required this.value, required this.goal,
    required this.color, required this.unit});

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      // M17 · UX-17: the figures go under the name when both do not fit (a
      // Row: it overflowed, at 1× on 360 dp in the test font).
      SpreadWrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 2,
        children: [
        Text(label, style: TextStyle(color: _muted.withValues(alpha: 0.6),
          fontSize: 11, fontWeight: FontWeight.w500)),
        Text("${value.round()} / ${goal.round()}$unit",
          style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
      ]),
      const SizedBox(height: 4),
      ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          // M23 · E-13: a coach target of 0 (or less) is an empty bar: 0 / 0
          // was NaN, and any intake over 0 a full bar.
          value: goal > 0 ? (value / goal).clamp(0.0, 1.0) : 0.0,
          backgroundColor: _border,
          valueColor: AlwaysStoppedAnimation(color),
          minHeight: 6)),
    ]);
}

class _RingPainter extends CustomPainter {
  final double progress;
  const _RingPainter({required this.progress});

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2 - 8;
    canvas.drawCircle(c, r, Paint()
      ..color = const Color(0xFF252528)
      ..strokeWidth = 8..style = PaintingStyle.stroke);
    if (progress > 0) {
      canvas.drawArc(Rect.fromCircle(center: c, radius: r),
        -3.14159 / 2, 2 * 3.14159 * progress, false,
        Paint()
          ..shader = SweepGradient(
            startAngle: -3.14159 / 2,
            endAngle: -3.14159 / 2 + 2 * 3.14159,
            colors: const [Color(0xFFDDB7FF), Color(0xFFA855F7)],
          ).createShader(Rect.fromCircle(center: c, radius: r))
          ..strokeWidth = 8..style = PaintingStyle.stroke..strokeCap = StrokeCap.round);
    }
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.progress != progress;
}
