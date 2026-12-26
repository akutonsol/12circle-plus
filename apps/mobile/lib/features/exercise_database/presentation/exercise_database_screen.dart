import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../../shared/widgets/app_scaffold.dart';
import '../../auth/domain/auth_provider.dart';
import '../../dashboard/domain/still_reading.dart' show signedInUid, stillSignedIn, stoppedFor;
import '../../payments/presentation/paywall_gate.dart' show confirmedRoleRead;
import '../domain/exercise_database_provider.dart';
import '../domain/custom_exercise_provider.dart';
import '../data/exercise_database_service.dart';
import '../data/custom_exercise_service.dart';
import '../data/models/exercise_detail_model.dart';
import '../domain/library_merge.dart';
import '../../../core/widgets/chip_strip.dart' show textLineSize;
import '../../../core/widgets/spread_wrap.dart';
import '../../../core/utils/count_label.dart';

/// The exercise card's button label (Mission 17 · UX-49: also measured, to
/// choose the grid's columns).
const _kViewDetails = TextStyle(color: Colors.white, fontSize: 9,
    fontWeight: FontWeight.w700, letterSpacing: 1.5);

class _C {
  static const bg                   = Color(0xFF0E0E0F);
  static const surfaceContainerHigh = Color(0xFF2A2A2B);
  static const surfaceContainerMax  = Color(0xFF353436);
  static const glassCard            = Color(0x99201F20);
  static const primary              = Color(0xFFDDB7FF);
  static const primaryContainer     = Color(0xFFB76DFF);
  static const onSurface            = Color(0xFFE5E2E3);
  static const onSurfaceVar         = Color(0xFFCDC3D0);
  static const outline              = Color(0xFF968E99);
  static const outlineVar           = Color(0xFF4B444F);
  static const tertiary             = Color(0xFF6FFBBE);
  static const secondary            = Color(0xFFADC6FF);
  static const amber                = Color(0xFFFFD580);
}

class ExerciseDatabaseScreen extends ConsumerStatefulWidget {
  const ExerciseDatabaseScreen({super.key});
  @override
  ConsumerState<ExerciseDatabaseScreen> createState() => _ExerciseDatabaseScreenState();
}

class _ExerciseDatabaseScreenState extends ConsumerState<ExerciseDatabaseScreen> {
  final _searchCtrl = TextEditingController();
  String _search           = '';
  String _selectedCategory = 'All';
  String _selectedMuscle   = 'All';
  String _selectedEquipment= 'All';
  String _selectedDifficulty = 'All';
  final _service = ExerciseDatabaseService();
  bool _enriching = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  /// Coach/admin bulk video enrichment — resolves real embeddable YouTube ids for
  /// every exercise name (built-in library + custom) via the edge function, in
  /// batches, and caches them so they play in-app.
  Future<void> _runVideoEnrichment() async {
    if (_enriching) return;
    final names = <String>{
      for (final e in _service.getAllExercises()) e.name,
    }.where((n) => n.trim().isNotEmpty).toList();
    final messenger = ScaffoldMessenger.of(context);
    // M32 · OW-1 #2: taken before the first batch. Each next batch goes out
    // only while this screen is open and its account is still signed in (as
    // the content center's `_enrichAll`): they went out with the next
    // account's token.
    final owner = signedInUid();
    setState(() => _enriching = true);
    var total = 0;
    var failedBatch = false;
    try {
      const batch = 40;
      for (var i = 0;
          i < names.length && mounted && stillSignedIn(owner);
          i += batch) {
        final slice = names.sublist(i, (i + batch).clamp(0, names.length));
        final updated = await CustomExerciseService().enrichExerciseVideos(slice);
        if (updated == null) { failedBatch = true; break; }
        total += updated;
      }
    } finally {
      if (mounted && stillSignedIn(owner)) setState(() => _enriching = false);
    }
    // Nothing is said for an account that left (recorded).
    if (stoppedFor(owner, 'ExerciseDatabaseScreen._runVideoEnrichment',
        'enrich exercise videos')) {
      return;
    }
    messenger.showSnackBar(SnackBar(
      content: Text(failedBatch
          ? 'Video enrichment failed — check YOUTUBE_API_KEY / deploy.'
          : 'Video enrichment done — ${countLabel(total, 'exercise')} now ${total == 1 ? 'has' : 'have'} an in-app video.'),
      backgroundColor: failedBatch ? const Color(0xFFFFB4AB) : _C.primaryContainer));
  }

