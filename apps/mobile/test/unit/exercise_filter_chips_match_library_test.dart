import 'package:circle_fitness/features/exercise_database/data/exercise_database_service.dart';
import 'package:circle_fitness/features/exercise_database/data/models/exercise_detail_model.dart';
import 'package:flutter_test/flutter_test.dart';

// C-APP-08 · The exercise filters compared a chip with a row's own word,
// exactly. Chips are groups ("Legs", "Quads", "Arms", "Cable"); rows name
// muscles and machines as the seed migrations (063-073) wrote them
// ("Quadriceps", "Lats", "Biceps", "Cable Machine", a few still raw
// "mid_back" / "dumbbells"). The Train hub's LEGS chip therefore showed no
// exercise at all, and the coach library's "Quads" chip hid every published
// quadriceps exercise.

ExerciseDetail _row(String name, String muscle, String equipment,
        {String category = 'Lower Body', List<String> secondary = const [],
        List<String> tags = const []}) =>
    ExerciseDetail.fromJson({
      'id': name,
      'name': name,
      'category': category,
      'muscle_group': muscle,
      'secondary_muscles': secondary,
      'equipment': equipment,
      'difficulty': 'Beginner',
      'tags': tags,
    });

void main() {
  final svc = ExerciseDatabaseService();

  // Shaped as the seeded library holds them.
  final seeded = [
    _row('Back Squat', 'Quadriceps', 'Barbell'),
    _row('Lat Pulldown', 'Lats', 'Cable Machine', category: 'Upper Body'),
    _row('Face Pull', 'rear_delts', 'cable_machine', category: 'upper_body'),
    _row('Seated Cable Row', 'mid_back', 'cable_machine', category: 'upper_body'),
    _row('Barbell Curl', 'Biceps', 'Barbell', category: 'Upper Body'),
    _row('Dumbbell Fly', 'Chest', 'dumbbells', category: 'Upper Body'),
    _row('Dead Bug', 'Abs', 'Bodyweight', category: 'Core',
        secondary: ['Hip Flexors'], tags: ['Anti-Extension']),
  ];

  List<String> names(Iterable<ExerciseDetail> xs) => [for (final x in xs) x.name];

  test("the Train hub's LEGS chip shows the built-in leg exercises", () {
    final legs = svc.filterExercises(
        exercises: svc.getAllExercises(), muscleGroup: 'Legs');
    expect(legs, isNotEmpty,
        reason: 'THE defect: no built-in row says "Legs" -- they say Quads, '
            'Hamstrings, Glutes, Calves');
    expect(legs.every((e) =>
            ['Quads', 'Hamstrings', 'Glutes', 'Calves'].contains(e.muscleGroup)),
        isTrue);
  });

  test('a muscle chip covers the muscles it names', () {
    expect(names(svc.filterExercises(exercises: seeded, muscleGroup: 'Quads')),
        ['Back Squat']);
    expect(names(svc.filterExercises(exercises: seeded, muscleGroup: 'Back')),
        ['Lat Pulldown', 'Seated Cable Row']);
    expect(names(svc.filterExercises(exercises: seeded, muscleGroup: 'Arms')),
        ['Barbell Curl']);
    expect(names(svc.filterExercises(exercises: seeded, muscleGroup: 'Core')),
        ['Dead Bug']);
    expect(names(svc.filterExercises(exercises: seeded, muscleGroup: 'Shoulders')),
        ['Face Pull']);
  });

  test('an equipment chip covers its spellings', () {
    expect(names(svc.filterExercises(exercises: seeded, equipment: 'Cable')),
        ['Lat Pulldown', 'Face Pull', 'Seated Cable Row']);
    expect(names(svc.filterExercises(exercises: seeded, equipment: 'Dumbbells')),
        ['Dumbbell Fly']);
  });

  test('a category chip ignores case and raw underscores', () {
    expect(svc.filterExercises(exercises: seeded, category: 'Upper Body').length, 5);
  });

  test('search finds secondary muscles and tags whatever their case', () {
    expect(names(svc.filterExercises(exercises: seeded, search: 'hip flexors')),
        ['Dead Bug']);
    expect(names(svc.filterExercises(exercises: seeded, search: 'anti-ext')),
        ['Dead Bug']);
  });

  test('control: a chip that is a single muscle still matches only it', () {
    expect(names(svc.filterExercises(exercises: seeded, muscleGroup: 'Chest')),
        ['Dumbbell Fly']);
    expect(names(svc.filterExercises(exercises: seeded, equipment: 'Barbell')),
        ['Back Squat', 'Barbell Curl']);
  });
}
