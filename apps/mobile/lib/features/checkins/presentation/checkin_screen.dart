import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/identity/landed_writes.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/time/local_day.dart' show localWeekStart;
import '../../../shared/widgets/app_scaffold.dart';
import '../domain/checkin_hub.dart';
import '../domain/checkin_provider.dart';
import 'checkin_hub_sections.dart';
import '../../../core/widgets/spread_wrap.dart';

class _C {
  static const surfaceContainerHigh= Color(0xFF2A2A2B);
  static const glassCard           = Color(0x99201F20);
  static const primary             = Color(0xFFDDB7FF);
  static const primaryContainer    = Color(0xFFB76DFF);
  static const inversePrimary      = Color(0xFF842BD2);
  static const onSurface           = Color(0xFFE5E2E3);
  static const onSurfaceVar        = Color(0xFFCDC3D0);
  static const outline             = Color(0xFF968E99);
  static const outlineVar          = Color(0xFF4B444F);
  static const tertiary            = Color(0xFF6FFBBE);
}

class _Appt {
  final String type;
  final Color typeColor;
  final String title;
  final String time;
  final String duration;
  final String coach;
  final String action;
  final bool isPending;
  const _Appt({
    required this.type, required this.typeColor, required this.title,
    required this.time, required this.duration, required this.coach,
    required this.action, this.isPending = false,
  });

  static _Appt fromCall(Map<String, dynamic> call) {
    final dt = DateTime.tryParse(call['scheduled_at'] as String? ?? '')?.toLocal()
        ?? DateTime.now();
    final callType = call['call_type'] as String? ?? 'check_in';
    final status   = call['status']    as String? ?? 'scheduled';
    final coachFn  = call['coach_first_name'] as String? ?? '';
    final coachLn  = call['coach_last_name']  as String? ?? '';
    final named    = ('$coachFn $coachLn').trim();
    // M18 · CH-4: no name is "your coach" (the app's words), not "Coach ".
    final coachName= named.isEmpty ? 'your coach' : 'Coach $named';
    final mins     = call['duration_minutes'] as int? ?? 30;

    final hour = dt.hour;
    final ampm = hour < 12 ? 'AM' : 'PM';
    final h12  = hour % 12 == 0 ? 12 : hour % 12;
    final timeStr = '${h12.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')} $ampm';

    final (typeLabel, typeColor) = switch (callType) {
      'check_in'         => ('WEEKLY CHECK-IN', _C.primary),
      'consultation'     => ('STRATEGY CALL',  _C.tertiary),
      'nutrition_review' => ('NUTRITION',      const Color(0xFFF8ACFF)),
      _                  => ('COACHING CALL',  _C.primaryContainer),
    };
    final title = switch (callType) {
      'check_in'         => 'Weekly Check-In',
      'consultation'     => 'Strategy Session',
      'nutrition_review' => 'Nutrition Review',
      _                  => 'Coaching Call',
    };
    final isPending = status == 'scheduled' &&
        dt.isAfter(DateTime.now().add(const Duration(hours: 1)));

    return _Appt(
      type: typeLabel, typeColor: typeColor,
      title: title, time: timeStr, duration: '${mins}m',
      coach: coachName,
      action: isPending ? 'UPCOMING' : 'JOIN',
      isPending: status != 'scheduled',
    );
  }
}

/// Which days of [now]'s week (Monday first) hold a call in [callTimes]
/// (local times).
///
/// J9: days were matched by day-of-month alone, so a call on 8 January lit
/// Tuesday 8 December, and any of the next ten calls in a later month put a
/// dot on this week's day with the same number. Days are now compared as
/// whole dates.
List<bool> weekCallDots(DateTime now, Iterable<DateTime> callTimes) {
  final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
  final days = {for (final t in callTimes) DateTime(t.year, t.month, t.day)};
  return List.generate(
      7, (i) => days.contains(DateTime(monday.year, monday.month, monday.day + i)));
}

class CheckinScreen extends ConsumerStatefulWidget {
  const CheckinScreen({super.key});

  @override
  ConsumerState<CheckinScreen> createState() => _CheckinScreenState();
}