  @override
  Widget build(BuildContext context) {
    // ── Hardcoded library ──────────────────────────────────────────────────────
    final builtIn = _service.getAllExercises();

    // ── Supabase custom exercises (coach's + global approved) ─────────────────
    final myAsync     = ref.watch(myExercisesProvider);
    final globalAsync = ref.watch(globalApprovedExercisesProvider);

    final custom = <ExerciseDetail>[
      ...myAsync.whenOrNull(data: (d) => d) ?? [],
      ...globalAsync.whenOrNull(data: (d) => d) ?? [],
    ];

    // Deduplicate by id (custom may overlap global approved); what happens to
    // a built-in exercise the library also has is OD-34 (library_merge.dart).
    final allExercises = mergeExerciseLists(
        first: builtIn, second: custom,
        builtInIds: {for (final e in builtIn) e.id});

    final muscleGroups  = _service.getMuscleGroups();
    final equipmentList = _service.getEquipmentList();
    final categories    = _service.getCategories();
    final difficulties  = _service.getDifficultyList();

    final filtered = _service.filterExercises(
      exercises: allExercises,
      category:   _selectedCategory,
      muscleGroup: _selectedMuscle,
      equipment:  _selectedEquipment,
      difficulty: _selectedDifficulty,
      search:     _search,
    );

    final isLoading = myAsync.isLoading || globalAsync.isLoading;
    // P0-FL-45b · the role of the member signed in NOW, or null while it is
    // unknown (read loading/failed, or the held value is another member's).
    // Unknown → neither staff tool, as for "no role" before.
    final role = confirmedRoleRead(ref.watch(currentUserProfileProvider),
            ref.watch(currentUserProvider))
        ?.role;
    final isStaff = role == 'coach' || role == 'admin';

    return AppScaffold(
      showBackButton: true,
      body: Stack(children: [
        Positioned.fill(
          child: Image.asset('assets/images/background.png',
            fit: BoxFit.cover,
            color: Colors.black.withValues(alpha: 0.65),
            colorBlendMode: BlendMode.darken,
            errorBuilder: (_, __, ___) => Container(color: _C.bg))),

        Column(children: [
          // ── Header ────────────────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                // M17 · UX-20: the title wraps (unbounded beside its icons,
                // it overflowed from 1.3x — at 1x in the test font).
                const Expanded(
                  child: Text('Exercise Database',
                    style: TextStyle(color: _C.onSurface, fontSize: 24,
                      fontWeight: FontWeight.w800, letterSpacing: -0.5))),
                // Coach/admin: bulk-resolve in-app videos for the whole catalog.
                if (isStaff)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: GestureDetector(
                      onTap: _enriching ? null : _runVideoEnrichment,
                      child: _enriching
                        ? const SizedBox(width: 20, height: 20,
                            child: CircularProgressIndicator(color: _C.tertiary, strokeWidth: 2))
                        : const Icon(Icons.video_library_outlined, color: _C.tertiary, size: 22))),
                if (isLoading)
                  const SizedBox(width: 16, height: 16,
                    child: CircularProgressIndicator(color: _C.primary, strokeWidth: 2)),
                if (!isLoading && custom.isNotEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: _C.primaryContainer.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: _C.primaryContainer.withValues(alpha: 0.3))),
                    child: Text('+${custom.length} custom',
                      style: const TextStyle(color: _C.primaryContainer, fontSize: 10,
                        fontWeight: FontWeight.w700))),
              ]),
              const SizedBox(height: 10),

              // Search
              Container(
                // Mission 17 · UX-50: a fixed size cut the text off at large text; it grows with it.
                constraints: const BoxConstraints(minHeight: 46),
                decoration: BoxDecoration(
                  color: _C.surfaceContainerHigh.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.06))),
                child: Row(children: [
                  const SizedBox(width: 14),
                  Icon(Icons.search, color: _C.outline.withValues(alpha: 0.7), size: 18),
                  const SizedBox(width: 10),
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      style: const TextStyle(color: _C.onSurface, fontSize: 13),
                      onChanged: (v) => setState(() => _search = v),
                      decoration: const InputDecoration(
                        hintText: 'Search name, muscle, tag…',
                        hintStyle: TextStyle(color: _C.outline, fontSize: 13),
                        border: InputBorder.none, isDense: true,
                        contentPadding: EdgeInsets.zero))),
                  if (_search.isNotEmpty)
                    GestureDetector(
                      onTap: () { _searchCtrl.clear(); setState(() => _search = ''); },
                      child: Padding(
                        padding: const EdgeInsets.only(right: 12),
                        child: Icon(Icons.close, color: _C.outline.withValues(alpha: 0.6), size: 16))),
                ])),
              const SizedBox(height: 8),

              // Filter row 1: Category + Difficulty
              Row(children: [
                Expanded(child: _DropdownFilter(
                  label: 'Category',
                  value: _selectedCategory,
                  options: categories,
                  activeColor: _C.tertiary,
                  onChanged: (v) => setState(() => _selectedCategory = v ?? 'All'))),
                const SizedBox(width: 8),
                Expanded(child: _DropdownFilter(
                  label: 'Difficulty',
                  value: _selectedDifficulty,
                  options: difficulties,
                  activeColor: _C.amber,
                  onChanged: (v) => setState(() => _selectedDifficulty = v ?? 'All'))),
              ]),
              const SizedBox(height: 8),

              // Filter row 2: Muscle + Equipment
              Row(children: [
                Expanded(child: _DropdownFilter(
                  label: 'Muscle',
                  value: _selectedMuscle,
                  options: muscleGroups,
                  activeColor: _C.primary,
                  onChanged: (v) => setState(() => _selectedMuscle = v ?? 'All'))),
                const SizedBox(width: 8),
                Expanded(child: _DropdownFilter(
                  label: 'Equipment',
                  value: _selectedEquipment,
                  options: equipmentList,
                  activeColor: _C.secondary,
                  onChanged: (v) => setState(() => _selectedEquipment = v ?? 'All'))),
              ]),
              const SizedBox(height: 8),

              // Result count + clear filters
              // M17 · UX-20: Clear filters goes under the count when both do
              // not fit (a Row: it overflowed at 3x).
              SpreadWrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                Text('${filtered.length} exercise${filtered.length == 1 ? '' : 's'}',
                  style: TextStyle(color: _C.onSurfaceVar.withValues(alpha: 0.55), fontSize: 11)),
                if (_hasActiveFilter)
                  GestureDetector(
                    onTap: _clearFilters,
                    child: const Text('Clear filters',
                      style: TextStyle(color: _C.primary, fontSize: 11,
                        fontWeight: FontWeight.w700))),
              ]),
              // Your exercises / published exercises could not be read: say so,
              // rather than showing the built-in library as if it were all.
              if (myAsync.hasError || globalAsync.hasError) ...[
                const SizedBox(height: 8),
                ExerciseListsLoadFailed(onRetry: () => refreshExerciseLists(ref.invalidate)),
              ],
            ])),

          // ── Grid ──────────────────────────────────────────────────────────
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Icon(Icons.fitness_center,
                        color: _C.outline.withValues(alpha: 0.3), size: 48),
                      const SizedBox(height: 12),
                      Text('No exercises found',
                        style: TextStyle(
                          color: _C.onSurfaceVar.withValues(alpha: 0.5), fontSize: 15)),
                      if (_hasActiveFilter) ...[
                        const SizedBox(height: 10),
                        TextButton(
                          onPressed: _clearFilters,
                          child: const Text('Clear filters', style: TextStyle(color: _C.primary))),
                      ]
                    ]))
                // Mission 17 · UX-49: two columns while a card's button label
                // fits on one line in a card that wide (as Coach Tools, UX-8);
                // otherwise one, so the card has room for its words.
                : LayoutBuilder(builder: (gridCtx, box) {
                    final card = (box.maxWidth - 40 - 12) / 2;
                    final twoFit = textLineSize(gridCtx, 'VIEW DETAILS', _kViewDetails).width
                        <= card - 20 - 12;
                    return GridView.builder(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 120),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: twoFit ? 2 : 1, crossAxisSpacing: 12,
                      mainAxisSpacing: 12, childAspectRatio: 0.60),
                    itemCount: filtered.length,
                    itemBuilder: (_, i) => _ExerciseCard(
                      exercise: filtered[i],
                      onTap: () {
                        ref.read(selectedExerciseDetailProvider.notifier).state = filtered[i];
                        context.push('/exercise-detail');
                      }));
                  })),
        ]),

        // Coach: create a new exercise (with form video, instructions, etc.).
        if (role == 'coach')
          Positioned(
            right: 20, bottom: 24,
            child: GestureDetector(
              onTap: () => context.push('/create-exercise'),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(colors: [_C.primaryContainer, _C.primary]),
                  borderRadius: BorderRadius.circular(999),
                  boxShadow: [BoxShadow(color: _C.primaryContainer.withValues(alpha: 0.4), blurRadius: 18, offset: const Offset(0, 6))]),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.add_rounded, color: Colors.white, size: 20),
                  SizedBox(width: 6),
                  Text('New Exercise', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w800)),
                ]))),
          ),
      ]),
    );
  }

  bool get _hasActiveFilter =>
      _selectedCategory != 'All' ||
      _selectedMuscle   != 'All' ||
      _selectedEquipment!= 'All' ||
      _selectedDifficulty != 'All' ||
      _search.isNotEmpty;

  void _clearFilters() {
    _searchCtrl.clear();
    setState(() {
      _search             = '';
      _selectedCategory   = 'All';
      _selectedMuscle     = 'All';
      _selectedEquipment  = 'All';
      _selectedDifficulty = 'All';
    });
  }
}

