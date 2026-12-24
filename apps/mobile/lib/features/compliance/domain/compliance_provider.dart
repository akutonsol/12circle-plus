import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/realtime/realtime.dart';
import '../../auth/domain/auth_provider.dart';
import '../../dashboard/domain/still_reading.dart';
import '../data/compliance_service.dart';

final complianceServiceProvider =
    Provider<ComplianceService>((ref) => ComplianceService());

/// Coach's active-client adherence roster, worst-first.
///
/// P0-FL-59f: follows the coach by id (a refreshed token reads nothing again)
/// and its rows, and its failure, are marked as theirs: Riverpod keeps both
/// through a change of account. The service answers for whoever is signed in
/// as it asks, so an answer asked across a change is nobody's.
final complianceRosterProvider =
    FutureProvider<List<ComplianceSummary>>((ref) async {
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  final service = ref.watch(complianceServiceProvider);
  // Mission 15 (coach–client D6): the roster is the coach's ACTIVE clients, so
  // it follows the relationship table, as the dashboard's roster does
  // (`coachClientsProvider`). It was read once per session: a client who ended
  // the coaching stayed on it, and their card opened a page RLS now refuses.
  // Not on the ticker's initial 0 (mission 16): it lands a microtask after
  // this read has gone out and read the whole roster — seven queries — a
  // second time on open. Only a change re-reads, as for streakProvider.
  watchTableChanges(ref, 'coach_client_relationships');
  return ownedRead(uid, () async {
    void stillTheirs() {
      if (!accountLeft(uid)) return;
      throw StateError('compliance roster: the signed-in account changed');
    }

    stillTheirs();
    final List<ComplianceSummary> roster;
    try {
      roster = await service.getRoster();
    } catch (e, st) {
      // M25 · EA-I4-07: "Could not load compliance." was said and recorded
      // nowhere ([ownedRead] only marks whose failure it is). Recorded once
      // per read, unless the coach left meanwhile: not their outage.
      if (!accountLeft(uid)) reportError('complianceRosterProvider', e, st);
      rethrow;
    }
    stillTheirs();
    return roster;
  });
});
