import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/theme/app_theme.dart';
import '../../../features/nutrition/domain/nutrition_provider.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';
import '../domain/ai_nutrition_provider.dart';
import '../domain/meal_plan.dart';
import '../../../core/utils/count_label.dart';
import '../../../core/widgets/spread_wrap.dart';

class MealPlanScreen extends ConsumerStatefulWidget {
  const MealPlanScreen({super.key});

  @override
  ConsumerState<MealPlanScreen> createState() => _MealPlanScreenState();
}

class _MealPlanScreenState extends ConsumerState<MealPlanScreen> {
  int _calories = 1800;
  int _protein = 140;
  int _carbs = 180;
  int _fat = 60;
  int _days = 7;
  bool _isLoading = false;
  bool _goalsLoaded = false;
  final List<String> _restrictions = [];

  final List<String> _restrictionOptions = [
    'Vegetarian', 'Vegan', 'Gluten-Free', 'Dairy-Free', 'Nut-Free', 'Halal'
  ];

  void _loadGoalsOnce(Map<String, double>? goals) {
    if (_goalsLoaded || goals == null) return;
    _goalsLoaded = true;
    setState(() {
      _calories = goals['calories']?.toInt() ?? _calories;
      _protein  = goals['protein']?.toInt()  ?? _protein;
      _carbs    = goals['carbs']?.toInt()    ?? _carbs;
      _fat      = goals['fat']?.toInt()      ?? _fat;
    });
  }

  /// P0-FL-60b · the notifier this screen was BUILT with: the targets on it are
  /// that member's. Read again at the tap it can be the next member's already.
  late MealPlanNotifier _plan;

  /// P0-FL-60b · bumped when the account changes.
  int _epoch = 0;

  /// The targets, restrictions and days were the member's who left — and the
  /// next build would have sent them as the new member's own.
  void _forget() => setState(() {
    _epoch++;
    _calories = 1800;
    _protein = 140;
    _carbs = 180;
    _fat = 60;
    _days = 7;
    _restrictions.clear();
    _goalsLoaded = false;
    _isLoading = false;
  });

  Future<void> _generatePlan() async {
    final epoch = _epoch;
    setState(() => _isLoading = true);
    await _plan.generateMealPlan(
      calories: _calories,
      protein: _protein,
      carbs: _carbs,
      fat: _fat,
      restrictions: _restrictions,
      days: _days,
    );
    if (!mounted || epoch != _epoch) return;
    setState(() => _isLoading = false);
  }

