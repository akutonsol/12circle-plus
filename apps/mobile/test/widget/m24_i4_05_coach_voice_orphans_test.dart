import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_focus_section.dart';
import 'package:circle_fitness/features/exercise_database/presentation/widgets/coach_voice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import '../support/coach_tools_server.dart';
import '../support/fake_coach_audio.dart';
import '../support/pump_until.dart';
import '../support/two_member_postgrest.dart';

// Mission 24 · Item 4 · PS-I4-05 (REVIEW_I4_PAGINATION_STORAGE I4-05), the
// recorder's two arms: a coach's voice recording outlived every row that
// named it.
//
//  (a) The upload landed and the overlay row did not (refused, or no row
//      written): the recording stayed in `coach-media` with nothing pointing
//      at it, and a retry uploaded another.
//  (b) A new recording replaced the note on the overlay: the previous
//      recording was never removed.
// `coach-media` is a public bucket, and its read policy lets any signed-in
// member list `voice/<coach>/` -- the exposure SEC-VOICE-1's deletion arm
// (`clearCoachVoice`) closed for a cleared note. Each orphan is now removed
// as the uploading coach; the previous recording only after the row names
// the new one, so a failed save keeps the note there is. A failed removal is
// recorded, not said (the save's own outcome is said as before). Nothing is
// asked as another account.
//
// X2b (REVIEW_I4_X2 F1): an unsaved upload is removed only when the save is
// KNOWN not to have written -- no row answered, or the database refused it
// (the transformation upload's `_refused` rule, now `writeRefused`; avatar
// SA-7 likewise removes only on a 0-row answer). A 500 / XX000, a lost
// connection or a reply lost after the commit say nothing about the write:
// the row may name the recording now, and removing it would leave every
// client a note that cannot play. That upload is KEPT, and the one record of
// the save failure names it.
//
// MOCKED: CoachToolsServer (support/coach_tools_server.dart: real auth for
// two members, every request logged with the account that sent it, storage
// `remove` answering with the objects removed); the microphone and player
// answered at their platform channels (support/fake_coach_audio.dart).
// HOW TO SEE IT FAIL: coach_voice.dart, coach_focus_section.dart and
// custom_exercise_service.dart from cplus-run/mission24/impl/I4_X2/before/
// (logs/I4-05_before.log).

const _old = 'voice/$memberA/ex-1-1700000000000.m4a';
const _sendFailed = "Couldn't send your voice note — try again in a moment. "
    'If it keeps happening, contact support.';

/// [CoachToolsServer], plus a write the database refuses as PostgREST answers
/// a row-level-security refusal: `403 {"code":"42501", ...}`.
class _Server extends CoachToolsServer {
  bool Function(Sent) refusing = (_) => false;

  @override
  void reset() {
    super.reset();
    refusing = (_) => false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final u = request.url;
    if (!u.path.startsWith('/auth/v1/')) {
      final sent = Sent(
          request.method,
          u.path,
          Uri.decodeFull(u.query),
          request is http.Request ? request.body : '',
          TwoMemberPostgrest.who(request));
      if (refusing(sent)) {
        log.add(sent);
        return http.StreamedResponse(
            Stream.value(utf8.encode(jsonEncode({
              'code': '42501',
              'details': null,
              'hint': null,
              'message': 'new row violates row-level security policy for '
                  'table "coach_exercise_media"',
            }))),
            403,
            request: request,
            headers: {'content-type': 'application/json'});
      }
    }
    return super.send(request);
  }
}

