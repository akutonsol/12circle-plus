import 'dart:io';

import 'package:circle_fitness/core/identity/landed_writes.dart';
import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach/presentation/coach_business_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/coach_tools_server.dart';
import '../support/landed_refusing_server.dart';
import '../support/landed_screens.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 27 · D-02, sweep rows #125 (Save), #128 (a certification saved;
// #132 is the add dialog that leads to it, tested through both ways in) and
// #127 (a transformation photo): the coach's Business Profile.
//
// A coach saves; while the update is out the screen that made it goes
// (A -> B -> A, or closed), and a new copy is opened. The new copy read the
// profile BEFORE the update landed and kept it until reopened: the old
// screen's own follow-up (keeping what it saved, or reading again) sat
// behind `mounted` checks. Now the screen that saved says it landed
// (sayLanded, from itself) and every other copy reads again (onLanded).
//
// MOCKED: support/landed_screens.dart (real auth for A and B, AccountScope);
// image_picker answered at its platform channel with a real temporary file.
// HOW TO SEE IT FAIL: lib file from
// cplus-run/mission27/implementations/B2_d02_sites/before/.

/// The first read of every `_load`: the coach's own profile row.
bool _reads(Sent s) => s.table == 'user_profiles';

bool _update(Sent s) => s.method == 'PATCH' && s.table == 'user_profiles';

typedef _Site = ({
  Future<HeldWrite> Function(WidgetTester) start,
  void Function() landed,
  void Function() showsBefore,
  void Function() showsLanded,
  int ownReads,
  int refusedReads,
});

