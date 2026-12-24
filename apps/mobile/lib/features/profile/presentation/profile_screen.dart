import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'dart:math' as math;
import '../../../core/utils/finite_number.dart';
import '../../../core/utils/web_logout.dart';
import '../../auth/domain/auth_provider.dart';
import '../../../core/identity/account_scope.dart'
    show refreshForAccount, signOutFailedText, signOutOfDevice, signedInUid;
import '../../../core/observability/app_failure.dart';
import '../../coach/data/coach_relationship_service.dart';
import '../../dashboard/domain/still_reading.dart' show OpenedByAccount;
import '../../coach/domain/coach_provider.dart';
import '../../coaching_mode/domain/coaching_mode_provider.dart';
import '../../payments/data/payment_service.dart' show definitelyRefused;
import '../../payments/domain/payment_provider.dart' show OwnedRead;
import '../../payments/domain/entitlements.dart' show clientPlanProvider;
import '../../payments/presentation/checkout_launcher.dart'
    show recordOutcomeNotShown;
import '../../payments/presentation/paywall_gate.dart' show confirmedRoleRead;
import '../../payments/presentation/upgrade_screen.dart'
    show PlanChipState, reportPlanReadFailure;
import '../domain/connected_apps.dart';
import 'widgets/profile_load_failed_notice.dart';

class _C {
  static const bg                  = Color(0xFF0A0A0B);
  static const surfaceContainer    = Color(0xFF201F20);
  static const surfaceContainerHigh= Color(0xFF2A2A2B);
  static const surfaceContainerMax = Color(0xFF353436);
  static const glassCard           = Color(0x99201F20);
  static const primary             = Color(0xFFDDB7FF);
  static const inversePrimary      = Color(0xFF842BD2);
  static const onSurface           = Color(0xFFE5E2E3);
  static const onSurfaceVar        = Color(0xFFCDC3D0);
  static const outline             = Color(0xFF968E99);
  static const outlineVar          = Color(0xFF4B444F);
  static const tertiary            = Color(0xFF6FFBBE);
  static const secondary           = Color(0xFFADC6FF);
  static const error               = Color(0xFFFFB4AB);
}

/// Opens Connected Apps and, back from it, reads the row's count again.
///
/// M18 · CH-3: `connectedAppsCountProvider` is kept alive and watches only
/// the signed-in member, and nothing re-read it after a connect or
/// disconnect there: the count stayed as it was until the app restarted.
Future<void> _openConnectedApps(BuildContext context, WidgetRef ref) async {
  await context.push('/integrations');
  if (context.mounted) ref.invalidate(connectedAppsCountProvider);
}

