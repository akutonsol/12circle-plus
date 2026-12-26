import 'dart:convert';

import 'package:circle_fitness/core/observability/app_failure.dart';
import 'package:circle_fitness/features/coach_notes/presentation/coach_notes_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// Mission 32 · LA-1 · item 1 (sweep_qa finding 1, class M27R B4-F4): a coach
// note whose answer was lost stayed hidden until the app restarted.
//
// The `coach_notes` insert commits, then the answer is lost
// (`http.ClientException`). `CoachNoteService.addNote` turned every error
// into `false`, so the sheet skipped its re-read of `clientNotesProvider`
// (a never-disposed family): the stored note stayed off the list. Now the
// service keeps the error (`lastError`) and a lost answer is followed by the
// same re-read as a save, so the list shows what the server holds. What the
// coach is told is unchanged ("Could not save note. Try again.", the text
// kept), and a refusal the server answered still reads nothing.
//
// The duplicate on Retry is C.5 #4 (lost-but-committed writes): not touched.
//
// MOCKED: a fake PostgREST for `coach_notes` (real sheet, real service).
// HOW TO SEE IT FAIL: coach_notes_sheet.dart / coach_note_service.dart at
// 39be922 (log eng_la1_1_before.*).

const _uid = '00000000-0000-4000-8000-00000032a101';
const _client = 'client-x';
const _note = 'Left knee: no deep squats until cleared';
const _notSaved = 'Could not save note. Try again.';

String _b64(Map<String, Object?> m) =>
    base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

String _jwt() {
  final exp = DateTime.now()
          .add(const Duration(days: 3650))
          .millisecondsSinceEpoch ~/
      1000;
  return '${_b64({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${_b64({'sub': _uid, 'role': 'authenticated', 'exp': exp, 'aud': 'authenticated'})}.'
      'not-verified-client-side';
}

class _SeededSession extends LocalStorage {
  @override
  Future<void> initialize() async {}
  @override
  Future<String?> accessToken() async => jsonEncode({
        'access_token': _jwt(),
        'token_type': 'bearer',
        'expires_in': 315360000,
        'refresh_token': 'test-refresh',
        'user': {
          'id': _uid,
          'app_metadata': {},
          'user_metadata': {},
          'aud': 'authenticated',
          'created_at': '2026-01-01T00:00:00Z',
        },
      });
  @override
  Future<bool> hasAccessToken() async => true;
  @override
  Future<void> persistSession(String persistSessionString) async {}
  @override
  Future<void> removePersistedSession() async {}
}

class _MemoryStore extends GotrueAsyncStorage {
  final Map<String, String> _m = {};
  @override
  Future<String?> getItem({required String key}) async => _m[key];
  @override
  Future<void> setItem({required String key, required String value}) async =>
      _m[key] = value;
  @override
  Future<void> removeItem({required String key}) async => _m.remove(key);
}

enum _Insert { ok, lostAfterCommit, lostBeforeCommit, refused }

/// `coach_notes`: reads answer [notes]; the insert behaves as [insert].
class _Server extends http.BaseClient {
  _Insert insert = _Insert.ok;
  final notes = <Map<String, Object?>>[];
  int reads = 0;
  int inserts = 0;

  void reset() {
    insert = _Insert.ok;
    notes.clear();
    reads = 0;
    inserts = 0;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!request.url.path.endsWith('/coach_notes')) {
      return _json([], 200, request);
    }
    if (request.method == 'GET') {
      reads++;
      return _json(notes, 200, request);
    }
    if (request.method == 'POST') {
      inserts++;
      if (insert == _Insert.refused) {
        return _json({'message': 'refused', 'code': 'XX000'}, 500, request);
      }
      if (insert == _Insert.lostBeforeCommit) {
        throw http.ClientException('Connection refused', request.url);
      }
      final row =
          jsonDecode((request as http.Request).body) as Map<String, dynamic>;
      notes.insert(0, {
        ...row,
        'id': 'n${notes.length + 1}',
        'created_at': '2026-12-25T10:00:00Z',
      });
      if (insert == _Insert.lostAfterCommit) {
        // Committed on the server; the answer never reaches the app.
        throw http.ClientException(
            'Connection closed before full header was received', request.url);
      }
      return _json(null, 201, request);
    }
    return _json([], 200, request);
  }

  http.StreamedResponse _json(Object? body, int status, http.BaseRequest r) =>
      http.StreamedResponse(Stream.value(utf8.encode(jsonEncode(body))), status,
          request: r, headers: {'content-type': 'application/json'});
}