void main() {
  final server = RefusingServer();
  final reported = <AppFailure>[];
  late Directory tmp;
  late File photo;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    tmp = Directory.systemTemp.createTempSync('m27_d02_business');
    photo = File('${tmp.path}/after.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF, 0xD9]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/image_picker'),
            (call) async => photo.path);
  });

  tearDownAll(() => tmp.deleteSync(recursive: true));

  Map<String, Object?> profile(String uid,
          {String bio = 'Alpha bio',
          List<String> certs = const ['NASM'],
          List<String> photos = const []}) =>
      {
        'id': uid,
        'bio': bio,
        'tagline': 'Strong',
        'pricing_monthly': 100,
        'years_experience': 5,
        'specialties': <String>[],
        'certifications': certs,
        'transformation_photo_urls': photos,
        'rating_avg': 4.5,
      };

  /// What the server holds for A from now on.
  void a(Map<String, Object?> row) =>
      server.tables['user_profiles'] = [row, profile(memberB)];

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
    a(profile(memberA));
    server.tables['coach_team_members'] = [];
    server.tables['coach_reviews'] = [];
  });
  tearDown(resetFailureSink);

  final pages = {'business': () => const CoachBusinessScreen()};

  Future<void> openBusiness(WidgetTester t) async {
    await mountLanded(t, pages);
    await openPage(t, 'business');
    expect(find.text('Alpha bio'), findsOneWidget, reason: 'premise');
  }

  Future<void> dialogGone(WidgetTester t) =>
      pumpUntil(t, () => find.byType(AlertDialog).evaluate().isEmpty,
          what: 'the dialog is gone', step: const Duration(milliseconds: 50));

  /// The shown transformation photos.
  Finder photos() => find.byWidgetPredicate((w) =>
      w is Container &&
      w.decoration is BoxDecoration &&
      (w.decoration! as BoxDecoration).image != null);

  /// A shown photo is a NetworkImage, and flutter_test answers its load with
  /// 400: that failure (and only that) is taken.
  void takeImageFailure(WidgetTester t) {
    final e = t.takeException();
    if (e != null && e is! NetworkImageLoadException) throw e;
  }

  const url = 'http://127.0.0.1:1/storage/v1/object/public/coach-media/x.jpg';

  final sites = <String, _Site>{
    '#125 save': (
      start: (t) async {
        await openBusiness(t);
        await t.enterText(find.text('Alpha bio'), 'New bio');
        await settleReal(t);
        final w = holdA(server, 'PATCH', 'user_profiles');
        await t.tap(find.text('Save'));
        await pumpUntil(t, () => w.out, what: 'the save is out');
        return w;
      },
      landed: () => a(profile(memberA, bio: 'New bio')),
      showsBefore: () {
        expect(find.text('Alpha bio'), findsOneWidget);
        expect(find.text('New bio'), findsNothing);
      },
      showsLanded: () {
        expect(find.text('New bio'), findsOneWidget,
            reason: 'the saved bio is shown');
        expect(find.text('Alpha bio'), findsNothing);
      },
      ownReads: 0, // the screen keeps what it saved (no read)
      refusedReads: 0,
    ),
    '#128 remove a certification': (
      start: (t) async {
        await openBusiness(t);
        final w = holdA(server, 'PATCH', 'user_profiles');
        await t.tap(find.descendant(
            of: find.byType(Chip), matching: find.byIcon(Icons.close)));
        await pumpUntil(t, () => w.out, what: 'the certification save is out');
        return w;
      },
      landed: () => a(profile(memberA, certs: [])),
      showsBefore: () => expect(find.text('NASM'), findsOneWidget),
      showsLanded: () => expect(find.text('NASM'), findsNothing,
          reason: 'the removed certification is gone'),
      ownReads: 0,
      refusedReads: 0,
    ),
    '#132 add a certification (dialog)': (
      start: (t) async {
        await openBusiness(t);
        await t.tap(find.text('+ Add').first);
        await settleReal(t);
        await t.enterText(
            find.descendant(
                of: find.byType(AlertDialog), matching: find.byType(TextField)),
            'ACE');
        await settleReal(t);
        final w = holdA(server, 'PATCH', 'user_profiles');
        await t.tap(find.text('Add'));
        await pumpUntil(t, () => w.out, what: 'the certification save is out');
        await dialogGone(t);
        return w;
      },
      landed: () => a(profile(memberA, certs: ['NASM', 'ACE'])),
      showsBefore: () => expect(find.text('ACE'), findsNothing),
      showsLanded: () => expect(find.text('ACE'), findsOneWidget,
          reason: 'the added certification is shown'),
      ownReads: 0,
      refusedReads: 0,
    ),
    '#127 add a photo': (
      start: (t) async {
        await openBusiness(t);
        final w = holdA(server, 'PATCH', 'user_profiles');
        await t.tap(find.text('Add Photo'));
        await pumpUntil(t, () => w.out, what: 'the photo update is out');
        return w;
      },
      landed: () => a(profile(memberA, photos: [url])),
      showsBefore: () => expect(photos(), findsNothing),
      showsLanded: () =>
          expect(photos(), findsOneWidget, reason: 'the photo is shown'),
      ownReads: 1, // the screen reads again after a photo
      // An unconfirmed update (no answer of the database's own) is read
      // again too: it may have landed.
      refusedReads: 1,
    ),
  };

  for (final MapEntry(key: name, value: site) in sites.entries) {
    group(name, () {
      testWidgets(
          'THE defect: A -> B -> A while the update is out, a new screen '
          'opened: it lands and the new screen reads again once', (t) async {
        final w = await site.start(t);
        await switchAwayAndBack(t);
        await openPage(t, 'business');
        site.showsBefore();
        final before = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        site.showsLanded();
        expect(server.readsBy(memberB, _reads), ofB, reason: 'nothing for B');
        takeImageFailure(t);
        await unmountLanded(t);
      });

      testWidgets('closed and reopened while it is out: read again once',
          (t) async {
        final w = await site.start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'business');
        site.showsBefore();
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + 1);
        site.showsLanded();
        takeImageFailure(t);
        await unmountLanded(t);
      });

      testWidgets(
          "control: A -> B while it is out, B opens the screen: B's copy "
          'reads nothing more, and nothing is read as A', (t) async {
        final w = await site.start(t);
        await switchTo(t, memberB);
        await openPage(t, 'business');
        expect(landedListenerCount, 1, reason: "premise: B's copy listens");
        final ofA = server.readsBy(memberA, _reads);
        final ofB = server.readsBy(memberB, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), ofA);
        expect(server.readsBy(memberB, _reads), ofB);
        await unmountLanded(t);
      });

      testWidgets(
          'control: no switch, the screen stays: only its own follow-up',
          (t) async {
        final w = await site.start(t);
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + site.ownReads,
            reason: 'its own follow-up; no read from the signal');
        site.showsLanded();
        takeImageFailure(t);
        await unmountLanded(t);
      });

      testWidgets(
          'control: a failed update after the screen closed: read again only '
          'where the screen itself would have', (t) async {
        server.failing = _update;
        final w = await site.start(t);
        await closePage(t);
        expect(landedListenerCount, 0,
            reason: 'premise: the first copy is gone');
        await openPage(t, 'business');
        final before = server.readsBy(memberA, _reads);
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + site.refusedReads);
        site.showsBefore();
        expect(reported, isNotEmpty, reason: 'the failure is recorded');
        await unmountLanded(t);
      });

      testWidgets(
          'REVIEW_B2 F1: the screen that made the update is still mounted '
          'under a newer copy: the newer copy reads again once and shows it',
          (t) async {
        final w = await site.start(t);
        await pushAgain(t, 'business');
        expect(landedListenerCount, 2,
            reason: 'premise: both copies are mounted');
        site.showsBefore();
        final before = server.readsBy(memberA, _reads);
        site.landed();
        await releaseLanded(t, w);
        expect(server.readsBy(memberA, _reads), before + site.ownReads + 1,
            reason: "the sender's own follow-up, and the newer copy once");
        site.showsLanded();
        takeImageFailure(t);
        await unmountLanded(t);
      });
    });
  }

  testWidgets(
      '#127 a photo update the database refused (42501) after the screen '
      'closed: nothing is read', (t) async {
    server
      ..code = '42501'
      ..refusing = _update;
    final w = await sites['#127 add a photo']!.start(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: the first copy is gone');
    await openPage(t, 'business');
    final before = server.readsBy(memberA, _reads);
    await releaseLanded(t, w);
    expect(server.readsBy(memberA, _reads), before,
        reason: 'the screen itself reads nothing after a refusal');
    expect(photos(), findsNothing);
    await unmountLanded(t);
  });

  /// Holds the next [method] on user_profiles sent by A from now on, and
  /// only it.
  HeldWrite holdOne(String method) {
    final mark = server.log.length;
    bool same(Sent s) =>
        s.method == method && s.table == 'user_profiles' && s.who == memberA;
    return holdA(server, method, 'user_profiles',
        where: (s) =>
            identical(s, server.log.skip(mark).where(same).firstOrNull));
  }

  /// Copy X adds the certification ACE (held) and closes; copy Y is opened.
  Future<HeldWrite> xAddsAceThenYOpens(WidgetTester t) async {
    await openBusiness(t);
    await t.tap(find.text('+ Add').first);
    await settleReal(t);
    await t.enterText(
        find.descendant(
            of: find.byType(AlertDialog), matching: find.byType(TextField)),
        'ACE');
    await settleReal(t);
    final x = holdOne('PATCH');
    await t.tap(find.text('Add'));
    await pumpUntil(t, () => x.out, what: "X's certification is out");
    await dialogGone(t);
    await closePage(t);
    expect(landedListenerCount, 0, reason: 'premise: copy X is gone');
    await openPage(t, 'business');
    expect(find.text('ACE'), findsNothing, reason: 'premise: Y read before');
    return x;
  }

  /// Y edits its bio and taps Save (held).
  Future<HeldWrite> ySaves(WidgetTester t) async {
    await t.enterText(find.text('Alpha bio'), 'Y bio');
    await settleReal(t);
    final y = holdOne('PATCH');
    await t.tap(find.text('Save'));
    await pumpUntil(t, () => y.out, what: "Y's Save is out");
    return y;
  }

  testWidgets(
      "REVIEW_B2 F2 (#125): another copy's certification lands while this "
      "screen's own Save is out: it is read after the Save, and the screen "
      'shows what is stored', (t) async {
    final x = await xAddsAceThenYOpens(t);
    final y = await ySaves(t);
    final before = server.readsBy(memberA, _reads);
    a(profile(memberA, certs: ['NASM', 'ACE'])); // X's landed
    await releaseLanded(t, x);
    expect(server.readsBy(memberA, _reads), before,
        reason: 'not read while its own Save is out');
    expect(find.text('ACE'), findsNothing);
    // Y's Save writes its whole list (NASM): ACE is gone from the profile.
    a(profile(memberA, bio: 'Y bio', certs: ['NASM']));
    await releaseLanded(t, y);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'read once, after its own Save');
    expect(find.text('ACE'), findsNothing,
        reason: 'no certification shown that the profile does not hold');
    expect(find.text('Y bio'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2 F2 (#125): a refresh is already out when this screen's own "
      'Save starts and is answered while it is out: that answer is not '
      'shown over the Save; it is read again after it', (t) async {
    final x = await xAddsAceThenYOpens(t);
    a(profile(memberA, certs: ['NASM', 'ACE'])); // X's landed
    final refresh = holdOne('GET');
    await releaseLanded(t, x);
    expect(refresh.out, isTrue, reason: "premise: Y's refresh is out");
    final y = await ySaves(t);
    final before = server.readsBy(memberA, _reads);
    await releaseLanded(t, refresh); // NASM + ACE, from before Y's Save
    expect(find.text('ACE'), findsNothing,
        reason: 'not shown while its own Save is out');
    a(profile(memberA, bio: 'Y bio', certs: ['NASM']));
    await releaseLanded(t, y);
    expect(server.readsBy(memberA, _reads), before + 1,
        reason: 'read again after its own Save');
    expect(find.text('ACE'), findsNothing,
        reason: 'no certification shown that the profile does not hold');
    expect(find.text('Y bio'), findsOneWidget);
    await unmountLanded(t);
  });

  testWidgets(
      "REVIEW_B2b F2 (#127): a photo update with no answer of the database's "
      "own while this screen's own Save is out: the list read after it is "
      'kept, and a second photo added before the Save answers keeps the first',
      (t) async {
    await openBusiness(t);
    final y = await ySaves(t);
    bool photoPatch(Sent s) =>
        _update(s) &&
        s.who == memberA &&
        s.json.containsKey('transformation_photo_urls');
    List<Object?> sentPhotos(int i) => server.log
        .where(photoPatch)
        .elementAt(i)
        .json['transformation_photo_urls']! as List<Object?>;
    // The first photo's update has no answer of the database's own (XX000):
    // it may have landed, and it did.
    server.failing =
        (s) => photoPatch(s) && server.log.where(photoPatch).length == 1;
    final first = holdA(server, 'PATCH', 'user_profiles', where: photoPatch);
    await t.tap(find.text('Add Photo'));
    await pumpUntil(t, () => first.out, what: 'the photo update is out');
    final url1 = sentPhotos(0).single! as String;
    a(profile(memberA, photos: [url1]));
    await releaseLanded(t, first);
    expect(reported.map((f) => f.origin),
        contains('CoachBusinessScreen._uploadTransformationPhoto.unconfirmed'),
        reason: 'premise: the photo was not confirmed');
    expect(y.answered, isFalse, reason: "premise: the Save is still out");
    expect(find.text('Add Photo'), findsOneWidget,
        reason: 'premise: the photo guard is released');
    expect(photos(), findsOneWidget,
        reason: 'the list read after the photo is shown');
    takeImageFailure(t);
    await t.tap(find.text('Add Photo'));
    await pumpUntil(t, () => server.log.where(photoPatch).length == 2,
        what: 'the second photo update');
    await settleReal(t);
    expect(sentPhotos(1), hasLength(2));
    expect(sentPhotos(1).first, url1,
        reason: "the second photo's update keeps the first photo");
    a(profile(memberA, bio: 'Y bio', photos: sentPhotos(1).cast<String>()));
    await releaseLanded(t, y);
    expect(find.text('Y bio'), findsOneWidget);
    expect(photos(), findsNWidgets(2));
    takeImageFailure(t);
    await unmountLanded(t);
  });

  testWidgets('one listener per open screen, none after it closes', (t) async {
    await mountLanded(t, pages);
    expect(landedListenerCount, 0);
    await openPage(t, 'business');
    expect(landedListenerCount, 1);
    await closePage(t);
    expect(landedListenerCount, 0);
    await unmountLanded(t);
  });
}