class ProfileScreen extends ConsumerWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final profileAsync = ref.watch(currentUserProfileProvider);
    final currentUser  = ref.watch(currentUserProvider);
    // P0-FL-16: no profile READ yet (first load, or it failed) is not "no
    // profile". A refresh that fails after a successful read keeps showing the
    // last real profile (Riverpod keeps the previous value on the error).
    //
    // P0-FL-45b: …but only a profile read for the member signed in NOW.
    // Riverpod also keeps the PREVIOUS member's value through a re-read, so
    // after a sign-out/sign-in this screen drew A's name, email, weights and
    // 'Coach'/'Member' chip for B while B's read was in flight or had failed.
    // `confirmedRoleRead` is non-null exactly when the held value is this
    // member's row (or a confirmed "no row").
    if (confirmedRoleRead(profileAsync, currentUser) == null) {
      return _ProfileUnavailable(
        error: profileAsync.hasError ? profileAsync.error : null,
        busy: profileAsync.isLoading,
      );
    }
    final profile      = profileAsync.value;

    final firstName = profile?['first_name'] as String?
        ?? currentUser?.userMetadata?['first_name'] as String?
        ?? currentUser?.email?.split('@').first
        ?? '';
    final lastName  = profile?['last_name'] as String? ?? '';
    final displayName = '$firstName $lastName'.trim().isEmpty ? 'Member' : '$firstName $lastName'.trim();
    final email = profile?['email'] as String? ?? currentUser?.email ?? '';
    // P0-FL-45b: no role on record is not "client" — the chip says nothing
    // rather than "Member" (a false statement for a coach). The client
    // sections stay as they were for "no role".
    final role = profile?['role'] as String?
        ?? currentUser?.userMetadata?['role'] as String?;
    final isCoach     = role == 'coach';
    final avatarUrl   = profile?['avatar_url']      as String?;
    // Real effective plan (Coach-Guided / AI / Self / Free) — not the raw
    // column — drawn by PlanChipState: "…" while unread and "—" + Try again
    // when the read failed, never "Free" for a plan it could not read (P0-FL-17).
    reportPlanReadFailure(ref, 'ProfileScreen.clientPlan');
    final unitPref    = profile?['unit_preference'] as String? ?? 'imperial';
    // M18 AW-5: as read ('…' / '—' unknown), never Self Guided by default.
    final coachingModeRead = ref.watch(coachingModeNotifierProvider);
    final coachingMode = ref.watch(knownCoachingModeProvider);

    // Real fitness data
    // M23 · M22-N1: numeric columns; a NaN/±Infinity (sent as a string) threw
    // and the profile never drew. Read as missing, shown as "—".
    final weightKg =
        finiteNumberOrNull(profile?['weight_kg'], 'user_profiles.weight_kg');
    final goalKg = finiteNumberOrNull(
        profile?['weight_goal_kg'], 'user_profiles.weight_goal_kg');
    final heightCm =
        finiteNumberOrNull(profile?['height_cm'], 'user_profiles.height_cm');
    final trainingDays = (profile?['training_days_per_week'] as num?)?.toInt() ?? 0;
    final fitnessGoal  = profile?['fitness_goal']     as String?;
    final activityLevel= profile?['activity_level']   as String?;

    // Weight progress % toward goal
    double weightProgress = 0;
    if (weightKg != null && goalKg != null && weightKg > 0 && goalKg > 0) {
      weightProgress = (weightKg / goalKg).clamp(0.0, 1.0);
    }

    String _fmt(double? kg) {
      if (kg == null) return '—';
      return '${kg.toStringAsFixed(1)} kg';
    }
    String _fmtHeight(double? cm) {
      if (cm == null) return '—';
      return '${cm.toStringAsFixed(0)} cm';
    }
    String _goalLabel(String? g) {
      if (g == null) return 'Not set';
      return g.replaceAll('_', ' ').split(' ')
          .map((w) => w.isEmpty ? '' : '${w[0].toUpperCase()}${w.substring(1)}')
          .join(' ');
    }

    final top    = MediaQuery.of(context).padding.top;
    final bottom = MediaQuery.of(context).padding.bottom;

    return Scaffold(
      backgroundColor: _C.bg,
      body: Column(children: [
        // ── Top Bar ──
        Container(
          padding: EdgeInsets.only(left: 20, right: 12, top: top),
          decoration: BoxDecoration(
            color: _C.glassCard,
            border: const Border(bottom: BorderSide(color: Color(0x1A4B444F)))),
          child: SizedBox(height: 56, child: Row(children: [
            // UX-60: one line, scaled down only when it does not fit, as
            // Settings' title is (P0-FL-45b, UX F2) — it wrapped past the
            // 56 dp bar at 2x–3x. Unchanged at normal sizes.
            const Expanded(child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text('PROFILE',
                maxLines: 1,
                style: TextStyle(color: _C.primary, fontSize: 18,
                  fontWeight: FontWeight.w800, letterSpacing: 2)))),
            IconButton(
              // J12 · named, as the failed-read copy of this header already is.
              tooltip: 'Settings',
              icon: const Icon(Icons.settings_outlined, color: _C.primary, size: 22),
              onPressed: () => context.push('/settings')),
          ]))),

        Expanded(child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(20, 20, 20, bottom + 120),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [

            // ── Profile Header ──
            Center(
              child: Column(
                children: [
                  // Avatar with gradient ring
                  Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Container(
                        width: 112, height: 112,
                        padding: const EdgeInsets.all(3),
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: LinearGradient(
                            colors: [_C.primary, _C.inversePrimary, _C.primary],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          boxShadow: [BoxShadow(color: Color(0x4DDDB7FF), blurRadius: 20)],
                        ),
                        child: Container(
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: _C.bg,
                          ),
                          padding: const EdgeInsets.all(3),
                          child: ClipOval(
                            child: avatarUrl != null
                              ? Image.network(avatarUrl, fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) => Container(
                                    color: _C.surfaceContainer,
                                    child: const Icon(Icons.person, color: _C.primary, size: 40)))
                              : Container(
                                  color: _C.surfaceContainer,
                                  child: const Icon(Icons.person, color: _C.primary, size: 40))),
                        ),
                      ),
                      Positioned(
                        bottom: -2, right: -2,
                        child: Container(
                          width: 32, height: 32,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: _C.primary,
                            boxShadow: [BoxShadow(color: Color(0x4DDDB7FF), blurRadius: 10)],
                          ),
                          child: const Icon(Icons.verified, color: Color(0xFF490080), size: 18),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Text(displayName,
                    style: const TextStyle(
                      color: _C.onSurface,
                      fontSize: 32,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -1,
                    )),
                  const SizedBox(height: 8),
                  Text(email,
                    style: const TextStyle(color: _C.outline, fontSize: 13)),
                  const SizedBox(height: 8),
                  // P0-FL-45b (UX): a Wrap, not a Row — three chips at 2x
                  // text on a 320dp phone overflowed.
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      if (role != null)
                        _Chip(label: isCoach ? 'Coach' : 'Member', color: _C.primary),
                      if (fitnessGoal != null)
                        _Chip(label: _goalLabel(fitnessGoal), color: _C.tertiary),
                      _Chip(label: coachingModeLabel(coachingModeRead), color: _C.secondary),
                    ],
                  ),
                  const SizedBox(height: 12),
                  // M18 · 5.2: a button to a screen reader, as it looks.
                  MergeSemantics(child: Semantics(button: true, child: GestureDetector(
                    onTap: () => context.push('/personal-info'),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                      decoration: BoxDecoration(
                        color: _C.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: _C.outlineVar)),
                      child: const Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.edit_outlined, color: _C.onSurfaceVar, size: 14),
                        SizedBox(width: 6),
                        Flexible(child: Text('Edit Profile',
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _C.onSurfaceVar, fontSize: 13,
                            fontWeight: FontWeight.w500))),
                      ]))))),
                ],
              ),
            ),
            const SizedBox(height: 28),

            // ── Stats Grid + Fitness Goals + My Coach (client-only) ──
            if (!isCoach) ...[
            Row(
              children: [
                Expanded(child: _StatCard(value: _fmtHeight(heightCm), label: 'HEIGHT')),
                const SizedBox(width: 12),
                Expanded(child: _StatCard(value: _fmt(weightKg), label: 'CURRENT\nWEIGHT')),
                const SizedBox(width: 12),
                Expanded(child: _StatCard(value: _fmt(goalKg), label: 'GOAL\nWEIGHT')),
              ],
            ),
            const SizedBox(height: 28),

            // ── Fitness Goals ──
            const _SectionLabel(label: 'FITNESS GOALS'),
            const SizedBox(height: 12),

            // Weight goal - full width
            _GlassCard(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Expanded: at 2x text "82.5 kg / 78.0 kg" is wider than
                  // the card on a 320dp phone; it wraps instead of overflowing.
                  Expanded(child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('WEIGHT GOAL',
                        style: TextStyle(color: _C.tertiary, fontSize: 10,
                          fontWeight: FontWeight.w600, letterSpacing: 1.5)),
                      const SizedBox(height: 6),
                      RichText(
                        // UX-60: a bare RichText is not text-scaled; this one is, as
                        // the text around it is.
                        textScaler: MediaQuery.textScalerOf(context),
                        text: TextSpan(children: [
                          TextSpan(text: _fmt(weightKg),
                            style: const TextStyle(color: _C.onSurface, fontSize: 20,
                              fontWeight: FontWeight.w700)),
                          TextSpan(text: ' / ${_fmt(goalKg)}',
                            style: const TextStyle(color: _C.onSurfaceVar, fontSize: 14)),
                        ]),
                      ),
                    ],
                  )),
                  const SizedBox(width: 12),
                        // UX-60: above 1.3x the figure no longer fits inside its
                        // 56 dp ring (it ran out of it): it goes under the ring,
                        // as Insights' score does (UX-27).
                        Builder(builder: (context) {
                          final inside =
                              MediaQuery.textScalerOf(context).scale(10) <= 13;
                          final figure = Text(
                              '${(weightProgress * 100).toStringAsFixed(0)}%',
                              style: const TextStyle(
                                  color: _C.onSurface,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w700));
                          final ring = SizedBox(
                            width: 56,
                            height: 56,
                            child: Stack(
                              alignment: Alignment.center,
                              children: [
                                CustomPaint(
                                  size: const Size(56, 56),
                                  painter: _MiniRingPainter(
                                      progress: weightProgress,
                                      color: _C.tertiary),
                                ),
                                if (inside) figure,
                              ],
                            ),
                          );
                          return inside
                              ? ring
                              : Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                      ring,
                                      const SizedBox(height: 6),
                                      figure,
                                    ]);
                        }),
                ],
              ),
            ),
            const SizedBox(height: 12),

            Row(
              children: [
                // Weekly training target
                Expanded(
                  child: _GlassCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('WEEKLY TARGET',
                          style: TextStyle(color: _C.primary, fontSize: 9,
                            fontWeight: FontWeight.w600, letterSpacing: 1.5)),
                        const SizedBox(height: 8),
                        RichText(
                          // UX-60: a bare RichText is not text-scaled; this one is, as
                          // the text around it is.
                          textScaler: MediaQuery.textScalerOf(context),
                          text: TextSpan(children: [
                            TextSpan(text: '$trainingDays',
                              style: const TextStyle(color: _C.onSurface, fontSize: 20,
                                fontWeight: FontWeight.w800)),
                            const TextSpan(text: ' days / wk',
                              style: TextStyle(color: _C.onSurfaceVar, fontSize: 12)),
                          ]),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: List.generate(7, (i) => Expanded(
                            child: Container(
                              height: 4,
                              margin: EdgeInsets.only(right: i < 6 ? 3 : 0),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(2),
                                color: i < trainingDays ? _C.primary : _C.surfaceContainerMax,
                              ),
                            ),
                          )),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                // Activity level
                Expanded(
                  child: _GlassCard(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('ACTIVITY LEVEL',
                          style: TextStyle(color: _C.secondary, fontSize: 9,
                            fontWeight: FontWeight.w600, letterSpacing: 1.5)),
                        const SizedBox(height: 8),
                        Text(
                          activityLevel != null
                            ? activityLevel.replaceAll('_', ' ').split(' ')
                                .map((w) => w.isEmpty ? '' : '${w[0].toUpperCase()}${w.substring(1)}')
                                .join(' ')
                            : 'Not set',
                          style: const TextStyle(color: _C.secondary, fontSize: 16,
                            fontWeight: FontWeight.w800),
                        ),
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(2),
                          child: LinearProgressIndicator(
                            value: activityLevel == null ? 0
                              : activityLevel.contains('sedentary') ? 0.2
                              : activityLevel.contains('light') ? 0.4
                              : activityLevel.contains('moderate') ? 0.6
                              : activityLevel.contains('very') ? 0.85
                              : 1.0,
                            backgroundColor: _C.surfaceContainerMax,
                            valueColor: const AlwaysStoppedAnimation<Color>(_C.secondary),
                            minHeight: 4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 28),

            // ── My Coach (only in Coach-Guided mode; self/AI have no coach) ──
            if (coachingMode == CoachingMode.coachGuided) ...[
              MyCoachSection(onCoachCancelled: () {
                ref.invalidate(assignedCoachProvider);
                ref.invalidate(clientRelationshipProvider);
              }),
              const SizedBox(height: 28),
            ],
            ],

            // ── Account Settings ──
            const _SectionLabel(label: 'ACCOUNT SETTINGS'),
            const SizedBox(height: 12),
            _GlassCard(
              padding: EdgeInsets.zero,
              child: Column(children: [
                // FIT-029's wording. "Personal Info" was an abbreviation the
                // locked screen writes out in full.
                _ProfileRow(
                  icon: Icons.person_outline,
                  label: 'Personal information',
                  hasBorder: true,
                  onTap: () => context.push('/personal-info'),
                ),
                // FIT-029's "You" list declares `Goals` and `Connected apps`
                // between `Personal information` and the plan row. Neither was
                // on the screen.
                //
                // `/goals` is REGISTERED and nothing in the app navigated to
                // it — the third orphaned route this cycle has found by asking
                // what a declared control opens, after `/activity` and
                // `/meal-plan`. This row is its door.
                _ProfileRow(
                  icon: Icons.flag_outlined,
                  label: 'Goals',
                  hasBorder: true,
                  onTap: () => context.push('/goals'),
                ),
                // The count is live, from the same `user_integrations` rows
                // the integrations screen reads, so the row and the screen
                // behind it cannot disagree. No badge when nothing is
                // connected, while it loads, or if the read fails — see
                // `connectedAppsBadge`.
                Consumer(builder: (context, ref, _) {
                  final badge =
                      connectedAppsBadge(ref.watch(connectedAppsCountProvider));
                  return _ProfileRow(
                    icon: Icons.watch_outlined,
                    label: 'Connected apps',
                    hasBorder: true,
                    trailing: badge == null
                        ? null
                        : Text(badge,
                            style: const TextStyle(
                                color: _C.onSurfaceVar,
                                fontSize: 13,
                                fontWeight: FontWeight.w600)),
                    onTap: () => _openConnectedApps(context, ref),
                  );
                }),
                _ProfileRow(
                  icon: Icons.notifications_outlined,
                  label: 'Notifications',
                  hasBorder: true,
                  onTap: () => context.push('/notification-preferences'),
                ),
                if (!isCoach) _ProfileRow(
                  icon: Icons.card_membership_outlined,
                  label: 'Subscription',
                  hasBorder: true,
                  trailing: PlanChipState(chip: (text) => Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: _C.tertiary.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: _C.tertiary.withValues(alpha: 0.3)),
                    ),
                    child: Text(text,
                      style: const TextStyle(color: _C.tertiary, fontSize: 10,
                        fontWeight: FontWeight.w700)),
                  )),
                  onTap: () => context.push('/subscription'),
                ),
                _ProfileRow(
                  icon: Icons.settings_outlined,
                  label: 'Settings',
                  hasBorder: false,
                  onTap: () => context.go('/settings'),
                ),
              ]),
            ),
            const SizedBox(height: 28),

            // ── App Preferences ──
            const _SectionLabel(label: 'APP PREFERENCES'),
            const SizedBox(height: 12),
            _GlassCard(
              padding: EdgeInsets.zero,
              child: Column(children: [
                _ProfileRow(
                  icon: Icons.straighten_outlined,
                  label: 'Units',
                  iconColor: _C.secondary,
                  trailing: Text(unitPref.toUpperCase(),
                    style: const TextStyle(color: _C.onSurfaceVar, fontSize: 11,
                      fontWeight: FontWeight.w600, letterSpacing: 1)),
                  hasBorder: true,
                  onTap: () => context.go('/settings'),
                ),
                _ProfileRow(
                  icon: Icons.dark_mode_outlined,
                  label: 'Dark Mode',
                  iconColor: _C.secondary,
                  trailing: Container(
                    width: 44, height: 24,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      color: _C.primary,
                    ),
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 3),
                    child: Container(
                      width: 18, height: 18,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle, color: Colors.white),
                    ),
                  ),
                  hasBorder: true,
                  onTap: () => context.go('/settings'),
                ),
                // FIT-029 calls this "Connected apps". It draws a count beside
                // it ("Connected apps 2") — that number is NOT added, because
                // nothing in this app knows how many integrations a client has
                // connected. A badge reading 2 for everyone would be a
                // fabricated fact on their own profile.
                _ProfileRow(
                  icon: Icons.integration_instructions_outlined,
                  label: 'Connected apps',
                  iconColor: _C.secondary,
                  hasBorder: true,
                  onTap: () => _openConnectedApps(context, ref),
                ),
                // FIT-029 declares "Cycle & wellbeing" on this screen. It is a
                // second entry point to a screen every client can already reach
                // from Home — the tile there is shown to everyone; only its
                // subtitle changes — so no new exposure is introduced.
                _ProfileRow(
                  icon: Icons.favorite_outline,
                  label: 'Cycle & wellbeing',
                  iconColor: _C.secondary,
                  hasBorder: false,
                  onTap: () => context.push('/womens-health'),
                ),
              ]),
            ),
            const SizedBox(height: 28),

            // ── Coach Dashboard (coaches only) ──
            if (isCoach) ...[
              GestureDetector(
                onTap: () => context.go('/coach-dashboard'),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    color: const Color(0xFFA855F7).withValues(alpha: 0.08),
                    border: Border.all(color: const Color(0xFFA855F7).withValues(alpha: 0.3))),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.dashboard_outlined, color: Color(0xFFDDB7FF), size: 20),
                      SizedBox(width: 8),
                      Flexible(child: Text("Coach Dashboard",
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: Color(0xFFDDB7FF), fontSize: 15,
                          fontWeight: FontWeight.w600))),
                    ]))),
            ],
            const SizedBox(height: 12),
            // ── Sign Out ──
            const _SignOutButton(),
          ],
        ),
      )),
    ]));
  }
}

