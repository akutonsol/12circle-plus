import 'dart:convert';

import 'package:http/http.dart' as http;

import 'coach_tools_server.dart';
import 'landed_screens.dart';
import 'two_member_postgrest.dart';

// Mission 27 · D-02 (batch B2): a [LandedServer] that can answer a write with
// the database's own refusal, by code (23505: the row is already there).
// [CoachToolsServer.failing] answers XX000 only.

class RefusingServer extends LandedServer {
  /// Writes answered 409 with [code] instead of their own answer.
  bool Function(Sent) refusing = (_) => false;
  String code = '23505';

  @override
  void reset() {
    super.reset();
    refusing = (_) => false;
    code = '23505';
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final answer = await super.send(request);
    final u = request.url;
    if (u.path.startsWith('/auth/v1/')) return answer;
    final sent = Sent(
        request.method,
        u.path,
        Uri.decodeFull(u.query),
        request is http.Request ? request.body : '',
        TwoMemberPostgrest.who(request));
    if (!sent.isWrite || !refusing(sent)) return answer;
    return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode({
          'code': code,
          'message': 'duplicate key value violates unique constraint',
          'details': null,
          'hint': null,
        }))),
        409,
        request: request,
        headers: {'content-type': 'application/json'});
  }
}
