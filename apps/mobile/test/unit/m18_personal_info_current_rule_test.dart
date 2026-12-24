import 'package:circle_fitness/features/profile/presentation/personal_info_screen.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 18 · PN-F7 (M17 progress review, finding 7) · OD-M18-01.
//
// RECORDS THE RULE AS IT IS; it does not say the rule is right. Since M17
// Personal Info reads a measured value with parseDecimalInput's defaults (at
// most 4 whole digits and 2 decimals, no trailing separator), so "80." and
// "80.555", which it saved before (as 80 and 80.555), are refused, with
// "Enter a valid number for <field>." where the other measured-value screens
// name the problem (numberInputProblem). Whether to accept them again, and
// what to say, is OD-M18-01 (awaiting the owner). When the owner decides,
// change THIS test with the screen: it exists so that change cannot happen
// unseen.
//
// Pure function (buildPersonalInfoPayload). Not mocked.

Map<String, dynamic> _payload(
        {String height = '', String weight = '', String goal = ''}) =>
    buildPersonalInfoPayload(
      firstName: 'A',
      lastName: 'B',
      gender: null,
      dateOfBirth: null,
      phone: '',
      isCoach: false,
      height: height,
      weight: weight,
      goalWeight: goal,
      fitnessGoal: null,
      activityLevel: null,
      trainingDays: 3,
      trainingLocation: null,
      nutritionGoal: null,
    );

Matcher _refused(String label) => throwsA(isA<FormatException>()
    .having((e) => e.message, 'message', 'Enter a valid number for $label.'));

void main() {
  group('Personal Info, as of Mission 18 (OD-M18-01 open)', () {
    for (final typed in ['80.', '80.555']) {
      test(
          '"$typed" is refused for weight, goal weight and height, with the '
          'field named and no reason', () {
        expect(() => _payload(weight: typed), _refused('weight'));
        expect(() => _payload(goal: typed), _refused('goal weight'));
        expect(() => _payload(height: typed), _refused('height'));
      });
    }

    test('control: two decimals, a comma decimal and a whole number are read',
        () {
      expect(_payload(weight: '80.55')['weight_kg'], 80.55);
      expect(_payload(weight: '80,5')['weight_kg'], 80.5);
      expect(_payload(height: '180')['height_cm'], 180);
      expect(_payload(goal: '')['weight_goal_kg'], isNull,
          reason: 'a cleared field is sent as null');
    });
  });
}