void main() {
  final server = _Server();
  final reported = <AppFailure>[];

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: server,
      authOptions: FlutterAuthClientOptions(
        localStorage: _SeededSession(),
        pkceAsyncStorage: _MemoryStore(),
        detectSessionInUri: false,
      ),
      debug: false,
    );
  });

  setUp(() {
    server.reset();
    reported.clear();
    setFailureSink(reported.add);
  });
  tearDown(resetFailureSink);

  Future<void> openSheet(WidgetTester t) async {
    await t.binding.setSurfaceSize(const Size(500, 1000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () =>
                  showCoachNotesSheet(context, ref, _client, 'Ana Lee'),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(find.text('No notes yet. Add your first below.'), findsOneWidget,
        reason: 'premise: the client has no notes yet');
  }

  Future<void> write(WidgetTester t) async {
    await t.enterText(find.byType(TextField), _note);
    await t.tap(find.byIcon(Icons.send));
    await t.pumpAndSettle();
  }

  /// The note drawn as a tile in the list (not the composer's text).
  Finder listed() =>
      find.descendant(of: find.byType(ListView), matching: find.text(_note));

  String composer(WidgetTester t) =>
      t.widget<TextField>(find.byType(TextField)).controller!.text;

  testWidgets(
      'THE defect: the note was stored but its answer was lost; the list is '
      'read again and shows it', (t) async {
    await openSheet(t);
    final readsBefore = server.reads;
    server.insert = _Insert.lostAfterCommit;
    await write(t);

    expect(server.inserts, 1, reason: 'premise: one insert was sent');
    expect(server.notes, hasLength(1),
        reason: 'premise: the server holds the note');
    expect(
        reported.map((f) => f.origin), contains('CoachNoteService.addNote'),
        reason: 'premise: the save is recorded as failed (lost answer)');
    expect(reported.single.error, isA<http.ClientException>(),
        reason: 'premise: the failure is the connection');
    expect(find.text(_notSaved), findsOneWidget,
        reason: 'unchanged: the coach is told as before');
    expect(composer(t), _note, reason: 'unchanged: what was typed is kept');
    expect(server.reads, readsBefore + 1,
        reason: 'THE defect (B4-F4 class): no re-read after a lost answer');
    expect(listed(), findsOneWidget,
        reason: "THE defect: the server's note stayed off the list");
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'control: a lost answer that did NOT store the note: read again, and '
      'the list still shows no note', (t) async {
    await openSheet(t);
    final readsBefore = server.reads;
    server.insert = _Insert.lostBeforeCommit;
    await write(t);
    expect(server.notes, isEmpty, reason: 'premise: nothing stored');
    expect(find.text(_notSaved), findsOneWidget);
    expect(server.reads, readsBefore + 1);
    expect(listed(), findsNothing,
        reason: "the server's truth: an unsaved note is never listed");
    expect(find.text('No notes yet. Add your first below.'), findsOneWidget);
  });

  testWidgets(
      'control: a refusal the server answered (500) reads nothing, and says '
      'what it said before', (t) async {
    await openSheet(t);
    final readsBefore = server.reads;
    server.insert = _Insert.refused;
    await write(t);
    expect(server.inserts, 1, reason: 'premise');
    expect(reported.single.error, isA<PostgrestException>(),
        reason: 'premise: answered by the server');
    expect(find.text(_notSaved), findsOneWidget);
    expect(composer(t), _note);
    expect(server.reads, readsBefore,
        reason: 'a refusal changed nothing: no re-read, as today');
  });

  testWidgets('control: a saved note clears the composer and is listed',
      (t) async {
    await openSheet(t);
    final readsBefore = server.reads;
    await write(t);
    expect(find.text(_notSaved), findsNothing);
    expect(composer(t), isEmpty);
    expect(server.reads, readsBefore + 1);
    expect(listed(), findsOneWidget);
    expect(reported, isEmpty);
  });
}
