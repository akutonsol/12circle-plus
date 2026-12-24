import 'package:circle_fitness/core/utils/decimal_input.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 16 · the Mission 15 review's minor-6: the message for a number that
// cannot be saved named the wrong problem. "1000" estimated minutes (three
// digits allowed) was "not a whole number"; a negative value ("-5" for a goal,
// "-8" reps) was told to "use a point or a comma for decimals". The message
// now says what is wrong. WHAT is accepted is unchanged — the last group pins
// the readers' answers for every input here.

void main() {
  group('the message names the real problem', () {
    test('too many digits for a whole number', () {
      final m = numberInputProblem('1000',
          what: 'estimated minutes', whole: true, maxWhole: 3)!;
      expect(m, contains('"1000"'));
      expect(m, contains('too many digits: use at most 3'));
      expect(m, isNot(contains('not a whole number')),
          reason: 'THE defect: 1000 is a whole number');
    });

    test('too many digits before the decimal point', () {
      final m = numberInputProblem('12345', what: 'weight')!;
      expect(m, contains('"12345"'));
      expect(m,
          contains('too many digits: use at most 4 before the decimal point'));
      expect(m, isNot(contains('comma')),
          reason: 'THE defect: no separator involved');
    });

    test('a negative value', () {
      for (final (text, whole) in [
        ('-5', false),
        ('-72.5', false),
        ('-8', true),
        ('-62,5', false)
      ]) {
        final m =
            numberInputProblem(text, what: 'value', whole: whole, maxWhole: 7)!;
        expect(m, contains('"$text"'));
        expect(m, contains('cannot be negative'), reason: text);
        expect(m, isNot(contains('comma')),
            reason: 'THE defect: $text got a separator hint');
        expect(m, isNot(contains('not a whole number')), reason: text);
      }
    });

    test('too many decimals', () {
      final m = numberInputProblem('62.555', what: 'weight')!;
      expect(m, contains('at most 2 decimals'));
      final rpe =
          numberInputProblem('7,25', what: 'RPE', maxWhole: 2, maxDecimals: 1)!;
      expect(rpe, contains('at most 1 decimal'));
      expect(rpe, isNot(contains('decimals.')), reason: 'singular');
    });
  });

  // Review of the copy change (P3): the sign was named as the only problem
  // when the number had another one, and leading zeros were "too large".
  group('a negative number with a second problem', () {
    test('the second problem is named, not only the sign', () {
      final reps =
          numberInputProblem('-1.5', what: 'reps', whole: true, maxWhole: 3)!;
      expect(reps, contains('not a whole number'),
          reason: 'fixing only the sign ("1.5") would be refused again');
      expect(numberInputProblem('-12345', what: 'weight'),
          contains('too many digits'));
      expect(numberInputProblem('-62.555', what: 'weight'),
          contains('too many decimals'));
    });

    test('control: when only the sign is wrong, the sign is named', () {
      expect(numberInputProblem('-5', what: 'weight'),
          contains('cannot be negative'));
      expect(numberInputProblem('-62,5', what: 'weight'),
          contains('cannot be negative'));
    });

    test('leading zeros are counted as digits, and said as digits', () {
      final m = numberInputProblem('0050',
          what: 'estimated minutes', whole: true, maxWhole: 3)!;
      expect(m, contains('too many digits'));
      expect(m, isNot(contains('too large')), reason: '0050 is 50: not large');
    });
  });

  group('unchanged messages', () {
    test('a decimal where a whole number is needed', () {
      expect(numberInputProblem('1.2', what: 'reps', whole: true),
          allOf(contains('"1.2"'), contains('not a whole number')));
    });

    test('an ambiguous or unreadable value keeps the separator hint', () {
      for (final text in ['1,200', '6a2', '70kg', 'abc', '1.2.3']) {
        expect(numberInputProblem(text, what: 'weight'),
            allOf(contains('"$text"'), contains('point or a comma')),
            reason: text);
      }
    });

    test('readable and empty fields have nothing to say', () {
      expect(numberInputProblem('', what: 'weight'), isNull);
      expect(
          numberInputProblem('999', what: 'minutes', whole: true, maxWhole: 3),
          isNull);
      expect(numberInputProblem('62,5', what: 'weight'), isNull);
    });
  });

  group('a message exactly when the reader refuses', () {
    const inputs = [
      '',
      '0',
      '5',
      '-5',
      '50',
      '999',
      '1000',
      '0050',
      '1.2',
      '-1.5',
      '62,5',
      '62.555',
      '7,25',
      '12345',
      '1,200',
      '6a2',
      'abc',
      '-',
      '-.',
      '.5',
      '1e3',
      '+5',
      ' 62.5 ',
      '1.2.3'
    ];
    for (final (whole, maxWhole, maxDecimals) in [
      (false, 4, 2),
      (false, 7, 2),
      (false, 2, 1),
      (true, 3, 2),
      (true, 4, 2),
      (true, 5, 2)
    ]) {
      test('whole: $whole, $maxWhole digits, $maxDecimals decimals', () {
        for (final text in inputs) {
          final t = text.trim();
          final readable = t.isEmpty ||
              (whole
                  ? parseWholeNumberInput(t, maxDigits: maxWhole) != null
                  : parseDecimalInput(t,
                          maxWhole: maxWhole, maxDecimals: maxDecimals) !=
                      null);
          final problem = numberInputProblem(text,
              what: 'x',
              whole: whole,
              maxWhole: maxWhole,
              maxDecimals: maxDecimals);
          expect(problem == null, readable,
              reason: '"$text": a message iff refused');
        }
      });
    }
  });

  group('what is accepted is unchanged', () {
    test('the readers refuse exactly as before', () {
      expect(parseWholeNumberInput('1000', maxDigits: 3), isNull);
      expect(parseWholeNumberInput('-8'), isNull);
      expect(parseDecimalInput('-5', maxWhole: 7), isNull);
      expect(parseDecimalInput('12345'), isNull);
      expect(parseDecimalInput('62.555'), isNull);
      expect(parseDecimalInput('7,25', maxWhole: 2, maxDecimals: 1), isNull);
      expect(parseDecimalInput('1,200'), isNull);
      expect(parseDecimalInput('62,5'), 62.5);
      expect(parseWholeNumberInput('999', maxDigits: 3), 999);
    });
  });
}