// ── Sub-widgets ───────────────────────────────────────────────────────────────

/// Profile while the member's profile has not been read (P0-FL-16).
///
/// Before, a failed read arrived as `null` and the screen rendered "Member",
/// the email from the session, "client", imperial units and 0 training days —
/// defaults dressed as the member's own data. Now a failure says so with Try
/// again, and a first load shows a spinner instead of those placeholders.
/// Settings and Sign Out stay reachable: neither depends on the profile.
class _ProfileUnavailable extends ConsumerWidget {
  const _ProfileUnavailable({required this.error, required this.busy});

  /// null while the first read is still in flight.
  final Object? error;
  final bool busy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final top = MediaQuery.of(context).padding.top;
    final bottom = MediaQuery.of(context).padding.bottom;
    return Scaffold(
      backgroundColor: _C.bg,
      body: Column(children: [
        Container(
          padding: EdgeInsets.only(left: 20, right: 12, top: top),
          decoration: const BoxDecoration(
            color: _C.glassCard,
            border: Border(bottom: BorderSide(color: Color(0x1A4B444F)))),
          child: SizedBox(height: 56, child: Row(children: [
            // UX-60: one line, scaled down only when it does not fit, as
            // Settings' title is (P0-FL-45b, UX F2) — it wrapped past the
            // 56 dp bar at 2x–3x. Unchanged at normal sizes.
            const Expanded(child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text('PROFILE',
                maxLines: 1,
                style: TextStyle(color: _C.primary, fontSize: 18,
                  fontWeight: FontWeight.w800, letterSpacing: 2)))),
            IconButton(
              icon: const Icon(Icons.settings_outlined, color: _C.primary, size: 22),
              tooltip: 'Settings',
              onPressed: () => context.push('/settings')),
          ]))),
        Expanded(child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 20, 20, bottom + 120),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (error == null)
              Semantics(
                liveRegion: true,
                label: 'Loading your profile',
                child: const Center(child: Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: CircularProgressIndicator(color: _C.primary, strokeWidth: 2))))
            else
              ProfileLoadFailedNotice(
                error: error!,
                busy: busy,
                onRetry: () => ref.invalidate(currentUserProfileProvider),
              ),
            const SizedBox(height: 28),
            const _SignOutButton(),
          ]),
        )),
      ]),
    );
  }
}

