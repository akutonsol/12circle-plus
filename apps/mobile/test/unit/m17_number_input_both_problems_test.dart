import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · M17-006 (Mission 16 follow-up ENG-M16-C1) · a negative number
// with a second problem was told only the second one: "-1000" where three
// digits are allowed said "too many digits", and once that was fixed ("-100")
// it said "cannot be negative". Two refusals for one value. The message now
// names both. What is accepted is unchanged (m16_number_input_messages_test
// pins it over 24 inputs × 6 field configurations); only the wording of a
// refusal that already happened changes.
//
// Pure function. Not mocked.
// HOW TO SEE IT FAIL: lib/core/utils/decimal_input.dart from
// cplus-run/mission17/before_copies/m17006/ (failfirst/m17_m17006_prefix.log).

void main() {
  group('a negative number with a second problem names both', () {
    test('"-1000" minutes (3 digits allowed)', () {
      final m = numberInputProblem('-1000',
          what: 'estimated minutes', whole: true, maxWhole: 3)!;
      expect(m, contains('too many digits'));
      expect(m, contains('cannot be negative'),
          reason: 'THE defect: the sign was only named after the next attempt');
    });

    test('"-1.5" reps', () {
      final m =
          numberInputProblem('-1.5', what: 'reps', whole: true, maxWhole: 3)!;
      expect(m, contains('not a whole number'));
      expect(m, contains('cannot be negative'), reason: 'THE defect');
    });

    test('"-12345" and "-62.555" kg', () {
      for (final (text, problem) in [
        ('-12345', 'too many digits'),
        ('-62.555', 'too many decimals'),
      ]) {
        final m = numberInputProblem(text, what: 'weight')!;
        expect(m, contains(problem), reason: text);
        expect(m, contains('cannot be negative'), reason: 'THE defect: $text');
      }
    });

    test('the input is still quoted exactly, once', () {
      final m = numberInputProblem('-1000',
          what: 'estimated minutes', whole: true, maxWhole: 3)!;
      expect('"-1000"'.allMatches(m), hasLength(1));
    });
  });

  group('controls: unchanged', () {
    test('only the sign wrong: the sign alone, as before', () {
      expect(numberInputProblem('-5', what: 'weight'),
          'Check the weight: "-5" cannot be negative.');
    });

    test('no sign: no mention of one', () {
      for (final (text, whole, maxWhole) in [
        ('1000', true, 3),
        ('1.5', true, 3),
        ('12345', false, 4),
        ('62.555', false, 4),
        ('abc', false, 4),
      ]) {
        final m = numberInputProblem(text,
            what: 'weight', whole: whole, maxWhole: maxWhole)!;
        expect(m, isNot(contains('negative')), reason: text);
      }
    });

    test('readable or empty: no message', () {
      expect(numberInputProblem('', what: 'weight'), isNull);
      expect(numberInputProblem('62.5', what: 'weight'), isNull);
      expect(
          numberInputProblem('100',
              what: 'estimated minutes', whole: true, maxWhole: 3),
          isNull);
    });

    test('what is accepted is unchanged', () {
      for (final t in ['-1000', '-1.5', '-5', '-12345', '-62.555']) {
        expect(parseWholeNumberInput(t, maxDigits: 3), isNull, reason: t);
        expect(parseDecimalInput(t), isNull, reason: t);
      }
    });
  });
}