// ── Dropdown Filter ───────────────────────────────────────────────────────────
class _DropdownFilter extends StatelessWidget {
  final String label;
  final String value;
  final List<String> options;
  final Color activeColor;
  final ValueChanged<String?> onChanged;
  const _DropdownFilter({
    required this.label, required this.value,
    required this.options, required this.activeColor,
    required this.onChanged});

  bool get _active => value != 'All';

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, box) {
    // Mission 17 · UX-50: a fixed 40 dp cut the choice off once it wrapped
    // (3x on 320 dp). The filter stays compact (dense, 40 dp) while its choice
    // fits on one line beside the arrow; otherwise it grows with its words.
    final oneLine = textLineSize(context, value,
            const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)).width
        <= box.maxWidth - 2 - 20 - 16;
    return AnimatedContainer(
    duration: const Duration(milliseconds: 200),
    // No alignment (final review R1-F1): the dropdown then fills the chip, so
    // it opens from anywhere on it, as when the chip was a fixed 40 dp.
    constraints: const BoxConstraints(minHeight: 40),
    decoration: BoxDecoration(
      color: _active
          ? activeColor.withValues(alpha: 0.12)
          : _C.surfaceContainerMax.withValues(alpha: 0.6),
      borderRadius: BorderRadius.circular(10),
      border: Border.all(
        color: _active
            ? activeColor.withValues(alpha: 0.4)
            : _C.outlineVar.withValues(alpha: 0.3))),
    padding: const EdgeInsets.symmetric(horizontal: 10),
    child: DropdownButtonHideUnderline(
      child: DropdownButton<String>(
        value: value,
        isExpanded: true,
        isDense: oneLine,
        itemHeight: null,
        dropdownColor: _C.surfaceContainerHigh,
        style: TextStyle(color: _active ? activeColor : _C.onSurface, fontSize: 11,
          fontWeight: _active ? FontWeight.w700 : FontWeight.w400),
        icon: Icon(Icons.keyboard_arrow_down,
          color: _active ? activeColor : _C.outline, size: 16),
        items: options.map((o) => DropdownMenuItem(value: o,
          child: Text(o, style: TextStyle(
            color: o == value ? activeColor : _C.onSurface,
            fontSize: 11,
            fontWeight: o == value ? FontWeight.w700 : FontWeight.w400)))).toList(),
        onChanged: onChanged)));
  });
}

