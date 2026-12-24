import '../../../core/utils/count_label.dart';

/// The badge an Upcoming panel row gives a class, from its `classes` row.
///
/// M18 BK-8: online classes are stored with `max_capacity` 9999 (unlimited),
/// so the panels told them "9999 spots". The class screen already shows an
/// online class's seats as "Online" ("Online group calls are unlimited"); an
/// in-person class counts its places as before.
String upcomingClassBadge(Map<String, dynamic> c) => c['is_online'] == true
    ? 'Online'
    : countLabel(c['max_capacity'] as int? ?? 0, 'spot');