  @override
  Widget build(BuildContext context) {
    // A new notifier is a new account (see `_OneMember`).
    ref.listen(mealPlanNotifierProvider.notifier, (was, now) {
      if (!identical(was, now)) _forget();
    });
    _plan = ref.watch(mealPlanNotifierProvider.notifier);
    final outcome = mealPlanOutcome(ref.watch(mealPlanNotifierProvider));
    final rebuildError = _plan.rebuildError;
    final goals    = ref.watch(nutritionGoalsProvider);
    // P0-FL-60b · a finished read only: invalidated before a change of account
    // is flushed, this is `AsyncData(isLoading)` of the last member's targets,
    // and the form takes the first ones it is given.
    if (!goals.isLoading) goals.whenData(_loadGoalsOnce);

    return Scaffold(
      backgroundColor: AppColors.bgDark,
      appBar: AppBar(
        backgroundColor: AppColors.bgDark,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: AppColors.white),
          tooltip: 'Back',
          onPressed: () => context.pop(),
        ),
        title: const Text('AI Meal Planner', style: TextStyle(color: AppColors.white)),
        actions: [
          if (canBuildGroceryList(outcome))
            TextButton(
              onPressed: () => context.push('/grocery-list'),
              child: const Text('Grocery List', style: TextStyle(color: AppColors.purple)),
            ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Set Your Targets', style: TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.w600)),
            const SizedBox(height: 16),
            // M18 AW-6: until the member's targets have loaded, the sliders
            // would show this screen's own 1800 / 140 / 180 / 60 as theirs, and
            // every control that builds a plan would send them. A failed read
            // is said (with Try again); a read in flight shows that it is
            // loading; the three build controls wait for the targets.
            if (!_goalsLoaded && goals.hasError)
              SectionLoadFailure(
                what: 'your targets',
                error: goals.error,
                busy: goals.isLoading,
                onRetry: () => ref.invalidate(nutritionGoalsProvider),
              )
            else if (!_goalsLoaded)
              Semantics(
                label: 'Loading your targets',
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 24),
                  child: Center(child: SizedBox(width: 20, height: 20,
                    child: CircularProgressIndicator(color: AppColors.purple, strokeWidth: 2)))))
            else
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.surfaceDark,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: AppColors.surfaceDarkElevated),
              ),
              child: Column(
                children: [
                  _buildSlider('Calories', _calories.toDouble(), 1200, 3000, (v) => setState(() => _calories = v.toInt()), AppColors.purple, 'kcal'),
                  _buildSlider('Protein', _protein.toDouble(), 50, 250, (v) => setState(() => _protein = v.toInt()), const Color(0xFF60A5FA), 'g'),
                  _buildSlider('Carbs', _carbs.toDouble(), 50, 400, (v) => setState(() => _carbs = v.toInt()), const Color(0xFFFBBF24), 'g'),
                  _buildSlider('Fat', _fat.toDouble(), 20, 150, (v) => setState(() => _fat = v.toInt()), const Color(0xFFF87171), 'g'),
                ],
              ),
            ),
            const SizedBox(height: 24),
            const Text('Plan Duration', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            Row(
              children: [1, 3, 5, 7].map((days) {
                final isSelected = _days == days;
                return Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(right: 8),
                    // M26 · W4 · EA-I4-08: says it is a button, and whether it is chosen (one
                    // of several); its name stays the drawn text.
                    child: MergeSemantics(child: Semantics(button: true, selected: isSelected, inMutuallyExclusiveGroup: true, child: GestureDetector(
                      onTap: () => setState(() => _days = days),
                      child: Container(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        decoration: BoxDecoration(
                          color: isSelected ? AppColors.purple : AppColors.surfaceDark,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: isSelected ? AppColors.purple : AppColors.surfaceDarkElevated),
                        ),
                        child: Text(
                          countLabel(days, 'day'),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: isSelected ? AppColors.white : AppColors.textSecondary, fontWeight: FontWeight.w500, fontSize: 13),
                        ),
                      ),
                    ))),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 24),
            const Text('Dietary Restrictions', style: TextStyle(color: AppColors.white, fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _restrictionOptions.map((option) {
                final isSelected = _restrictions.contains(option);
                // M26 · W4 · EA-I4-08: says it is a button, and whether it is chosen
                // (several may be); its name stays the drawn text.
                return MergeSemantics(child: Semantics(button: true, selected: isSelected, child: GestureDetector(
                  onTap: () => setState(() {
                    if (isSelected) _restrictions.remove(option);
                    else _restrictions.add(option);
                  }),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(
                      color: isSelected ? AppColors.purple.withValues(alpha: 0.2) : AppColors.surfaceDark,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: isSelected ? AppColors.purple : AppColors.surfaceDarkElevated),
                    ),
                    child: Text(option, style: TextStyle(color: isSelected ? AppColors.purple : AppColors.textSecondary, fontSize: 13)),
                  ),
                )));
              }).toList(),
            ),
            const SizedBox(height: 32),
            ElevatedButton(
              onPressed: _isLoading || !_goalsLoaded ? null : _generatePlan,
              child: _isLoading
                  ? const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2)),
                        SizedBox(width: 12),
                        // Mission 17 · UX-47: it overflowed from 1x; it wraps.
                        Flexible(child: Text('Generating your meal plan...')),
                      ],
                    )
                  : const Text('Generate Meal Plan'),
            ),
            // FIT-093. This branch did not exist: a failure arrived as the
            // plan's text and was rendered under the heading below.
            if (outcome is MealPlanFailed) ...[
              const SizedBox(height: 32),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.surfaceDark,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.surfaceDarkElevated),
                ),
                child: Column(
                  children: [
                    const Icon(Icons.warning_amber_rounded,
                        color: AppColors.textTertiary, size: 40),
                    const SizedBox(height: 12),
                    Semantics(
                      liveRegion: true,
                      container: true,
                      child: const Column(children: [
                        Text(mealPlanFailedTitle,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: AppColors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w600)),
                        SizedBox(height: 8),
                        Text(mealPlanFailedBody,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                color: AppColors.textTertiary, fontSize: 14)),
                      ]),
                    ),
                    const SizedBox(height: 16),
                    OutlinedButton(
                      onPressed: _isLoading || !_goalsLoaded ? null : _generatePlan,
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(double.infinity, 56),
                        side: const BorderSide(color: AppColors.purple),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14)),
                      ),
                      child: const Text(mealPlanTryAgainLabel,
                          style: TextStyle(color: AppColors.purple)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 32),
            ],
            if (outcome is MealPlanReady) ...[
              const SizedBox(height: 32),
              if (rebuildError != null) ...[
                SectionLoadFailure(
                  what: 'a different plan',
                  error: rebuildError,
                  busy: _isLoading,
                  onRetry: _generatePlan,
                  detail: 'The plan below has not changed.',
                ),
                const SizedBox(height: 16),
              ],
              const Text('Your Meal Plan', style: TextStyle(color: AppColors.white, fontSize: 18, fontWeight: FontWeight.w600)),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.surfaceDark,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.surfaceDarkElevated),
                ),
                child: Text(outcome.plan, style: const TextStyle(color: AppColors.textSecondary, fontSize: 14, height: 1.6)),
              ),
              const SizedBox(height: 16),
              OutlinedButton(
                onPressed: () => context.push('/grocery-list'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(double.infinity, 56),
                  side: const BorderSide(color: AppColors.purple),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                // FIT-092 names this. It said "Generate Grocery List".
                child: const Text(mealPlanToGroceryLabel, style: TextStyle(color: AppColors.purple)),
              ),
              const SizedBox(height: 12),
              // FIT-092's third control, which had no equivalent at all.
              TextButton(
                onPressed: _isLoading || !_goalsLoaded ? null : _generatePlan,
                child: const Text(mealPlanRebuildLabel,
                    style: TextStyle(color: AppColors.textTertiary)),
              ),
              const SizedBox(height: 32),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSlider(String label, double value, double min, double max, Function(double) onChanged, Color color, String unit) {
    return Column(
      children: [
        // M17 · UX-30: the value goes under its label when the two do not fit.
        SpreadWrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(label, style: const TextStyle(color: AppColors.textSecondary, fontSize: 13)),
            Text('${value.toInt()} $unit', style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600)),
          ],
        ),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            activeTrackColor: color,
            inactiveTrackColor: AppColors.surfaceDarkElevated,
            thumbColor: color,
            overlayColor: color.withValues(alpha: 0.2),
          ),
          // M18 AW-7: a coach's target outside the track (keto carbs, a large
          // athlete's calories) broke the Slider's assertion. The thumb stays
          // on the track; the figure above is still the member's own.
          child: Slider(value: value.clamp(min, max), min: min, max: max, onChanged: onChanged,
              // M25 · W6 · EA-I4-09: says the figure drawn above it (the
              // member's own, also off the track), not a percentage; a step
              // either way says the track's value.
              // M25 · FIX4 · M25-DI-07: in the figure's own form (toInt, as it
              // is drawn above): a step to 179.99999999999997 was said "180 g"
              // and then drawn "179 g".
              semanticFormatterCallback: (v) =>
                  '${((v - value.clamp(min, max)).abs() < 1e-6 ? value : v).toInt()} $unit'),
        ),
      ],
    );
  }
}