class _CheckinScreenState extends ConsumerState<CheckinScreen> {
  int _selectedDay = 0;
  late int _currentMonth;
  late int _currentYear;

  late List<int> _dates;
  late List<bool> _hasDot;
  final _days = ['MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT', 'SUN'];

  List<_Appt> _appointments = [];
  bool _loading = true;
  /// F-15: a failed read is not an empty schedule. This used to end
  /// `catch (_) { _loading = false; }`, so a client whose session list failed
  /// to load was told they had no upcoming sessions and should book one.
  bool _callsFailed = false;

  /// Nobody is signed in: whether there are sessions is not known, which is not
  /// the same as having none.
  bool _signedOut = false;

  /// M27 · B9 · REVIEW_CROSS_CUTTING XC-F1 (D-02): the upcoming sessions are
  /// the member's `coaching_calls`, which the booking screen books and
  /// cancels. A booking or cancel that lands while this screen is open (made
  /// on a booking screen since closed, or before A -> B -> A) is read again.
  late final StreamSubscription<void> _landed;

  @override
  void initState() {
    super.initState();
    _initWeek();
    _loadCalls();
    _landed = onLanded(LandedData.booking, () {
      if (mounted) _loadCalls();
    }, self: this);
  }

  @override
  void dispose() {
    _landed.cancel();
    super.dispose();
  }

  void _initWeek() {
    final now = DateTime.now();
    // Start from Monday of current week
    // M18 · WEEK (CH-5): by the calendar; 24-hour steps across a clock change
    // showed next Monday's date in the Sunday cell.
    final monday = localWeekStart(now);
    _dates = List.generate(
        7, (i) => DateTime(monday.year, monday.month, monday.day + i).day);
    _currentMonth = now.month - 1; // 0-indexed for display
    _currentYear  = now.year;
    // Select today's day index (0 = Mon)
    _selectedDay  = (now.weekday - 1).clamp(0, 6);
    _hasDot = List.filled(7, false);
  }

  /// P0-FL-59c · another account signed in: the sessions, the coach they are
  /// with and the days they fall on were the last one's.
  void _dropAndReload() {
    setState(() {
      _appointments = [];
      _hasDot = List.filled(7, false);
      _callsFailed = false;
      _loading = true;
    });
    _loadCalls();
  }