// ── Image helper ──────────────────────────────────────────────────────────────
Widget _exerciseImg(ExerciseDetail ex) {
  if (ex.imageAssetPath != null) {
    return Image.asset(ex.imageAssetPath!, fit: BoxFit.cover,
      errorBuilder: (_, __, ___) => const _NoImage());
  }
  if (ex.imageUrl != null) {
    return CachedNetworkImage(
      imageUrl: ex.imageUrl!, fit: BoxFit.cover,
      errorWidget: (_, __, ___) => const _NoImage(),
      placeholder: (_, __) => const _NoImage());
  }
  return const _NoImage();
}

// ── Exercise Card ─────────────────────────────────────────────────────────────
class _ExerciseCard extends StatelessWidget {
  final ExerciseDetail exercise;
  final VoidCallback onTap;
  const _ExerciseCard({required this.exercise, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final levelColor = _levelColor(exercise.difficulty);
    final isCustom = exercise.coachId != null;

    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(
          color: _C.glassCard,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: isCustom
              ? _C.primaryContainer.withValues(alpha: 0.3)
              : Colors.white.withValues(alpha: 0.05))),
        clipBehavior: Clip.antiAlias,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Stack(fit: StackFit.expand, children: [
              _exerciseImg(exercise),
              // Gradient overlay
              const DecoratedBox(decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [Colors.transparent, Color(0xCC0E0E0F)],
                  stops: [0.5, 1.0],
                  begin: Alignment.topCenter, end: Alignment.bottomCenter))),
              // Top badges
              // M17 · UX-20: the badges wrap (a Row: they overflowed the
              // card from 2x); MINE stays at the right while it fits.
              Positioned(top: 8, left: 8, right: 8,
                child: Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                  Wrap(spacing: 4, runSpacing: 4, children: [
                    _Badge(
                      label: exercise.difficulty.substring(0, 3).toUpperCase(),
                      color: levelColor),
                    _Badge(
                      label: exercise.category.substring(0, 3).toUpperCase(),
                      color: _C.tertiary),
                  ]),
                  if (isCustom)
                    _Badge(label: 'MINE', color: _C.primaryContainer),
                ])),
            ])),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(exercise.name,
                style: const TextStyle(color: _C.onSurface, fontSize: 13,
                  fontWeight: FontWeight.w700),
                maxLines: 1, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 3),
              Row(children: [
                Container(width: 5, height: 5,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: _C.primary)),
                const SizedBox(width: 5),
                Expanded(
                  child: Text('${exercise.muscleGroup} · ${exercise.equipment}',
                    style: const TextStyle(color: _C.onSurfaceVar, fontSize: 9,
                      fontWeight: FontWeight.w500, letterSpacing: 0.3),
                    maxLines: 1, overflow: TextOverflow.ellipsis)),
              ]),
            ])),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
            // Mission 17 · UX-49: a fixed 32 cut the label off once it wrapped
            // (from 1.3x); it is at least 32 and grows with its label (the
            // card's image gives up the room).
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF842BD2), Color(0xFFB76DFF)],
                  begin: Alignment.centerLeft, end: Alignment.centerRight),
                borderRadius: BorderRadius.circular(8)),
              alignment: Alignment.center,
              child: const Text('VIEW DETAILS',
                textAlign: TextAlign.center,
                style: _kViewDetails))),
        ])));
  }

  Color _levelColor(String d) {
    switch (d.toLowerCase()) {
      case 'beginner':     return _C.secondary;
      case 'advanced':     return _C.tertiary;
      case 'elite':        return _C.primary;
      default:             return _C.onSurfaceVar;
    }
  }
}