class _SignOutButton extends ConsumerWidget {
  const _SignOutButton();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return GestureDetector(
      onTap: () async {
        // Captured before any await: signing out changes the profile read,
        // which can swap this button for the one in the other Profile state,
        // and the go('/login') must still happen.
        final router = GoRouter.maybeOf(context);
        final messenger = ScaffoldMessenger.maybeOf(context);
        final owner = signedInUid();
        final confirmed = await showDialog<bool>(
          context: context,
          useRootNavigator: true,
          builder: (dialogCtx) => AlertDialog(
            backgroundColor: const Color(0xFF1E1E20),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Text("Sign Out?",
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
            content: const Text("Are you sure you want to sign out?",
              style: TextStyle(color: Colors.white70)),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogCtx, rootNavigator: true).pop(false),
                child: const Text("Cancel", style: TextStyle(color: Colors.white54))),
              TextButton(
                onPressed: () => Navigator.of(dialogCtx, rootNavigator: true).pop(true),
                child: const Text("Sign Out", style: TextStyle(color: Color(0xFFFFB4AB)))),
            ]));
        if (confirmed == true && context.mounted) {
          if (signedInUid() != owner) {
            // Not the account that asked.
            reportError('ProfileScreen.signOut',
                StateError('sign out: the signed-in account changed'));
            return;
          }
          // The service, not authNotifierProvider: signing out ends this
          // account's provider container (AccountScope) before the server
          // answers, and the notifier would set state on a disposed one.
          final error = await signOutOfDevice(
              'ProfileScreen.signOut', ref.read(authServiceProvider).signOut);
          if (error != null) {
            if (messenger?.mounted ?? false) {
              messenger!.showSnackBar(
                  SnackBar(content: Text(signOutFailedText(error))));
            }
          } else if (kIsWeb) {
            reloadForLogout();
          } else if (router?.configuration.navigatorKey.currentState != null) {
            // Still the router on screen (no AccountScope above).
            router?.go('/login');
          }
        }
      },
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(vertical: 16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          color: _C.error.withValues(alpha: 0.05),
          border: Border.all(color: _C.error.withValues(alpha: 0.15)),
        ),
        child: const Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.logout, color: _C.error, size: 20),
            SizedBox(width: 8),
            Flexible(child: Text('Sign Out',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: _C.error, fontSize: 15,
                fontWeight: FontWeight.w600))),
          ],
        ),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String label;
  const _SectionLabel({required this.label});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(label,
        style: const TextStyle(color: _C.onSurfaceVar, fontSize: 10,
          fontWeight: FontWeight.w700, letterSpacing: 2.0)),
    );
  }
}