  Future<void> _loadCalls() async {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    // An answer for someone who has left is not shown, and the read is made
    // again for whoever is here.
    bool left() => Supabase.instance.client.auth.currentUser?.id != uid;
    if (uid == null) {
      setState(() { _loading = false; _signedOut = true; });
      return;
    }
    try {
      // Loading again, on a retry too: with neither, the answer still to come
      // read as "No upcoming sessions".
      if (mounted) {
        setState(() {
          _callsFailed = false;
          _signedOut = false;
          _loading = true;
        });
      }
      final now = DateTime.now();
      final rows = await Supabase.instance.client
          .from('coaching_calls')
          .select('*, coach:coach_id(first_name, last_name)')
          .eq('client_id', uid)
          .eq('status', 'scheduled')
          .gte('scheduled_at', now.toUtc().toIso8601String())
          // The NEXT ten, stated: postgrest-dart orders DESCENDING when
          // `ascending` is omitted, so this kept the ten furthest calls.
          .order('scheduled_at', ascending: true)
          .limit(10);

      final flats = <Map<String, dynamic>>[];
      for (final r in (rows as List)) {
        final flat = Map<String, dynamic>.from(r as Map);
        final coachMap = flat['coach'] as Map<String, dynamic>? ?? {};
        flat['coach_first_name'] = coachMap['first_name'];
        flat['coach_last_name']  = coachMap['last_name'];
        flats.add(flat);
      }
      // M18 · CH-4: the embed reads `user_profiles`, which a client may not
      // be allowed to read for their coach (OD-M18-56): it comes back null and
      // the line said "with Coach ". Names it did not give are read from
      // `public_profiles`, the projection a client reads a coach's name from
      // (booking_screen, PD-A23(b)). Best-effort: a failed read leaves the
      // calls listed, each "with your coach".
      bool unnamed(Map<String, dynamic> f) =>
          '${f['coach_first_name'] ?? ''}${f['coach_last_name'] ?? ''}'.trim().isEmpty;
      final missing = {
        for (final f in flats)
          if (unnamed(f) && f['coach_id'] is String) f['coach_id'] as String,
      };
      if (missing.isNotEmpty) {
        try {
          final profiles = await Supabase.instance.client
              .from('public_profiles')
              .select('id, first_name, last_name')
              .inFilter('id', missing.toList());
          final byId = {
            for (final p in (profiles as List))
              (p as Map)['id']: Map<String, dynamic>.from(p),
          };
          for (final f in flats) {
            final p = byId[f['coach_id']];
            if (p == null || !unnamed(f)) continue;
            f['coach_first_name'] = p['first_name'];
            f['coach_last_name']  = p['last_name'];
          }
        } catch (e, st) {
          reportError('CheckinScreen._loadCalls.coachNames', e, st);
        }
        if (!mounted) return;
        if (left()) return _dropAndReload();
      }

      final appts = <_Appt>[];
      final callTimes = <DateTime>[];
      for (final flat in flats) {
        appts.add(_Appt.fromCall(flat));
        final dt = DateTime.tryParse(flat['scheduled_at'] as String? ?? '')?.toLocal();
        if (dt != null) callTimes.add(dt);
      }
      if (!mounted) return;
      if (left()) return _dropAndReload();
      setState(() {
        _appointments = appts;
        _hasDot = weekCallDots(DateTime.now(), callTimes);
        _loading = false;
      });
    } catch (e, st) {
      reportError('CheckinScreen._loadCalls', e, st);
      if (mounted && left()) return _dropAndReload();
      if (mounted) setState(() { _loading = false; _callsFailed = true; });
    }
  }

  String get _monthYear {
    const months = ['January','February','March','April','May','June',
      'July','August','September','October','November','December'];
    return '${months[_currentMonth]} $_currentYear';
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(checkinUidProvider, (_, __) => _dropAndReload());
    return AppScaffold(
      body: Stack(
        children: [
          SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 160),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [

                // Month + nav
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(_monthYear,
                        style: const TextStyle(
                          color: _C.onSurface, fontSize: 24,
                          fontWeight: FontWeight.w800, letterSpacing: -0.5)),
                    ),
                    const SizedBox(width: 8),
                    Row(children: [
                      _NavBtn(icon: Icons.chevron_left,
                        onTap: () => setState(() {
                          if (_currentMonth == 0) { _currentMonth = 11; _currentYear--; }
                          else { _currentMonth--; }
                        })),
                      const SizedBox(width: 8),
                      _NavBtn(icon: Icons.chevron_right,
                        onTap: () => setState(() {
                          if (_currentMonth == 11) { _currentMonth = 0; _currentYear++; }
                          else { _currentMonth++; }
                        })),
                    ]),
                  ],
                ),
                const SizedBox(height: 20),

                // Day headers
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: _days.map((d) => Expanded(
                    child: Center(
                      child: Text(d,
                        style: const TextStyle(color: _C.outline, fontSize: 10,
                          fontWeight: FontWeight.w600, letterSpacing: 1)),
                    ),
                  )).toList(),
                ),
                const SizedBox(height: 8),

