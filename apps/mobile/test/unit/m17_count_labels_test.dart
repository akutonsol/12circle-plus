import 'dart:io';

import 'package:circle_fitness/core/utils/count_label.dart';
import 'package:circle_fitness/features/checkins/data/models/checkin_model.dart';
import 'package:circle_fitness/features/checkins/domain/checkin_hub.dart';
import 'package:circle_fitness/features/classes/data/models/class_model.dart';
import 'package:circle_fitness/features/classes/domain/whats_on.dart';
import 'package:circle_fitness/features/nutrition/domain/meal_row.dart';
import 'package:circle_fitness/features/workout/domain/workout_day.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 17 · UX-24 · counts in the singular for one.
//
// About thirty labels wrote "$n days", "$n members", "$n exercises"… with no
// singular, so a member saw "1 days left", "1 members", "1 sets", a workout
// card "1 exercises", the meal-plan picker "1 days" (it offers a one-day
// plan), and a workout 7–10 days old "1 weeks ago". The app already wrote the
// singular in a dozen other places (home_session_card, plan_summary,
// connect_sections…); countLabel is that rule in one place.
//
// The guard below reads lib/ for a count followed by a plural noun on a line
// that does not choose the singular. Each exception names why it cannot be 1.
// HOW TO SEE IT FAIL: the files from cplus-run/mission17/before_copies/ux24/
// (failfirst/m17_ux24_prefix.log). No app code is mocked.
//
// UX-32: the guard missed a word between the count and its noun ("1 active
// challenges") and a score of nouns: a class's "1 spots left" / "1 places
// left", a challenge's "1 participants", "1 active clients", a screen
// reader's "Fat 1 grams" and "1 seconds"… It now reads those too; the lines
// are fixed (before_copies/ux32/, failfirst/m17_ux32_prefix.log).

/// A count, then a plural noun — or one word and a plural noun ("1 active
/// challenges", UX-32).
final _countThenPlural = RegExp(
  r"\$(\{[^}]+\}|[A-Za-z_]+) (?:[a-z]+ )?(days|weeks|months|clients|habits|"
  r'points|reps|check-ins|messages|calls|slots|programs|packages|reviews|'
  r'likes|comments|followers|meals|items|hours|minutes|times|goals|members|'
  r'exercises|workouts|sessions|sets|photos|posts|'
  // UX-32: nouns the first list missed ("1 participants", "1 spots left").
  r'challenges|participants|spots|places|steps|profiles|seconds|grams|'
  r'entries|drafts|stubs|coaches|rows|nodes|edges|checks|glasses|stars)\b',
);

/// Lines where the count cannot be one, and why.
const _allowed = <String, String>{
  r"'your ${coaches.length} coaches'": 'only said when coaches.length > 1',
  r"i == 0 ? '1 star' : '${i + 1} stars'": 'i + 1 is 2–5 here',
  r'up to $_maxSeconds seconds': '_maxSeconds is the constant 30',
  "'No \${_side} photos'": 'a side, not a count',
  "'No \${_filterCategory!.label} habits yet.'": 'a category, not a count',
  r"if (highStress > 1)": 'only said when more than one',
  r"if (lowEnergy > 1)": 'only said when more than one',
  r"if (days < 7) return '$days days ago';": 'days is 2–6 here',
  r"if (weeks < 52) return '~${(weeks / 4.345).round()} months';":
      'weeks is at least 9 here: at least 2 months',
};

