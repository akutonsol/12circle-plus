// J7 · decimal and comma entry for measured values (P5 audit, P2), and the
// source review's data-integrity finding (2026-12-06): the input formatters
// refused a keystroke by keeping the previous text, so the next keystrokes
// built a DIFFERENT valid number -- "1,200" became "1,20" (logged as 1.2),
// "1.2" reps became "12", "-62" and "6a2" became "62". Nothing is filtered any
// more: the field holds exactly what was typed or pasted, and anything that is
// not a plain number is refused (null) and flagged, never rewritten.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:circle_fitness/core/utils/decimal_input.dart';

void main() {
  group('parseDecimalInput', () {
    test('a point decimal reads as typed', () {
      expect(parseDecimalInput('62.5'), 62.5);
      expect(parseDecimalInput(' 80 '), 80);
      expect(parseDecimalInput('7.25'), 7.25);
      expect(parseDecimalInput('1200'), 1200);
    });

    test('an unambiguous comma decimal reads as the same number', () {
      expect(parseDecimalInput('62,5'), 62.5);
      expect(parseDecimalInput('62,25'), 62.25);
      expect(parseDecimalInput('0,5'), 0.5);
      expect(parseDecimalInput(',5'), 0.5);
    });

    test('an unfinished decimal is refused, not read as the whole number', () {
      // Owner instruction 2026-12-06: "1," saved as a draft of 1 while the
      // member paused before the decimals.
      expect(parseDecimalInput('62.'), isNull);
      expect(parseDecimalInput('62,'), isNull);
      expect(parseDecimalInput('1,'), isNull);
      expect(parseDecimalInput('1.'), isNull);
    });

    test('a comma that may be a thousands separator is refused, never read as a decimal', () {
      expect(parseDecimalInput('1,200'), isNull);
      expect(parseDecimalInput('1,2,0'), isNull);
      expect(parseDecimalInput('1.200,5'), isNull);
      expect(parseDecimalInput('12,500'), isNull);
    });

    test('negatives, letters and other junk are refused, never stripped into a number', () {
      for (final t in ['-62', '-5', '+5', '6a2', '6x', 'abc', '6o', '1e3', 'NaN',
          'Infinity', '1.2.3', '62.5.1', '62,5,1', '6 2', '.', ',']) {
        expect(parseDecimalInput(t), isNull, reason: t);
      }
    });

    test('too many digits are refused, never truncated', () {
      expect(parseDecimalInput('12345'), isNull, reason: 'five whole digits');
      expect(parseDecimalInput('10.555'), isNull, reason: 'three decimals');
      expect(parseDecimalInput('105', maxWhole: 2), isNull);
      expect(parseDecimalInput('10.55', maxWhole: 2, maxDecimals: 1), isNull);
      expect(parseDecimalInput('7.5', maxWhole: 2, maxDecimals: 1), 7.5);
    });

    test('nothing typed is null (the caller decides what empty means)', () {
      expect(parseDecimalInput(''), isNull);
      expect(parseDecimalInput('   '), isNull);
    });
  });

  group('parseWholeNumberInput', () {
    test('whole numbers read as typed', () {
      expect(parseWholeNumberInput('12'), 12);
      expect(parseWholeNumberInput(' 8 '), 8);
      expect(parseWholeNumberInput('0'), 0);
    });

    test('a fraction is refused, never read as the digits run together', () {
      expect(parseWholeNumberInput('1.2'), isNull, reason: 'it used to become 12');
      expect(parseWholeNumberInput('1,2'), isNull);
      expect(parseWholeNumberInput('8.'), isNull);
    });

    test('signs, letters and too many digits are refused', () {
      for (final t in ['-8', '+8', '8a', 'a8', '1234', '1e2', '']) {
        expect(parseWholeNumberInput(t), isNull, reason: t);
      }
    });
  });

  group('numberInputProblem', () {
    test('nothing to say for an empty or readable field', () {
      expect(numberInputProblem('', what: 'weight'), isNull);
      expect(numberInputProblem('62,5', what: 'weight'), isNull);
      expect(numberInputProblem('8', what: 'reps', whole: true), isNull);
    });

    test('names the field and quotes exactly what was entered', () {
      expect(numberInputProblem('1,200', what: 'weight'), allOf(contains('weight'), contains('1,200')));
      expect(numberInputProblem('1.2', what: 'reps', whole: true),
          allOf(contains('reps'), contains('1.2'), contains('whole number')));
      expect(numberInputProblem('-62', what: 'weight'), contains('-62'));
      expect(numberInputProblem('6a2', what: 'weight'), contains('6a2'));
      expect(numberInputProblem('62,', what: 'weight'), contains('"62,"'));
    });
  });

  test('the decimal keyboard has a decimal key', () {
    expect(decimalKeyboard, const TextInputType.numberWithOptions(decimal: true));
  });
}