// ── Supporting widgets ────────────────────────────────────────────────────────
class _Badge extends StatelessWidget {
  final String label;
  final Color color;
  const _Badge({required this.label, required this.color});
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.2),
      borderRadius: BorderRadius.circular(5),
      border: Border.all(color: color.withValues(alpha: 0.35))),
    child: Text(label, style: TextStyle(color: color, fontSize: 8,
      fontWeight: FontWeight.w700, letterSpacing: 0.5)));
}

class _NoImage extends StatelessWidget {
  const _NoImage();
  @override
  Widget build(BuildContext context) => Container(
    color: const Color(0xFF201F20),
    child: const Center(
      child: Icon(Icons.fitness_center_outlined,
        color: Color(0xFF4B444F), size: 32)));
}

/// Shown when the coach's own or the published exercises could not be read:
/// the list below then holds only the built-in library.
class ExerciseListsLoadFailed extends StatelessWidget {
  const ExerciseListsLoadFailed({super.key, required this.onRetry});
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Row(children: [
        const Icon(Icons.cloud_off_rounded, color: Color(0xFFFFB4AB), size: 16),
        const SizedBox(width: 6),
        const Expanded(
          child: Text("Couldn't load your and the published exercises — showing the built-in library only.",
            style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 12))),
        TextButton(onPressed: onRetry, child: const Text('Try again')),
      ]);
}
