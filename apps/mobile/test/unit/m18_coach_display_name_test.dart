import 'package:circle_fitness/features/auth/domain/auth_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 18 · OA-4 (completeness sweep): the coach's display name came from
// the sign-up metadata only, which nothing updates.
//
// It heads the coach dashboard and is stamped into every check-in reply
// (`weekly_checkins.coach_name`) and the client's "<name> reviewed your
// check-in" notice. A name corrected in Personal Info (which writes
// `user_profiles` only) kept the sign-up name there; a coach who signed up
// with Google or Apple (no `first_name` in the metadata) was "Coach" on every
// reply, though the profile row has the name. It now reads as
// `currentFirstNameProvider` and the top bar do: the profile confirmed for
// this member first, then the metadata keys (`first_name`/`given_name`/
// `full_name`, `last_name`/`family_name`). The "Coach" prefix and fallback
// are unchanged. Rows already stored keep their name (a data decision).
// HOW TO SEE IT FAIL: auth_provider.dart from cplus-run/mission18/
// before_copies/oa4/ (failfirst/m18_oa4_prefix.log).

User _user(Map<String, dynamic> meta) => User(
    id: 'coach-1',
    appMetadata: const {},
    userMetadata: meta,
    aud: 'authenticated',
    createdAt: '2026-01-01T00:00:00Z');

String _name(User? user, Map<String, dynamic>? profile) {
  final c = ProviderContainer(overrides: [
    currentUserProvider.overrideWithValue(user),
    confirmedCurrentProfileProvider.overrideWithValue(profile),
  ]);
  addTearDown(c.dispose);
  return c.read(currentUserDisplayNameProvider);
}

void main() {
  test('a name corrected in Personal Info is the one shown and signed', () {
    expect(
        _name(_user({'first_name': 'Jon', 'last_name': 'Smith'}),
            {'id': 'coach-1', 'first_name': 'Jonathan', 'last_name': 'Smith'}),
        'Coach Jonathan Smith',
        reason: 'THE defect: the sign-up name, which nothing updates');
  });

  test(
      'a Google/Apple coach (no first_name in the metadata) is named from '
      'the profile', () {
    expect(
        _name(_user({'full_name': 'Ada Byron'}),
            {'id': 'coach-1', 'first_name': 'Ada', 'last_name': 'Byron'}),
        'Coach Ada Byron',
        reason: 'THE defect: every reply was signed "Coach"');
  });

  test('with no profile yet, OAuth metadata keys are read', () {
    expect(_name(_user({'given_name': 'Ada', 'family_name': 'Byron'}), null),
        'Coach Ada Byron');
    // review_post PL-8: was 'Coach Ada' (the last name dropped).
    expect(_name(_user({'full_name': 'Ada Byron'}), null), 'Coach Ada Byron');
  });

  test('a full name only: every word kept, first name first (PL-8)', () {
    expect(_name(_user({'full_name': 'Mary Ann Smith'}), null),
        'Coach Mary Ann Smith',
        reason: 'it was "Coach Mary", stamped into check-in replies');
    expect(_name(_user({'name': '  Ada   Byron '}), null), 'Coach Ada Byron');
    expect(_name(_user({'full_name': 'Ada'}), null), 'Coach Ada');
  });

  test('control: a stated last name wins over the rest of the full name', () {
    expect(
        _name(_user({'full_name': 'Mary Ann Smith', 'family_name': 'Smith'}),
            null),
        'Coach Mary Smith');
    expect(
        _name(_user({'full_name': 'Ada Byron'}),
            {'id': 'coach-1', 'first_name': 'Augusta', 'last_name': ''}),
        'Coach Augusta',
        reason: 'a first name from the profile does not borrow the full '
            "name's last words");
  });

  test('control: sign-up metadata only, as before', () {
    expect(_name(_user({'first_name': 'Jon', 'last_name': 'Smith'}), null),
        'Coach Jon Smith');
  });

  test('control: nothing known, or signed out, is "Coach"', () {
    expect(_name(_user({}), null), 'Coach');
    expect(_name(_user({}), {'id': 'coach-1', 'first_name': '  '}), 'Coach');
    expect(_name(null, null), 'Coach');
  });
}