void main() {
  group('countLabel', () {
    test('one is singular', () {
      expect(countLabel(1, 'day'), '1 day');
      expect(countLabel(1, 'training day'), '1 training day');
    });
    test('zero and many are plural', () {
      expect(countLabel(0, 'member'), '0 members');
      expect(countLabel(2, 'set'), '2 sets');
      expect(countLabel(12, 'exercise'), '12 exercises');
    });
    test('an irregular plural', () {
      expect(countLabel(1, 'person', 'people'), '1 person');
      expect(countLabel(3, 'person', 'people'), '3 people');
    });
  });

  group('workoutDaysAgo', () {
    final now = DateTime(2026, 12, 6, 12);
    String ago(int days) =>
        workoutDaysAgo(now.subtract(Duration(days: days)).toIso8601String(),
            now: now)!;

    test('7–10 days ago is "1 week ago" (it was "1 weeks ago")', () {
      expect(ago(7), '1 week ago');
      expect(ago(10), '1 week ago');
    });
    test('as before otherwise', () {
      expect(ago(0), 'Today');
      expect(ago(1), 'Yesterday');
      expect(ago(3), '3 days ago');
      expect(ago(14), '2 weeks ago');
    });
  });

  group('a check-in\'s average sleep', () {
    String sleep(Object hours) => checkinAnswers(WeeklyCheckin(
          id: 'w1',
          weekNumber: 1,
          weekStartDate: DateTime(2026, 11, 30),
          status: CheckinStatus.submitted,
          responses: [
            CheckinResponse(questionId: 'sleep_hours_avg', answer: hours)
          ],
          overallScore: 0,
        )).firstWhere((a) => a.label == 'Sleep').value;

    test('one hour is singular', () => expect(sleep(1), '1 hour average'));
    test('others as before', () {
      expect(sleep(7.5), '7.5 hours average');
      expect(sleep(8), '8 hours average');
    });
  });

  // UX-32 · through the app's own code.
  group('the last place in a class', () {
    String detail(int capacity, int booked) => classRow(FitnessClass(
          id: 'c1',
          title: 'Strength',
          description: '',
          category: ClassCategory.strength,
          status: ClassStatus.upcoming,
          startTime: DateTime(2026, 12, 7, 18),
          durationMinutes: 45,
          capacity: capacity,
          bookedCount: booked,
          waitlistCount: 0,
          instructor: ClassInstructor(
              id: 'i1', name: 'Nadia', role: 'coach', rating: 5),
          location: 'Studio 2',
          isVirtual: false,
          isBooked: false,
          isWaitlisted: false,
          tags: const [],
        )).detail;

    test('one place is singular', () {
      expect(detail(12, 11), 'Class · Studio 2 · 1 place left');
    });
    test('others as before', () {
      expect(detail(12, 8), 'Class · Studio 2 · 4 places left');
      expect(detail(12, 12), 'Class · Studio 2 · Full');
    });
  });

  group('a macro read aloud', () {
    test('one gram is singular', () {
      expect(const MacroFigure(name: 'Fat', value: 1).spoken, 'Fat 1 gram');
    });
    test('others as before', () {
      expect(const MacroFigure(name: 'Protein', value: 118).spoken,
          'Protein 118 grams');
      expect(const MacroFigure(name: 'Protein', value: 118, target: 140).spoken,
          'Protein 118 of 140 grams');
    });
  });

  test('no count in lib/ says "1 days", "1 members"…', () {
    final offenders = <String>[];
    final files = Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'));
    for (final f in files) {
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        // A fraction's total ("3/8 members", "(2/5 sets)", "2 / 8 glasses",
        // "1 of 4 action items") reads well as a plural: only a count on its
        // own is checked.
        final counts = _countThenPlural.allMatches(line).where((m) {
          final before = line.substring(0, m.start).trimRight();
          return !before.endsWith('/') && !before.endsWith(' of');
        });
        if (counts.isEmpty) continue;
        if (line.trimLeft().startsWith('//')) continue;
        // The line chooses the singular itself.
        // (Exactly 1: not 10, 12 or 1.0 — final review R4-F6.)
        if (RegExp(r"== '?1(?![0-9.])").hasMatch(line)) continue;
        if (_allowed.keys.any(line.contains)) continue;
        offenders.add('${f.path}:${i + 1}: ${line.trim()}');
      }
    }
    // Every line, not the matcher's first few.
    expect(offenders.length, 0,
        reason: 'THE defect: a count with no singular. Use countLabel, or '
            'add the line to _allowed with why it cannot be one. '
            '${offenders.length} lines:\n${offenders.join('\n')}');
  });

  test('premise: the guard finds such a line', () {
    expect(_countThenPlural.hasMatch(r"Text('$sets sets')"), isTrue);
    expect(
        _countThenPlural.hasMatch(r"Text('${g.memberCount} members')"), isTrue);
    expect(_countThenPlural.hasMatch("Text(countLabel(sets, 'set'))"), isFalse);
    // UX-32: a word between the count and the noun, and the added nouns.
    expect(_countThenPlural.hasMatch(r"'${joined.length} active challenges'"),
        isTrue);
    expect(_countThenPlural.hasMatch(r"'$spotsLeft spots left'"), isTrue);
    expect(_countThenPlural.hasMatch(r"'${c.participantCount} participants'"),
        isTrue);
  });
}