                // Date row
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: List.generate(_dates.length, (i) {
                    final active = i == _selectedDay;
                    return Expanded(
                      // M26 · W4 · EA-I4-08: says it is a button, and whether it is chosen (one
                      // of several); its name stays the drawn text.
                      child: MergeSemantics(child: Semantics(button: true, selected: active, inMutuallyExclusiveGroup: true, child: GestureDetector(
                        onTap: () => setState(() => _selectedDay = i),
                        child: Column(
                          children: [
                            AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              width: 40, height: 40,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(10),
                                color: active ? _C.inversePrimary : Colors.transparent,
                                boxShadow: active ? [
                                  const BoxShadow(color: Color(0x55842BD2), blurRadius: 12),
                                ] : null,
                              ),
                              alignment: Alignment.center,
                              child: Text('${_dates[i]}',
                                style: TextStyle(
                                  color: active ? Colors.white : _C.onSurface,
                                  fontSize: 15, fontWeight: FontWeight.w700)),
                            ),
                            const SizedBox(height: 6),
                            Container(
                              width: 5, height: 5,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _hasDot[i]
                                    ? _C.primary.withValues(alpha: 0.7)
                                    : Colors.transparent,
                              ),
                            ),
                          ],
                        ),
                      ))),
                    );
                  }),
                ),
                const SizedBox(height: 20),

                // FIT-023 · the hub's two declared controls and its history.
                const CheckinHubSections(),

                const SizedBox(height: 28),

                // Upcoming sessions
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Flexible(
                      child: Padding(
                        padding: EdgeInsets.only(right: 8),
                        child: Text('Upcoming Sessions',
                          style: TextStyle(color: _C.onSurface, fontSize: 22,
                            fontWeight: FontWeight.w700)),
                      ),
                    ),
                    if (_appointments.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                        decoration: BoxDecoration(
                          color: _C.inversePrimary.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: _C.inversePrimary.withValues(alpha: 0.4)),
                        ),
                        child: Text(
                          '${_appointments.length} APPT${_appointments.length == 1 ? '' : 'S'}',
                          style: const TextStyle(color: _C.primary, fontSize: 10,
                            fontWeight: FontWeight.w700, letterSpacing: 1.5)),
                      ),
                  ],
                ),
                const SizedBox(height: 16),

                if (_loading)
                  const Center(child: Padding(
                    padding: EdgeInsets.all(32),
                    child: CircularProgressIndicator(color: _C.primary),
                  ))
                else if (_callsFailed)
                  // NOT "no upcoming sessions". A failed read knows nothing
                  // about this client's schedule, and telling them to book a
                  // call they may already have booked is the F-15 collapse.
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                    decoration: BoxDecoration(
                      color: _C.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: _C.outlineVar.withValues(alpha: 0.3)),
                    ),
                    child: Column(children: [
                      const Icon(Icons.cloud_off_rounded, color: Color(0xFFFFB4AB), size: 32),
                      const SizedBox(height: 10),
                      const Text(checkinSessionsFailure,
                        style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 14,
                          fontWeight: FontWeight.w600)),
                      const SizedBox(height: 12),
                      Semantics(
                        button: true,
                        child: GestureDetector(
                          onTap: _loadCalls,
                          behavior: HitTestBehavior.opaque,
                          child: Container(
                            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 18),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.05),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.white.withValues(alpha: 0.12))),
                            // The package's own label, 16 declarations.
                            child: const Text('Try again',
                              style: TextStyle(color: _C.onSurface, fontSize: 13,
                                fontWeight: FontWeight.w700)),
                          ),
                        ),
                      ),
                    ]),
                  )
                else if (_signedOut)
                  const Text("You're signed out — sign in again to see your sessions.",
                    style: TextStyle(color: _C.onSurfaceVar, fontSize: 13))
                else if (_appointments.isEmpty)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
                    decoration: BoxDecoration(
                      color: _C.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: _C.outlineVar.withValues(alpha: 0.3)),
                    ),
                    child: Column(children: [
                      Icon(Icons.event_available_rounded, color: _C.outline, size: 40),
                      const SizedBox(height: 12),
                      const Text('No upcoming sessions',
                        style: TextStyle(color: _C.onSurface, fontSize: 16,
                          fontWeight: FontWeight.w600)),
                      const SizedBox(height: 6),
                      const Text('Book a call with your coach to get started.',
                        style: TextStyle(color: _C.onSurfaceVar, fontSize: 13),
                        textAlign: TextAlign.center),
                    ]),
                  )
                else
                  ..._appointments.map((a) => Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _ApptCard(appt: a),
                  )),
              ],
            ),
          ),

          // Premium FAB
          Positioned(
            bottom: 110, right: 16,
            child: _PremiumFab(onTap: () {}),
          ),
        ],
      ),
    );
  }
}