class _Chip extends StatelessWidget {
  final String label;
  final Color color;
  const _Chip({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(label,
        style: TextStyle(color: color, fontSize: 11,
          fontWeight: FontWeight.w600, letterSpacing: 0.5)),
    );
  }
}

class _StatCard extends StatelessWidget {
  final String value;
  final String label;
  const _StatCard({required this.value, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 8),
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x0DFFFFFF)),
      ),
      child: Column(
        children: [
          Text(value,
            style: const TextStyle(color: _C.primary, fontSize: 22,
              fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          Text(label,
            textAlign: TextAlign.center,
            style: const TextStyle(color: _C.onSurfaceVar, fontSize: 9,
              fontWeight: FontWeight.w600, letterSpacing: 1, height: 1.4)),
        ],
      ),
    );
  }
}

class _GlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;
  const _GlassCard({required this.child, this.padding});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: padding ?? const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x0DFFFFFF)),
      ),
      child: child,
    );
  }
}

class _ProfileRow extends StatelessWidget {
  final IconData? icon;
  final Color? iconColor;
  final String label;
  final Widget? trailing;
  final bool hasBorder;
  final VoidCallback onTap;

  const _ProfileRow({
    this.icon,
    this.iconColor,
    required this.label,
    this.trailing,
    required this.hasBorder,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        decoration: BoxDecoration(
          border: hasBorder
              ? const Border(bottom: BorderSide(color: Color(0x1A4B444F)))
              : null,
        ),
        child: Row(
          children: [
            if (icon != null) ...[
              Container(
                width: 40, height: 40,
                decoration: BoxDecoration(
                  color: _C.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: iconColor ?? _C.primary, size: 20),
              ),
              const SizedBox(width: 14),
            ],
            Expanded(
              child: Text(label,
                style: const TextStyle(color: _C.onSurface, fontSize: 15,
                  fontWeight: FontWeight.w500)),
            ),
            if (trailing != null) _BoundedTrailing(child: trailing!)
            else const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
          ],
        ),
      ),
    );
  }
}

