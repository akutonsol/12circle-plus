import 'dart:async';
import 'dart:convert';

import 'package:circle_fitness/core/notifications/notification_watcher.dart';
import 'package:circle_fitness/features/notifications/data/notification_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../support/quiet_realtime.dart';
import '../support/two_member_postgrest.dart' show memberA, signInAs, signOut;

/// R3-13 (lead, Phase 5). The bell's live list and the notification watcher
/// streamed `notifications` with no limit (the watcher with no order either):
/// every row the member ever received on every (re)connect, and past
/// PostgREST's 1000-row cap an arbitrary 1000. Both are now the newest 50,
/// newest first — the page the Notifications screen shows.

class _Recorder extends http.BaseClient {
  final List<Uri> reads = [];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith('/notifications') && request.method == 'GET') {
      reads.add(request.url);
    }
    return http.StreamedResponse(Stream.value(utf8.encode('[]')), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

late _Recorder _server;

void _expectBounded(Uri u) {
  expect(u.queryParameters['limit'], '50', reason: 'unbounded: $u');
  expect(u.queryParameters['order'], startsWith('created_at.desc'),
      reason: 'not newest first: $u');
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _server = _Recorder();
    await initTwoMemberSupabaseQuietly(_server);
  });

  setUp(() async {
    await signOut();
    _server.reads.clear();
  });

  test('the bell\'s live list reads the newest 50', () async {
    await signInAs(memberA);
    final sub = NotificationService()
        .streamNotifications(owner: memberA)
        .listen((_) {});
    addTearDown(sub.cancel);
    for (var i = 0; i < 10 && _server.reads.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(_server.reads, isNotEmpty);
    _server.reads.forEach(_expectBounded);
  });

  testWidgets('the watcher reads the newest 50', (t) async {
    await t.runAsync(() => signInAs(memberA));
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(home: NotificationWatcher(child: SizedBox()))));
    for (var i = 0; i < 10 && _server.reads.isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(_server.reads, isNotEmpty);
    _server.reads.forEach(_expectBounded);
    await t.pumpWidget(const SizedBox());
  });
}