void main() {
  final server = _Server();
  final audio = FakeCoachAudio();
  final reported = <AppFailure>[];
  var recorded = 0;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initTwoMemberSupabase(server);
    await audio.warmUp();
  });

  setUp(() {
    server.reset();
    reported.clear();
    recorded = 0;
    setFailureSink(reported.add);
    audio.install();
    server.tables['user_profiles'] = [
      {'id': memberA, 'role': 'coach'},
      {'id': memberB, 'role': 'coach'},
    ];
  });
  tearDown(() {
    resetFailureSink();
    audio.uninstall();
  });

  Iterable<String> origins() => reported.map((f) => f.origin);

  /// Every storage removal: `<the account that asked> <the paths>`.
  List<String> removals() => [
        for (final s in server.log)
          if (s.method == 'DELETE' &&
              s.path == '/storage/v1/object/coach-media')
            '${s.who} ${(s.json['prefixes'] as List).join(',')}',
      ];

  /// The recording this run uploaded.
  String uploaded() => server.log
      .singleWhere((s) =>
          s.method == 'POST' &&
          s.path.startsWith('/storage/v1/object/coach-media/voice/'))
      .path
      .substring('/storage/v1/object/coach-media/'.length);

  /// Holds the recorder bar long enough to be a note, and lets go.
  Future<void> recordNote(WidgetTester t, {bool idle = true}) async {
    final bar = find.byType(CoachVoiceRecorder);
    final g = await t.startGesture(t.getCenter(find
        .descendant(of: bar, matching: find.byType(GestureDetector))
        .first));
    await t.pump(const Duration(milliseconds: 700));
    await pumpUntil(
        t, () => find.textContaining('release to send').evaluate().isNotEmpty,
        what: 'recording');
    await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 850)));
    await g.up();
    if (idle) {
      await pumpUntil(
          t,
          () =>
              find.text('Hold to record a voice note').evaluate().isNotEmpty &&
              audio.filesLeft.isEmpty,
          what: 'the recorder at rest');
    }
    await settleReal(t);
  }

  group('(a) the upload landed, the row did not', () {
    Future<void> recorder(WidgetTester t) async {
      await t.runAsync(() => signInAs(memberA));
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: CoachVoiceRecorder(
                      exerciseId: 'ex-1',
                      resolveExpiry: () => null,
                      onRecorded: () => recorded++)))));
      await settleReal(t);
    }

    // Known not written: removed.
    for (final (name, arrange) in <(String, void Function())>[
      (
        'refused by the database (403 42501)',
        () => server.refusing = (s) => s.table == 'coach_exercise_media'
      ),
      ('no row written', () => server.zeroRows = (s) => true),
    ]) {
      testWidgets(
          '$name: known not written -> removed as the coach who uploaded it; '
          'said as before', (t) async {
        await recorder(t);
        arrange();
        await recordNote(t);
        final path = uploaded();
        expect(path, startsWith('voice/$memberA/ex-1-'), reason: 'premise');
        expect(removals(), ['$memberA $path'],
            reason: 'THE defect: a recording no row names stayed in the '
                'public bucket');
        expect(recorded, 0);
        expect(find.text(_sendFailed), findsOneWidget,
            reason: 'the save failure is said as it was');
        expect(origins(), everyElement('CustomExerciseService.setCoachVoice'),
            reason: 'a removal that worked is not a failure');
        await unmountAll(t);
      });
    }

    // X2b · F1 · the outcome is unknown: KEPT and recorded.
    for (final (name, arrange) in <(String, void Function())>[
      (
        '500 XX000',
        () => server.failing = (s) => s.table == 'coach_exercise_media'
      ),
      (
        'offline',
        () => server.offline = (s) => s.table == 'coach_exercise_media'
      ),
    ]) {
      testWidgets(
          '$name: the save may have landed -> the upload is KEPT, and the one '
          'record of the failure names it; said as before', (t) async {
        await recorder(t);
        arrange();
        await recordNote(t);
        final path = uploaded();
        expect(path, startsWith('voice/$memberA/ex-1-'), reason: 'premise');
        expect(removals(), isEmpty,
            reason: 'F1: the row may name this recording now; removing it '
                'leaves every client a note that cannot play');
        expect(recorded, 0);
        expect(
            find.text(name == 'offline'
                ? "Couldn't send your voice note — check your connection and "
                    'try again.'
                : _sendFailed),
            findsOneWidget,
            reason: 'the save failure is said as it was');
        expect(origins(), ['CustomExerciseService.setCoachVoice'],
            reason: 'recorded once, as before');
        expect('${reported.single}', contains(path),
            reason: 'the kept recording is findable from the record');
        await unmountAll(t);
      });
    }

    testWidgets('control: saved -> nothing is removed', (t) async {
      await recorder(t);
      await recordNote(t);
      expect(recorded, 1);
      expect(removals(), isEmpty);
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        'control: a switch between upload and set removes nothing as B '
        '(nor as A, who is gone)', (t) async {
      await recorder(t);
      final upload = server.hold((s) => s.path.startsWith('/storage/v1/'));
      final bar = find.byType(CoachVoiceRecorder);
      final g = await t.startGesture(t.getCenter(find
          .descendant(of: bar, matching: find.byType(GestureDetector))
          .first));
      await t.pump(const Duration(milliseconds: 700));
      await pumpUntil(
          t, () => find.textContaining('release to send').evaluate().isNotEmpty,
          what: 'recording');
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 850)));
      await g.up();
      await pumpUntil(t, () => server.writes.isNotEmpty, what: 'the upload');
      await switchTo(t, memberB);
      upload.complete();
      await settleReal(t);
      expect(removals(), isEmpty);
      expect(server.writesBy(memberB), isEmpty);
      expect(origins(), ['CustomExerciseService.setCoachVoice']);
      await pumpUntil(t, () => audio.filesLeft.isEmpty,
          what: 'capture removed');
      await unmountAll(t);
    });
  });

  group('(b) a new note replaces the old: the old recording is removed', () {
    Future<void> section(WidgetTester t, {Object? voice}) async {
      server.tables['coach_exercise_media'] = [
        {
          'coach_id': memberA,
          'exercise_id': 'ex-1',
          'focus': ['A brace'],
          'note': 'A note',
          if (voice != null) 'voice_url': voice,
        },
      ];
      t.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(900, 2600);
      addTearDown(t.view.reset);
      await t.runAsync(() => signInAs(memberA));
      await t.pumpWidget(const ProviderScope(
          child: MaterialApp(
              home: Scaffold(
                  body: SingleChildScrollView(
                      child: CoachFocusSection(exerciseId: 'ex-1'))))));
      await settleReal(t);
      await t.tap(find.text('Edit'));
      await settleReal(t);
      expect(find.text('Coach this exercise'), findsOneWidget,
          reason: 'premise');
      expect(find.byType(CoachVoiceRecorder), findsOneWidget,
          reason: 'premise');
    }

    testWidgets('the row names the new one, then the old one is removed',
        (t) async {
      await section(t, voice: _old);
      await recordNote(t);
      final path = uploaded();
      expect(removals(), ['$memberA $_old'],
          reason: 'THE defect: the replaced recording stayed in the public '
              'bucket');
      final upsert = server.log.indexWhere(
          (s) => s.method == 'POST' && s.table == 'coach_exercise_media');
      final removal = server.log.indexWhere((s) => s.method == 'DELETE');
      expect(server.log[upsert].body, contains(path), reason: 'premise');
      expect(removal, greaterThan(upsert),
          reason: 'only once the row no longer names it');
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets('a legacy public URL on the row: its object is removed',
        (t) async {
      await section(t,
          voice: 'https://ref.supabase.co/storage/v1/object/public/'
              'coach-media/$_old');
      await recordNote(t);
      expect(removals(), ['$memberA $_old']);
      expect(reported, isEmpty);
      await unmountAll(t);
    });

    testWidgets(
        'the new note was not saved (500): the old recording is KEPT (the row '
        'still names it), and so is the new upload (the row may name it); '
        'recorded with its path', (t) async {
      await section(t, voice: _old);
      server.failing =
          (s) => s.table == 'coach_exercise_media' && s.method == 'POST';
      await recordNote(t);
      final path = uploaded();
      expect(removals(), isEmpty,
          reason: 'F1: a 500 says nothing about the write');
      expect(find.text(_sendFailed), findsOneWidget);
      expect(origins(), ['CustomExerciseService.setCoachVoice']);
      expect('${reported.single}', contains(path));
      await unmountAll(t);
    });

    testWidgets(
        'the new note was refused (403 42501): the old recording is KEPT; '
        'only the new upload is removed', (t) async {
      await section(t, voice: _old);
      server.refusing =
          (s) => s.table == 'coach_exercise_media' && s.method == 'POST';
      await recordNote(t);
      final path = uploaded();
      expect(removals(), ['$memberA $path']);
      expect(find.text(_sendFailed), findsOneWidget);
      await unmountAll(t);
    });

    testWidgets('control: no earlier note -> nothing is removed', (t) async {
      await section(t);
      await recordNote(t);
      expect(removals(), isEmpty);
      expect(reported, isEmpty);
      await unmountAll(t);
    });
  });
}
