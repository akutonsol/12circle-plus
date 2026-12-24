import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/observability/app_failure.dart';

/// Module 25 — Admin Dashboard data access.
/// Backed by SECURITY DEFINER RPCs (`admin_platform_stats`, `admin_recent_users`)
/// that enforce role='admin' server-side, so no broad RLS is loosened.
class AdminService {
  final _db = Supabase.instance.client;

  Future<Map<String, dynamic>> getPlatformStats() =>
      _recorded('getPlatformStats', () async {
        final res = await _db.rpc('admin_platform_stats');
        if (res is Map) return Map<String, dynamic>.from(res);
        return <String, dynamic>{};
      });

  Future<List<Map<String, dynamic>>> getRecentUsers({int limit = 20}) =>
      _recorded('getRecentUsers', () async {
        final res =
            await _db.rpc('admin_recent_users', params: {'p_limit': limit});
        if (res is List) {
          return res.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        }
        return <Map<String, dynamic>>[];
      });

  /// M24 · H-05r: a failed read is RECORDED, then passed on unchanged — the dashboard
  /// still draws its error card, and operations can now learn the console is failing.
  /// The convention of AdminMetricsService / AdminTrustService (M23 · H-05).
  Future<T> _recorded<T>(String read, Future<T> Function() body) async {
    try {
      return await body();
    } catch (e, st) {
      reportError('AdminService.$read', e, st);
      rethrow;
    }
  }
}
