import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/observability/app_failure.dart';

/// Admin-configurable platform settings (key/value), incl. the marketplace
/// commission rate that 12 Circle takes on marketplace-acquired coaching sales.
class PlatformSettingsService {
  final _db = Supabase.instance.client;

  /// The stored rate; 0.10 only when none is stored.
  ///
  /// M18 AW-9: a FAILED read answered 0.10 too, so a stored 15% was shown as
  /// 10% and the edit dialog opened (and saved) at 10%. It is recorded and
  /// thrown: the card says the rate could not be loaded.
  Future<double> getMarketplaceCommission() async {
    try {
      final row = await _db.from('platform_settings')
          .select('value').eq('key', 'marketplace_commission_rate').maybeSingle();
      return double.tryParse('${row?['value'] ?? ''}') ?? 0.10;
    } catch (e, st) {
      reportError('PlatformSettingsService.getMarketplaceCommission', e, st);
      rethrow;
    }
  }

  Future<bool> setMarketplaceCommission(double rate) async {
    try {
      await _db.from('platform_settings').upsert({
        'key': 'marketplace_commission_rate',
        'value': rate.toStringAsFixed(4),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }, onConflict: 'key');
      return true;
    } catch (_) {
      return false;
      // M18 AW-9: the dialog says it was not saved. Not recorded, and nothing
      // above `return false` in this block: this is the action
      // query_failure_masking_guard_test's ERR-G1 canary matches (an ACTION
      // answering false from its catch is correct).
    }
  }
}

final platformSettingsServiceProvider =
    Provider<PlatformSettingsService>((ref) => PlatformSettingsService());

final marketplaceCommissionProvider = FutureProvider<double>((ref) async {
  return ref.watch(platformSettingsServiceProvider).getMarketplaceCommission();
});
