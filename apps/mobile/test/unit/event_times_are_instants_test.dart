import 'dart:convert';

import 'package:circle_fitness/features/admin/data/admin_metrics_service.dart';
import 'package:circle_fitness/features/vendor/presentation/event_agenda_screen.dart'
    show fmtSessionTime, sessionInstant;
import 'package:circle_fitness/features/vendor/presentation/vendor_portal_screen.dart'
    show fmtVendorEventDate;
import 'package:flutter/material.dart' show TimeOfDay;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

// C-APP-10 · Event times went out zoneless. `events.event_date` and
// `event_sessions.starts_at/ends_at` are timestamptz, and a string with no
// zone is read as UTC: an Admin's "Dec 12" (local midnight) became 00:00 UTC,
// the evening of Dec 11 west of UTC, where members' lists (which convert)
// showed it; a vendor's 7 pm event became 7 pm UTC.
//
// ── RUN IT AWAY FROM UTC ────────────────────────────────────────────────────
// Dart has no injectable zone. Under TZ=UTC the zoneless and UTC strings name
// the same instant, so the instant checks below also assert the 'Z' marker,
// which fails before the fix in every zone. To see the display half bite:
//   TZ=America/New_York flutter test test/unit/event_times_are_instants_test.dart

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

class _Rpc extends http.BaseClient {
  final bodies = <Map<String, dynamic>>[];
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is http.Request && request.body.isNotEmpty) {
      bodies.add(Map<String, dynamic>.from(jsonDecode(request.body) as Map));
    }
    return http.StreamedResponse(Stream.value(utf8.encode('"ev-1"')), 200,
        request: request, headers: {'content-type': 'application/json'});
  }
}

final _rpc = _Rpc();

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await Supabase.initialize(
      url: 'http://127.0.0.1:1',
      publishableKey: 'test-publishable-key',
      httpClient: _rpc,
      authOptions: FlutterAuthClientOptions(
        localStorage: const EmptyLocalStorage(),
        pkceAsyncStorage: _MemoryStore(),
      ),
      debug: false,
    );
  });

  void isTheInstant(String sent, DateTime local) {
    expect(sent, endsWith('Z'), reason: 'THE defect: sent zoneless');
    expect(DateTime.parse(sent).isAtSameMomentAs(local), isTrue);
  }

  test("an Admin's new event goes out as the instant picked", () async {
    final picked = DateTime(2026, 12, 12); // the date picker's local midnight
    await AdminMetricsService().createEvent(title: 'Open day', eventDate: picked);
    isTheInstant(_rpc.bodies.last['p_event_date'] as String, picked);
  });

  test("an Admin's date change goes out as the instant picked", () async {
    final picked = DateTime(2026, 12, 14);
    await AdminMetricsService().updateEvent(eventId: 'ev-1', eventDate: picked);
    isTheInstant(_rpc.bodies.last['p_event_date'] as String, picked);
  });

  test('an agenda session time goes out as the instant on the event day', () {
    final sent = sessionInstant(DateTime(2026, 12, 12), const TimeOfDay(hour: 9, minute: 30))!;
    isTheInstant(sent, DateTime(2026, 12, 12, 9, 30));
    expect(sessionInstant(DateTime(2026, 12, 12), null), isNull);
  });

  test('a stored instant is shown on the reader\'s clock', () {
    final local = DateTime(2026, 12, 12, 19, 5);
    final stored = local.toUtc().toIso8601String();
    expect(fmtSessionTime(stored), '7:05 PM');
    expect(fmtVendorEventDate(stored), 'Dec 12 · 7:05 PM');
  });
}