class _NavBtn extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  const _NavBtn({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 40, height: 40,
        decoration: BoxDecoration(
          color: _C.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _C.outlineVar.withValues(alpha: 0.3)),
        ),
        child: Icon(icon, color: _C.onSurface, size: 20),
      ),
    );
  }
}

IconData _apptIcon(String type) => switch (type) {
  'WEEKLY CHECK-IN'  => Icons.check_circle_outline_rounded,
  'STRATEGY CALL'    => Icons.insights_rounded,
  'NUTRITION'        => Icons.restaurant_rounded,
  _                  => Icons.video_call_rounded,
};

class _ApptCard extends StatelessWidget {
  final _Appt appt;
  const _ApptCard({required this.appt});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x0DFFFFFF)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 72, height: 72,
            decoration: BoxDecoration(
              color: appt.typeColor.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: appt.typeColor.withValues(alpha: 0.3)),
            ),
            alignment: Alignment.center,
            child: Icon(_apptIcon(appt.type), color: appt.typeColor, size: 32),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(appt.type,
                  style: TextStyle(color: appt.typeColor, fontSize: 10,
                    fontWeight: FontWeight.w700, letterSpacing: 1.5)),
                const SizedBox(height: 4),
                Text(appt.title,
                  style: const TextStyle(color: _C.onSurface, fontSize: 17,
                    fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Row(children: [
                  const Icon(Icons.schedule_outlined, color: _C.onSurfaceVar, size: 14),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text('${appt.time} • ${appt.duration}',
                      style: const TextStyle(color: _C.onSurfaceVar, fontSize: 13)),
                  ),
                ]),
                const SizedBox(height: 8),
                // J9 · 320 dp / large text: the pill goes under the coach's
                // name when both do not fit on one line (a Row overflowed).
                // M17 · UX-25: a SpreadWrap, so the pill is at the right edge
                // (a bare Wrap here was only as wide as its items).
                SpreadWrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    Text('with ${appt.coach}',
                      style: const TextStyle(color: _C.onSurfaceVar,
                        fontSize: 13, fontStyle: FontStyle.italic)),
                    appt.isPending
                        ? const Text('PENDING',
                            style: TextStyle(color: _C.outline, fontSize: 11,
                              fontWeight: FontWeight.w600, letterSpacing: 1.5))
                        : GestureDetector(
                            onTap: () {},
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16, vertical: 7),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(999),
                                color: appt.action == 'JOIN'
                                    ? _C.inversePrimary : Colors.transparent,
                                border: appt.action == 'JOIN'
                                    ? null
                                    : Border.all(color: _C.outlineVar),
                              ),
                              child: Text(appt.action,
                                style: TextStyle(
                                  color: appt.action == 'JOIN'
                                      ? Colors.white : _C.onSurface,
                                  fontSize: 11, fontWeight: FontWeight.w700,
                                  letterSpacing: 1.5)),
                            ),
                          ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PremiumFab extends StatefulWidget {
  final VoidCallback onTap;
  const _PremiumFab({required this.onTap});

  @override
  State<_PremiumFab> createState() => _PremiumFabState();
}

class _PremiumFabState extends State<_PremiumFab>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _pulseAnim;
  late final Animation<double> _glowAnim;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 1600))
      ..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 1.0, end: 1.12)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));
    _glowAnim = Tween<double>(begin: 0.3, end: 0.7)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));
  }

  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (_, __) => Transform.scale(
          scale: _pulseAnim.value,
          child: Container(
            width: 52, height: 52,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(
                colors: [_C.inversePrimary, _C.primaryContainer],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              boxShadow: [
                BoxShadow(
                  color: _C.inversePrimary.withValues(alpha: _glowAnim.value),
                  blurRadius: 24, spreadRadius: 2),
                BoxShadow(
                  color: _C.primary.withValues(alpha: _glowAnim.value * 0.4),
                  blurRadius: 40, spreadRadius: 4),
              ],
            ),
            child: const Icon(Icons.add, color: Colors.white, size: 26),
          ),
        ),
      ),
    );
  }
}
