import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:circle_fitness/core/config/app_env.dart';
import 'package:circle_fitness/features/ai_nutrition/data/ai_nutrition_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

// Mission 23 · P3 · E-18 (category-1 part only) · the AI nutrition request is
// bounded.
//
// The service's own Dio had no timeouts: a connection that never opened, or a
// request whose answer never came, left the member on "thinking" for ever.
// Its timeouts were already mapped (`_causeOf`) to the existing "Couldn't
// reach the AI coach" text; they were never set. The default Dio now has a
// 15 s connect timeout and a receive timeout of 180 s. The function's answer
// is one JSON response (not streamed) and the Supabase gateway answers 504 to
// a request whose function has sent nothing for 150 s, on every plan (its
// request idle timeout), so no answer can come later than about 150 s: none
// is cut (review NU-3; it was 420 s). A Dio passed in is used as given. The
// HEIC media type is not part of this item.
//
// Harness: the service's real default Dio and its real IO adapter, over a
// fake dart:io HttpClient (HttpOverrides) that never connects, or connects and
// never answers; fake time (testWidgets) moves the clock. MOCKED.
// HOW TO SEE IT FAIL: ai_nutrition_service.dart as it was before this item
// (p3_impl/NU/logs/E-18_before.log): the request is still pending at 10 min.

const _notReached =
    "Couldn't reach the AI coach — check your connection and try again.";

const _env = EnvConfig(
  environment: AppEnvironment.qa,
  supabaseUrl: 'https://qa-ref.supabase.co',
  supabaseAnonKey: 'qa-anon-key',
  stripePublishableKey: 'pk_test_qa',
);

/// A dart:io client whose connection never opens ([connects] false), or opens
/// and whose answer never comes.
class _SilentClient implements HttpClient {
  _SilentClient({required this.connects});
  final bool connects;
  int opened = 0;

  @override
  Duration? connectionTimeout;
  @override
  Duration idleTimeout = const Duration(seconds: 15);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    opened++;
    return connects
        ? Future.value(_SilentRequest())
        : Completer<HttpClientRequest>().future;
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _SilentRequest implements HttpClientRequest {
  @override
  final HttpHeaders headers = _Headers();
  @override
  bool followRedirects = true;
  @override
  int maxRedirects = 5;
  @override
  bool persistentConnection = true;

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  Future<HttpClientResponse> close() => Completer<HttpClientResponse>().future;

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Starts a turn with the service's own (default) Dio over [client]; the
/// outcome is filled in when the request ends.
({List<Object> errors, List<String> replies}) _ask(_SilentClient client) {
  final errors = <Object>[];
  final replies = <String>[];
  HttpOverrides.runZoned(() {
    AiNutritionService(env: _env, accessToken: () => 'token')
        .sendMessage(message: 'hi', history: const []).then(replies.add,
            onError: (Object e) => errors.add(e));
  }, createHttpClient: (_) => client);
  return (errors: errors, replies: replies);
}

void main() {
  testWidgets(
      'a connection that never opens ends at 15 s, as "Couldn\'t reach"',
      (t) async {
    final client = _SilentClient(connects: false);
    final out = _ask(client);
    await t.pump(const Duration(seconds: 1));
    expect(client.opened, 1, reason: 'premise: the request was started');
    await t.pump(const Duration(seconds: 13));
    expect(out.errors, isEmpty, reason: 'not before its 15 s');
    await t.pump(const Duration(seconds: 2));
    expect(out.errors, hasLength(1),
        reason: 'THE defect: no connect timeout, it waited for ever');
    final e = out.errors.single;
    expect(e, isA<AiNutritionException>());
    expect((e as AiNutritionException).message, _notReached);
    expect(e.cause, isA<TimeoutException>());
    expect(out.replies, isEmpty);
  });

  testWidgets(
      'an answer that never comes ends after the function\'s own limit, '
      'as "Couldn\'t reach"', (t) async {
    final client = _SilentClient(connects: true);
    final out = _ask(client);
    await t.pump(const Duration(seconds: 1));
    expect(client.opened, 1, reason: 'premise: the request was sent');
    // An answer can come until the gateway's 150 s request idle timeout (its
    // 504 too): nothing is cut before then.
    await t.pump(const Duration(seconds: 155));
    expect(out.errors, isEmpty,
        reason: 'an answer the function can still give is not cut');
    await t.pump(const Duration(seconds: 30)); // 186 s in all
    expect(out.errors, hasLength(1),
        reason: 'THE defect: no receive timeout, it waited for ever');
    final e = out.errors.single as AiNutritionException;
    expect(e.message, _notReached);
    expect(e.cause, isA<TimeoutException>());
  });

  test('control: a Dio passed in is used as given (its options untouched)',
      () async {
    final dio = Dio();
    final adapter = _Answering();
    dio.httpClientAdapter = adapter;
    final reply = await AiNutritionService(
            dio: dio, env: _env, accessToken: () => 'token')
        .sendMessage(message: 'hi', history: const []);
    expect(reply, 'ok');
    expect(dio.options.connectTimeout, isNull);
    expect(dio.options.receiveTimeout, isNull);
    expect(adapter.seen!.receiveTimeout, isNull);
  });
}

class _Answering implements HttpClientAdapter {
  RequestOptions? seen;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    seen = options;
    return ResponseBody.fromString(jsonEncode({'text': 'ok'}), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    });
  }

  @override
  void close({bool force = false}) {}
}