/// A row's trailing value (a plan chip, "METRIC", a badge) at large text:
/// at most 45% of the row, scaled down rather than overflowing the row
/// (P0-FL-45b · 2x text on a 320dp phone). At normal sizes it is unchanged.
class _BoundedTrailing extends StatelessWidget {
  const _BoundedTrailing({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.45),
        child: FittedBox(
            fit: BoxFit.scaleDown, alignment: Alignment.centerRight, child: child),
      );
}

class _MiniRingPainter extends CustomPainter {
  final double progress;
  final Color color;
  const _MiniRingPainter({required this.progress, required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 4;
    canvas.drawCircle(center, radius, Paint()
      ..color = const Color(0xFF353436)
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2, 2 * math.pi * progress, false,
      Paint()
        ..color = color
        ..strokeWidth = 4
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round,
    );
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ── My Coach Section ──────────────────────────────────────────────────────────
/// What the "MY COACH" section should render, derived from the read's state.
///
/// F-15 · `/profile` told a paying client they had **no coach**, and to go
/// complete onboarding, whenever `assignedCoachProvider` failed. The section
/// read `coachAsync.valueOrNull`, so a failure and "you have no coach" arrived
/// as the same `null`. That is the FIT-028 falsehood in a second place: not a
/// blank where data should be, but a specific false statement about the
/// client's relationship, with an instruction attached to it.
enum CoachSectionState {
  loading,

  /// The read failed. The screen knows nothing about this client's coach, so
  /// it says nothing — the section is not rendered at all.
  ///
  /// **Hidden rather than reworded** because any wording would be new product
  /// copy, and the string already sitting there is the false one. A full error
  /// state with a retry is OD-8, like the other seven collapses. Saying nothing
  /// is not ideal; saying something untrue is worse.
  unavailable,

  /// Genuinely no coach — this is a real answer and keeps its existing card.
  none,

  assigned,
}

/// Matches on the STATE, never on the value.
///
/// Two reasons, and both are the defect restated. Reading `.valueOrNull` is
/// exactly how a failure became "no coach" in the first place — an error's null
/// and an empty result's null are the same null. And `.valueOrNull` is the read
/// EC-G8 ratchets, so reintroducing one here to fix an error→empty collapse
/// would have been self-defeating; the baseline is unchanged at 134.
CoachSectionState coachSectionFor(AsyncValue<Map<String, dynamic>?> coach) =>
    switch (coach) {
      AsyncError() => CoachSectionState.unavailable,
      AsyncData(:final value) => value == null
          ? CoachSectionState.none
          : CoachSectionState.assigned,
      _ => CoachSectionState.loading,
    };

/// P0-RM-1 (C14-62b-03) · the same decision for [ownedAssignedCoachProvider],
/// which holds only the coach read for the member signed in now. A failure of
/// this member's read is still `unavailable` (the section is hidden, as F-15
/// decided) — and stays so while it is read again, as an AsyncError being
/// re-read did. This member's coach stays drawn through a re-read (no
/// flicker). Nothing else is an answer: another member's coach, or a read not
/// yet answered for this member, is `loading`, never `none`.
CoachSectionState coachSectionForOwned(OwnedRead<Map<String, dynamic>?> coach) {
  if (coach.error != null) return CoachSectionState.unavailable;
  if (!coach.hasValue) return CoachSectionState.loading;
  return coach.value == null ? CoachSectionState.none : CoachSectionState.assigned;
}

/// Public so the F-15 branch can be mounted in a widget test — the decision
/// function below is testable on its own, but the WIRING (that `unavailable`
/// actually hides the section) is only assertable against the real tree.
class MyCoachSection extends ConsumerStatefulWidget {
  final VoidCallback onCoachCancelled;
  const MyCoachSection({super.key, required this.onCoachCancelled});

  @override
  ConsumerState<MyCoachSection> createState() => _MyCoachSectionState();
}

class _MyCoachSectionState extends ConsumerState<MyCoachSection> {
  /// J12 · the coaching being ended (member and coach). Its Cancel Coach is not
  /// live from the sheet until the end has answered: it used to be, and a
  /// second confirmation sent a second end, which said "No active coaching"
  /// after the first had worked.
  String? _ending;

  Future<void> _cancelOnce(BuildContext context, WidgetRef ref, String coachId) async {
    if (_ending != null) return;
    final key = '${signedInUid()}|$coachId';
    setState(() => _ending = key);
    try {
      await _showCancelDialog(context, ref, coachId);
    } finally {
      if (mounted && _ending == key) {
        setState(() => _ending = null);
      } else if (_ending == key) {
        _ending = null;
      }
    }
  }

  static const _cancelReasons = [
    'Not a good fit',
    'Achieved my goals',
    'Financial reasons',
    'Taking a break from training',
    'Found another coach',
  ];

  Future<void> _showCancelDialog(BuildContext context, WidgetRef ref, String coachId) async {
    // Captured before any await, so the outcome can be reported afterwards.
    final messenger = ScaffoldMessenger.maybeOf(context);
    // The client whose coach this is, for as long as the sheet is open.
    final owner = signedInUid();
    void accountChanged() => reportError('MyCoachSection.cancelCoach',
        StateError('end coaching: the signed-in account changed'));
    // #162 · captured before any await, for the plan refresh below.
    final container = ProviderScope.containerOf(context, listen: false);
    String? selectedReason;
    final customCtrl = TextEditingController();

    final confirmed = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      // P0-FL-62b: the sheet is [owner]'s, and goes when they do.
      // J12 · the sheet sits above the keyboard (it was under it: the reason
      // field and both buttons were covered while typing), and scrolls when
      // what is left of the screen is shorter than it.
      builder: (_) => OpenedByAccount(owner: owner, child: StatefulBuilder(builder: (ctx, set) => SingleChildScrollView(
       padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
       child: Container(
        padding: EdgeInsets.fromLTRB(20, 0, 20, MediaQuery.of(ctx).padding.bottom + 20),
        decoration: const BoxDecoration(
          color: Color(0xFF1C1B1C),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(margin: const EdgeInsets.symmetric(vertical: 14),
            width: 40, height: 4,
            decoration: BoxDecoration(color: const Color(0xFF4B444F),
              borderRadius: BorderRadius.circular(2))),
          const Text('Cancel Your Coach',
            style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          const Text('We\'re sorry to see you go. Mind telling us why?',
            textAlign: TextAlign.center,
            style: TextStyle(color: Color(0xFF968E99), fontSize: 13)),
          const SizedBox(height: 20),
          // M26 · W4 · EA-I4-08: says it is a button, and whether it is chosen (one
          // of several); its name stays the drawn text.
          ..._cancelReasons.map((r) => MergeSemantics(child: Semantics(button: true, selected: selectedReason == r, inMutuallyExclusiveGroup: true, child: GestureDetector(
            onTap: () => set(() => selectedReason = selectedReason == r ? null : r),
            child: Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
              decoration: BoxDecoration(
                color: selectedReason == r
                  ? const Color(0xFFDDB7FF).withValues(alpha: 0.1)
                  : const Color(0xFF201F20),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: selectedReason == r
                  ? const Color(0xFFDDB7FF).withValues(alpha: 0.4)
                  : Colors.transparent)),
              child: Row(children: [
                Expanded(child: Text(r,
                  style: TextStyle(
                    color: selectedReason == r
                      ? const Color(0xFFDDB7FF) : Colors.white,
                    fontSize: 14, fontWeight: FontWeight.w500))),
                if (selectedReason == r)
                  const Icon(Icons.check_circle, color: Color(0xFFDDB7FF), size: 18),
              ])))))),
          TextField(
            controller: customCtrl,
            style: const TextStyle(color: Colors.white, fontSize: 14),
            maxLines: 2,
            decoration: InputDecoration(
              hintText: 'Or share your own reason (optional)...',
              hintStyle: const TextStyle(color: Color(0xFF4B444F), fontSize: 13),
              filled: true,
              fillColor: const Color(0xFF201F20),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none),
              contentPadding: const EdgeInsets.all(14)),
          ),
          const SizedBox(height: 20),
          Row(children: [
            Expanded(
              child: GestureDetector(
                onTap: () => Navigator.pop(ctx, false),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: BoxDecoration(
                    color: const Color(0xFF201F20),
                    borderRadius: BorderRadius.circular(999)),
                  alignment: Alignment.center,
                  child: const Text('Keep Coach',
                    style: TextStyle(color: Colors.white, fontSize: 15,
                      fontWeight: FontWeight.w600))))),
            const SizedBox(width: 12),
            Expanded(
              child: GestureDetector(
                onTap: () => Navigator.pop(ctx, true),
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFB4AB).withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: const Color(0xFFFFB4AB).withValues(alpha: 0.4))),
                  alignment: Alignment.center,
                  child: const Text('Cancel Coach',
                    style: TextStyle(color: Color(0xFFFFB4AB), fontSize: 15,
                      fontWeight: FontWeight.w700))))),
          ]),
          const SizedBox(height: 8),
          const Text('You can choose a new coach anytime from your profile.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Color(0xFF4B444F), fontSize: 11)),
        ]),
      )))));

    if (confirmed == true && owner != null && signedInUid() != owner) {
      accountChanged();
    } else if (confirmed == true && owner != null) {
      // The coach on the card, not the newest relationship: a client may hold
      // several, and a later request to another coach is newer than this one.
      //
      // Through the one end-coaching policy (owner decision 2). This screen
      // used to end only the relationship, leaving a paid coaching subscription
      // billing; now a paid subscription is cancelled at the end of the paid
      // period (coaching lasts until then) and an unpaid relationship ends now.
      String? message;
      // Recorded by the service when it stops for the account (P0-FL-62b).
      var recorded = false;
      // P0-RM-1 (C15-63b-03): something of it went out (it returned, or it
      // stopped after a step had been sent). Its outcome, dropped because the
      // account changed, is then recorded once as not shown.
      var sent = false;
      // M26 · FIXR5 · R4A-1: the end failed and is not known to have left
      // things as they were.
      var unconfirmed = false;
      var wrote = false;
      try {
        // P0-FL-62b: every step for [owner], never for whoever is signed in
        // when a step runs.
        final end = await CoachRelationshipService().cancelCoach(
          coachId,
          selectedReason,
          customCtrl.text.trim().isEmpty ? null : customCtrl.text.trim(),
          expectedUid: owner,
          onWrite: () => wrote = true,
        );
        message = end.describe();
        // #162 · an active relationship is also a plan: `client_plan()`
        // answers coach_guided for one. Coaching that ended must not stay
        // unlocked (Messages, Bookings, Action Items) on the cached plan --
        // re-read it, and the coach list. A scheduled end re-reads the same
        // answer. M25 · FIX5: re-read for [owner] only, in their generation's
        // container now (A -> B -> A: not this one, disposed).
        refreshForAccount(container, owner, (c) {
          c.invalidate(clientPlanProvider);
          c.invalidate(myCoachesProvider);
        });
        sent = true;
      } on AccountChangedError catch (e) {
        recorded = true;
        sent = e.sent;
      } catch (e) {
        reportError('MyCoachSection.cancelCoach', e);
        // cancelCoach's StateError says what happened ("No active coaching
        // with this coach", "You are signed out"); say it, as the marketplace
        // does. Anything else is the generic failure. Never an
        // AccountChangedError's text (P0-RM-1: [refusalToSay] fails closed).
        // M26 · FIXR5 · R4A-1: as Manage Subscription's Stop, with its two
        // sentences. "Nothing was changed" only for a definite refusal, or
        // (FIXR6) when nothing that ends anything was sent: otherwise the
        // reply may be all that was lost.
        final refused = !wrote || definitelyRefused(e);
        unconfirmed = e is! StateError && !refused;
        message = refusalToSay(
            e,
            refused
                ? 'Could not end coaching. Nothing was changed. Try again.'
                : "Couldn't confirm that coaching ended — check your coaches "
                    'before trying again.');
      }
      if (signedInUid() != owner) {
        if (sent) {
          recordOutcomeNotShown('MyCoachSection.cancelCoach', 'end coaching');
        } else if (!recorded) {
          accountChanged();
        }
      } else {
        // M26 · FOLLOW3 · REVIEW_FOLLOW1 F2: not through a messenger that went
        // with its tree (A -> B -> A).
        if (message != null && messenger != null && messenger.mounted) {
          messenger.showSnackBar(SnackBar(content: Text(message)));
        }
        // M26 · FOLLOW3 · F2: the coach Profile and Home name is read again in
        // [owner]'s generation NOW. [widget.onCoachCancelled] reads through
        // the ref of a page that may be gone: it threw, and the ended coach
        // stayed. With the card gone, or the outcome unknown (R4A-1), the plan
        // and coach list too: the end may have been stored though its answer
        // was lost.
        refreshForAccount(container, owner, (c) {
          c.invalidate(assignedCoachProvider);
          c.invalidate(clientRelationshipProvider);
          if (!mounted || unconfirmed) {
            c.invalidate(clientPlanProvider);
            c.invalidate(myCoachesProvider);
          }
        });
        if (mounted) widget.onCoachCancelled();
      }
    }
    customCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // P0-RM-1: only the coach read for the member signed in now is drawn — its
    // name, avatar and Cancel. It read `assignedCoachProvider.valueOrNull`,
    // which held the last member's coach through the next one's read.
    final coachRead  = ref.watch(ownedAssignedCoachProvider);
    final section    = coachSectionForOwned(coachRead);
    final coach      = section == CoachSectionState.assigned ? coachRead.value : null;

    // F-15: a failed read must not become "No coach assigned yet".
    if (section == CoachSectionState.unavailable) return const SizedBox.shrink();

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const _SectionLabel(label: 'MY COACH'),
      const SizedBox(height: 12),
      if (section == CoachSectionState.loading)
        const Center(child: CircularProgressIndicator(color: _C.primary, strokeWidth: 2))
      else if (coach == null)
        _GlassCard(
          child: Column(children: [
            const Icon(Icons.person_search_outlined, color: _C.outline, size: 36),
            const SizedBox(height: 8),
            const Text('No coach assigned yet',
              style: TextStyle(color: _C.onSurface, fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            const Text('Complete onboarding to choose your coach.',
              textAlign: TextAlign.center,
              style: TextStyle(color: _C.outline, fontSize: 12)),
          ]))
      else
        Container(
          decoration: BoxDecoration(
            color: _C.glassCard,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0x0DFFFFFF))),
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(children: [
                Container(
                  width: 56, height: 56,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: _C.primary.withValues(alpha: 0.3), width: 1.5)),
                  child: ClipOval(
                    child: coach['avatar_url'] != null
                      ? Image.network(coach['avatar_url'] as String, fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => Container(
                            color: _C.surfaceContainer,
                            child: const Icon(Icons.person, color: _C.primary, size: 28)))
                      : Container(
                          color: _C.surfaceContainer,
                          child: const Icon(Icons.person, color: _C.primary, size: 28)))),
                const SizedBox(width: 14),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Coach ${('${coach['first_name'] ?? ''} ${coach['last_name'] ?? ''}').trim()}',
                    style: const TextStyle(color: _C.onSurface, fontSize: 16,
                      fontWeight: FontWeight.w700)),
                  const SizedBox(height: 2),
                  Text(coach['coach_title'] as String? ?? 'Personal Health Coach',
                    style: const TextStyle(color: _C.primary, fontSize: 12,
                      fontWeight: FontWeight.w500)),
                ])),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: _C.tertiary.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: _C.tertiary.withValues(alpha: 0.3))),
                  child: const Text('ACTIVE',
                    style: TextStyle(color: _C.tertiary, fontSize: 9,
                      fontWeight: FontWeight.w700, letterSpacing: 1))),
              ])),
            const Divider(color: Color(0x1A4B444F), height: 1),
            GestureDetector(
              onTap: _ending != null
                  ? null
                  : () => _cancelOnce(context, ref, coach['id'] as String),
              child: Opacity(
                opacity: _ending != null ? 0.4 : 1,
                child: const Padding(
                  padding: EdgeInsets.symmetric(vertical: 14),
                  child: Text('Cancel Coach',
                    style: TextStyle(color: _C.error, fontSize: 14,
                      fontWeight: FontWeight.w600))))),
          ])),
    ]);
  }
}
