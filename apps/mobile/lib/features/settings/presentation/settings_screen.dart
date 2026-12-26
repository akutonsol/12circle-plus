
import 'dart:async' show StreamSubscription, Timer;
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;

import '../../../core/router/app_router.dart' show kQaToolingEnabled;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/identity/account_scope.dart'
    show
        isMixedSession,
        refreshForAccount,
        signOutFailedText,
        signOutOfDevice,
        signedInUid;
import '../../../core/config/app_build.dart' show kAppBuild;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/utils/web_logout.dart';
import '../../auth/domain/auth_provider.dart';
import '../../coaching_mode/domain/coaching_mode_provider.dart';
import '../../coach/domain/coach_provider.dart';
import '../../coach/data/coach_relationship_service.dart';
import '../../dashboard/domain/still_reading.dart' show boundTo;
import '../../payments/domain/entitlements.dart' show clientPlanProvider;
import '../../payments/presentation/checkout_launcher.dart'
    show recordOutcomeNotShown;
import '../../payments/presentation/paywall_gate.dart' show confirmedRoleRead;
import '../../payments/presentation/upgrade_screen.dart'
    show PlanChipState, reportPlanReadFailure;
import '../../profile/presentation/widgets/profile_load_failed_notice.dart';

class _C {
  static const bg                  = Color(0xFF0A0A0B);
  static const surfaceContainer    = Color(0xFF201F20);
  static const glassCard           = Color(0x99201F20);
  static const primary             = Color(0xFFDDB7FF);
  static const primaryContainer    = Color(0xFFB76DFF);
  static const deepPurple          = Color(0xFF842BD2);
  static const onSurface           = Color(0xFFE5E2E3);
  static const onSurfaceVar        = Color(0xFFCDC3D0);
  static const onSurfaceMuted      = Color(0xFFCFC2D6);
  static const error               = Color(0xFFFFB4AB);
}

/// Shown when the unit preference could not be stored and the toggle reverts.
const kUnitSaveOfflineMessage =
    "Couldn't save your unit preference — check your connection and try again.";
const kUnitSaveFailedMessage =
    "Couldn't save your unit preference — try again in a moment. "
    'If it keeps happening, contact support.';
const kUnitSaveSignedOutMessage =
    "Couldn't save your unit preference — you're signed out. Sign in and try "
    'again.';
/// P0-FL-45b · the unit on screen was read for another account than the one
/// signed in now: nothing is stored over a unit this member never saw.
const kUnitSaveOtherAccountMessage =
    "Couldn't save your unit preference — you've switched accounts. Check the "
    'unit shown and try again.';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool _soundEffects = true;
  String _selectedUnit = 'KG';
  bool _unitLoaded = false;

  /// P0-FL-45b · the member whose stored unit [_selectedUnit] shows. When a
  /// different member is signed in, the toggle forgets it and locks until
  /// THEIR read lands — the previous member's unit is never shown as theirs.
  String? _unitLoadedFor;

  /// Takes the stored unit from a SUCCESSFUL profile read, once (P0-FL-16).
  ///
  /// This ran in didChangeDependencies, which Riverpod does not re-run: a
  /// profile still loading at the first frame was never applied, and a failed
  /// read (it used to arrive as `null`) left "KG" selected as if stored. Both
  /// left the toggle live over a guess. It now runs on every build until the
  /// read lands; until then the toggle shows no unit and is locked.
  void _syncUnit(AsyncValue<Map<String, dynamic>?> profileAsync, User? user) {
    if (_unitLoaded && _unitLoadedFor != user?.id) {
      // P0-FL-45b: another member is signed in now.
      _unitLoaded = false;
      _unitLoadedFor = null;
      _selectedUnit = 'KG';
      _unitReread = false;
    }
    // M32 · LA-1 (M27R B4-F4 class): a save whose answer was lost was
    // reverted and the profile read again; the unit that read returns is the
    // one stored, and is shown — for this member only, and never over a save
    // started since (which clears [_unitReread]). Not while the read is out:
    // a refresh keeps the previous row as AsyncData with `isLoading` set.
    if (_unitReread &&
        !_unitSaving &&
        _unitLoaded &&
        user != null &&
        _unitLoadedFor == user.id &&
        !profileAsync.isLoading &&
        profileAsync is AsyncData<Map<String, dynamic>?>) {
      final row = profileAsync.value;
      if (row != null && row['id'] == user.id) {
        final pref = row['unit_preference'] as String? ?? 'imperial';
        _selectedUnit = pref == 'metric' ? 'KG' : 'LB';
        _unitReread = false;
      }
    }
    if (_unitLoaded || profileAsync is! AsyncData<Map<String, dynamic>?>) {
      return;
    }
    final profile = profileAsync.value;
    // No profile row: unchanged — "KG" shows and the toggle is live.
    if (profile == null) return;
    // Only this member's row (P0-FL-45b).
    if (user == null || profile['id'] != user.id) return;
    final pref = profile['unit_preference'] as String? ?? 'imperial';
    _selectedUnit = pref == 'metric' ? 'KG' : 'LB';
    _unitLoaded = true;
    _unitLoadedFor = user.id;
  }

  /// CORR-2. Returns whether the preference was actually stored.
  ///
  /// This was `Future<void>` with `if (uid == null) return;` and a bare
  /// `catch (_) {}`, called unawaited after an optimistic `setState`. The
  /// toggle moved, nothing persisted, and nothing said so — the member's unit
  /// preference silently reverted on the next load.
  ///
  /// `_saveToggle` in `notification_preferences_screen` and
  /// `WeeklyCheckinService.submitWeeklyCheckin` already report failure; this
  /// matches them rather than inventing a convention.
  ///
  /// P0-FL-9: the update did not ask for the row back, so an update RLS
  /// filtered to 0 rows also returned true and the toggle "persisted" over an
  /// unchanged row. It now selects `id` and treats an empty result as failure.
  /// On failure [_unitSaveWasOffline] says whether it was the connection, so
  /// the caller can pick the wording (the bool shape is held by the CORR-2
  /// guard in correction_rights_guard_test). Signed out is not a server
  /// failure either: [_unitSaveSignedOut] picks the signed-out wording, as
  /// Home's Rate Your Coach does.
  Future<bool> _persistUnit(String unit) async {
    _unitSaveWasOffline = false;
    _unitSaveSignedOut = false;
    _unitSaveOtherAccount = false;
    _unitReread = false;
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == null) {
      _unitSaveSignedOut = true;
      return false;
    }
    // P0-FL-45b: the unit shown was read for THIS session's member. The
    // session can belong to B while the screen still shows A's unit (the app's
    // member catches up a frame later); the write is filtered by the session.
    // (A member with no profile row never loaded a unit: unchanged.)
    if (_unitLoaded && _unitLoadedFor != uid) {
      reportError('settings.persistUnit',
          StateError('unit toggle was read for another member'));
      _unitSaveOtherAccount = true;
      return false;
    }
    // M25 · I4A-03 (M19 SA-7 (b), as the coaching-mode sheet below): taken
    // before the wait. [ref] is this screen's; refreshing the profile through
    // it after leaving Settings threw, a stored unit was recorded as a failed
    // save, and the app stayed in the old unit.
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      final rows = await Supabase.instance.client.from('user_profiles').update({
        'unit_preference': unit == 'KG' ? 'metric' : 'imperial',
      }).eq('id', uid).select('id');
      if (rows.isEmpty) {
        reportError('settings.persistUnit',
            StateError('unit_preference update changed 0 rows'));
        return false;
      }
    } catch (e, st) {
      reportError('settings.persistUnit', e, st);
      _unitSaveWasOffline = isNetworkFailure(e);
      // M32 · LA-1 (M27R B4-F4 class): an answer that was lost may hide a
      // stored unit: the profile is read again for the member who saved, as
      // after a save, so the app's unit (`memberPrefersMetricProvider`) and
      // the toggle ([_syncUnit]) show what the server holds. The toggle still
      // reverts now and the same words are said; a refusal the server
      // answered reads nothing.
      if (_unitSaveWasOffline) {
        _unitReread = true;
        refreshForAccount(container, uid,
            (c) => c.invalidate(currentUserProfileProvider));
      }
      return false;
    }
    // Stored: the profile is read again for the member who saved, open
    // screen or not. An account change disposes this container and its
    // tree: nothing of theirs is refreshed then. M25 · FIX5: back as the
    // same member (A -> B -> A), their generation's container now.
    refreshForAccount(container, uid,
        (c) => c.invalidate(currentUserProfileProvider));
    return true;
  }

  /// Set by a failed [_persistUnit]: true only for a network failure.
  bool _unitSaveWasOffline = false;

  /// Set by a failed [_persistUnit]: true when there was no signed-in user.
  bool _unitSaveSignedOut = false;

  /// Set by a refused [_persistUnit]: the unit shown was another member's.
  bool _unitSaveOtherAccount = false;

  /// M32 · LA-1: set when a save's answer was lost and the profile is being
  /// read again; the next read of this member's row sets the toggle
  /// ([_syncUnit]). Cleared by that, by a new save, or by another member.
  bool _unitReread = false;

  /// True while a unit save is in flight. Taps are ignored meanwhile: two
  /// overlapping saves each captured their own "previous", so a late failure
  /// of the first reverted over the second and showed a unit never stored.
  bool _unitSaving = false;

  @override
  Widget build(BuildContext context) {
    final profileAsync = ref.watch(currentUserProfileProvider);
    final user = ref.watch(currentUserProvider);
    _syncUnit(profileAsync, user);
    // Has any read of the profile succeeded (a row, or "no row")? A refresh
    // keeps the earlier answer: Riverpod carries the previous value through a
    // reload and through a failed reload.
    //
    // P0-FL-45b: it also carries the PREVIOUS member's value through the new
    // member's read, so "known" means read for the member signed in NOW — not
    // A's name, email and coach/client rows drawn for B.
    final profileKnown = confirmedRoleRead(profileAsync, user) != null;
    // The unit is unknown until a read has succeeded. A refresh that FAILS
    // after a successful read does not lock it: the earlier answer still
    // stands. (Locking on `is! AsyncData` locked the toggle silently after an
    // earlier "no row" answer — no notice, because the notice only shows when
    // there is nothing earlier.)
    final unitLocked  = !_unitLoaded && !profileKnown;
    // A failed read with nothing earlier to show: say so instead of "Member",
    // and do not guess the role (the client-only rows are left out).
    final profileError =
        profileAsync.hasError && !profileKnown ? profileAsync.error : null;
    // The first read still in flight: the same rows are held back (it is not
    // yet known who this is, so "Member" and the client-only rows would be a
    // guess — wrong for a coach), with a neutral loading row instead (UX-F3).
    final profilePending = !profileKnown && profileError == null;
    final profile     = profileKnown ? profileAsync.value : null;
    final isCoach     = (profile?['role'] as String?) == 'coach';
    final firstName   = profile?['first_name'] as String? ?? '';
    final lastName    = profile?['last_name']  as String? ?? '';
    final displayName = '$firstName $lastName'.trim().isEmpty
        ? 'Member' : '$firstName $lastName'.trim();
    final email       = profile?['email']      as String?
        ?? Supabase.instance.client.auth.currentUser?.email ?? '';
    final avatarUrl   = profile?['avatar_url'] as String?;
    // Subscription = the client's effective plan (Free/Self-Guided/AI-Guided/
    // Coach-Guided), not the legacy membership_tier column (which read "basic").
    // Drawn by PlanChipState: "…" while unread, "—" + Try again when the read
    // failed — never "Free" for a plan it could not read (P0-FL-17).
    reportPlanReadFailure(ref, 'SettingsScreen.clientPlan');
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light.copyWith(
      statusBarColor: Colors.transparent,
    ));

    final top    = MediaQuery.of(context).padding.top;
    final bottom = MediaQuery.of(context).padding.bottom;

    return Scaffold(
      backgroundColor: _C.bg,
      body: Column(
        children: [

          // ── App Bar ──
          Container(
            padding: EdgeInsets.only(left: 8, right: 20, top: top, bottom: 0),
            decoration: BoxDecoration(
              color: _C.glassCard,
              border: const Border(
                bottom: BorderSide(color: Color(0x1A4B444F), width: 1),
              ),
            ),
            child: SizedBox(
              height: 56,
              child: Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.arrow_back_ios_new, color: _C.primary, size: 20),
                    tooltip: 'Back',
                    onPressed: () => context.go('/profile'),
                  ),
                  const Expanded(
                    child: Center(
                      // One line, scaled down rather than wrapped past the
                      // 56px bar or cut to "SETT…" at 2x text on a 320dp phone
                      // (P0-FL-45b, UX F2). Unchanged at normal sizes.
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('SETTINGS',
                          maxLines: 1,
                          style: TextStyle(
                            color: _C.primary,
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 2,
                          )),
                      ),
                    ),
                  ),
                  const SizedBox(width: 40),
                ],
              ),
            ),
          ),

          // ── Scrollable content ──
          Expanded(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(20, 24, 20, bottom + 100),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [

                  // ── Account ──
                  _SectionLabel(label: 'Account'),
                  const SizedBox(height: 10),
                  if (profileError != null) ...[
                    ProfileLoadFailedNotice(
                      error: profileError,
                      busy: profileAsync.isLoading,
                      detail: "Your units can't be changed until it loads.",
                      onRetry: () => ref.invalidate(currentUserProfileProvider),
                    ),
                    const SizedBox(height: 10),
                  ],
                  _GlassSection(children: [
                    if (profilePending) Semantics(
                      liveRegion: true,
                      label: 'Loading your account',
                      child: ExcludeSemantics(child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                        decoration: const BoxDecoration(
                          border: Border(bottom: BorderSide(color: Color(0x1A4B444F), width: 1))),
                        child: const Row(children: [
                          SizedBox(width: 18, height: 18,
                            child: CircularProgressIndicator(color: _C.primary, strokeWidth: 2)),
                          SizedBox(width: 14),
                          Expanded(child: Text('Loading your account…',
                            style: TextStyle(color: _C.onSurfaceMuted, fontSize: 14))),
                        ]),
                      )),
                    ),
                    // Profile row — not drawn as "Member" over a failed or
                    // pending read.
                    if (profileKnown) _SettingsRow(
                      leading: Container(
                        width: 48, height: 48,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: _C.primary.withValues(alpha: 0.2))),
                        child: ClipOval(child: avatarUrl != null
                          ? Image.network(avatarUrl, fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                color: _C.surfaceContainer,
                                child: const Icon(Icons.person, color: _C.primary, size: 24)))
                          : Container(
                              color: _C.surfaceContainer,
                              child: const Icon(Icons.person, color: _C.primary, size: 24))),
                      ),
                      title: displayName,
                      subtitle: email,
                      trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                      hasBorder: true,
                      onTap: () => context.push('/personal-info'),
                    ),

                    // Subscription (client membership only)
                    if (!isCoach && profileKnown) _SettingsRow(
                      icon: Icons.workspace_premium_outlined,
                      iconColor: _C.primary,
                      title: 'Subscription',
                      trailing: PlanChipState(chip: (text) => Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: _C.primaryContainer.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: _C.primaryContainer.withValues(alpha: 0.4))),
                        child: Text(text,
                          style: const TextStyle(color: _C.primaryContainer,
                            fontSize: 9, fontWeight: FontWeight.w700, letterSpacing: 1.5)),
                      )),
                      hasBorder: true,
                      onTap: () => context.push('/subscription'),
                    ),

                    // Connected Apps
                    _SettingsRow(
                      icon: Icons.hub_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Connected Apps',
                      trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                      hasBorder: true,
                      onTap: () => context.push('/integrations'),
                    ),

                    // Coaching Mode (client preference only)
                    if (!isCoach && profileKnown) _CoachingModeRow(),
                  ]),
                  const SizedBox(height: 28),

                  // ── Training & Performance ──
                  _SectionLabel(label: 'Training & Performance'),
                  const SizedBox(height: 10),
                  _GlassSection(children: [
                    // Default Units
                    _SettingsRow(
                      icon: Icons.monitor_weight_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Default Units',
                      trailing: Container(
                        padding: const EdgeInsets.all(4),
                        decoration: BoxDecoration(
                          color: _C.surfaceContainer,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          // The lock is announced, not only drawn in a muted
                          // colour (UX-F5): each unit is a button that is
                          // disabled until the stored unit is known.
                          children: ['KG', 'LB'].map((u) => Semantics(
                            button: true,
                            enabled: !unitLocked,
                            selected: !unitLocked && _selectedUnit == u,
                            child: GestureDetector(
                            onTap: unitLocked ? null : () async {
                              // Optimistic, but REVERTED on failure: an
                              // un-reverted toggle shows a preference that was
                              // never stored. One save at a time (U4).
                              // Nothing to change from until the stored unit
                              // is known (P0-FL-16).
                              if (_unitSaving || unitLocked) return;
                              _unitSaving = true;
                              final previous = _selectedUnit;
                              setState(() => _selectedUnit = u);
                              final ok = await _persistUnit(u);
                              _unitSaving = false;
                              if (!ok && context.mounted) {
                                setState(() => _selectedUnit = previous);
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text(_unitSaveSignedOut
                                      ? kUnitSaveSignedOutMessage
                                      : _unitSaveOtherAccount
                                          ? kUnitSaveOtherAccountMessage
                                          : _unitSaveWasOffline
                                              ? kUnitSaveOfflineMessage
                                              : kUnitSaveFailedMessage)),
                                );
                              }
                            },
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                              decoration: BoxDecoration(
                                color: !unitLocked && _selectedUnit == u
                                    ? _C.primary.withValues(alpha: 0.2)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(u,
                                style: TextStyle(
                                  color: !unitLocked && _selectedUnit == u
                                      ? _C.primary
                                      : _C.onSurfaceMuted,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1,
                                )),
                            ),
                          ))).toList(),
                        ),
                      ),
                      hasBorder: true,
                    ),

                    // Heart Rate Zones
                    _SettingsRow(
                      icon: Icons.monitor_heart_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Heart Rate Zones',
                      trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                      hasBorder: true,
                      onTap: () => _showHrZonesSheet(context),
                    ),

                    // Activity Notifications
                    _SettingsRow(
                      icon: Icons.notifications_active_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Notification Preferences',
                      trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                      hasBorder: false,
                      onTap: () => context.push('/notification-preferences'),
                    ),
                  ]),
                  const SizedBox(height: 28),

                  // ── App Preferences ──
                  _SectionLabel(label: 'App Preferences'),
                  const SizedBox(height: 10),
                  _GlassSection(children: [
                    // Dark Mode
                    _SettingsRow(
                      icon: Icons.dark_mode_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Dark Mode',
                      trailing: const Text('ACTIVE',
                        style: TextStyle(
                          color: _C.primary,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.5,
                        )),
                      hasBorder: true,
                    ),

                    // Sound Effects
                    _SettingsRow(
                      icon: Icons.volume_up_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Sound Effects',
                      trailing: _PurpleToggle(
                        label: 'Sound Effects',
                        value: _soundEffects,
                        onChanged: (v) => setState(() => _soundEffects = v),
                      ),
                      hasBorder: true,
                    ),

                    // Language
                    _SettingsRow(
                      icon: Icons.language_outlined,
                      iconColor: _C.onSurfaceVar,
                      title: 'Language',
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: const [
                          Text('English (US)',
                            style: TextStyle(color: _C.onSurfaceMuted, fontSize: 14)),
                          SizedBox(width: 4),
                          Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                        ],
                      ),
                      hasBorder: false,
                    ),
                  ]),
                  const SizedBox(height: 28),

                  // ── Legal & Support ──
                  _SectionLabel(label: 'Legal & Support'),
                  const SizedBox(height: 10),
                  // FIT-030's wording. Three of these differ from what shipped
                  // only in spelling or case — "Help centre", "Privacy policy",
                  // "Sign out" against "Help Center", "Privacy Policy",
                  // "Logout" — and the locked screen wins. The package is
                  // consistently UK English (it also prices in £), and the app
                  // shipped US spellings; see OD-18, which is the same
                  // divergence with money attached.
                  _GlassSection(children: [
                    // FIT-030 declares "Change password". It routes to the
                    // reset flow this app already has — `/forgot-password`
                    // sends the email that `reset_password_screen.dart`
                    // completes. No new auth path is introduced.
                    _SettingsRow(
                      title: 'Change password',
                      trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                      hasBorder: true,
                      onTap: () => context.push('/forgot-password'),
                    ),
                    _SettingsRow(
                      title: 'Help centre',
                      trailing: const Icon(Icons.open_in_new, color: _C.onSurfaceVar, size: 18),
                      hasBorder: true,
                      onTap: () => context.push('/help-center'),
                    ),
                    _SettingsRow(
                      title: 'Privacy policy',
                      trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                      hasBorder: true,
                      onTap: () => context.push('/privacy-policy'),
                    ),
                    _SettingsRow(
                      title: 'Sign out',
                      titleColor: _C.error,
                      trailing: const Icon(Icons.logout, color: _C.error, size: 20),
                      hasBorder: false,
                      onTap: () => _showLogoutDialog(context),
                    ),
                  ]),
                  // Developer tools — debug/profile builds only. Gated on the
                  // same flag as the route itself (REL-3), so the affordance and
                  // the destination can never disagree about who may see it.
                  if (kQaToolingEnabled) ...[
                    const SizedBox(height: 12),
                    _GlassSection(children: [
                      _SettingsRow(
                        title: '🧪 QA Center',
                        trailing: const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
                        hasBorder: false,
                        onTap: () => context.push('/qa-center'),
                      ),
                    ]),
                  ],
                  const SizedBox(height: 24),

                  // Version
                  // M18 · SA-6: the build number is kAppBuild (the pubspec +N
                  // the 236 build gate reads), not a literal 001.
                  Center(
                    child: Text('12 CIRCLE FITNESS v1.0.0 (BUILD ${kAppBuild.toString().padLeft(3, '0')})',
                      style: const TextStyle(
                        color: _C.onSurfaceMuted,
                        fontSize: 9,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 1.0,
                      )),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  void _showHrZonesSheet(BuildContext context) {
    final bottom = MediaQuery.of(context).padding.bottom;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => Container(
        padding: EdgeInsets.fromLTRB(20, 0, 20, bottom + 24),
        decoration: const BoxDecoration(
          color: Color(0xFF1C1B1C),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            margin: const EdgeInsets.only(top: 12, bottom: 20),
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: _C.onSurfaceVar.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2))),
          Row(children: [
            const Icon(Icons.monitor_heart_outlined, color: _C.primary, size: 22),
            const SizedBox(width: 10),
            const Text('Heart Rate Zones',
              style: TextStyle(color: _C.onSurface, fontSize: 20, fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 6),
          const Text('Train smarter by staying in the right zone for your goal.',
            style: TextStyle(color: _C.onSurfaceVar, fontSize: 13, height: 1.4)),
          const SizedBox(height: 20),
          ...[
            ('Zone 1', '50–60% Max HR', 'Warm-up / Recovery', const Color(0xFF6FFBBE)),
            ('Zone 2', '60–70% Max HR', 'Fat-burning / Base fitness', const Color(0xFF60A5FA)),
            ('Zone 3', '70–80% Max HR', 'Aerobic / Cardio endurance', _C.primary),
            ('Zone 4', '80–90% Max HR', 'Anaerobic / High intensity', const Color(0xFFFFD580)),
            ('Zone 5', '90–100% Max HR', 'Max effort / Sprint intervals', const Color(0xFFFF6B6B)),
          ].map((z) => Container(
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: z.$4.withValues(alpha: 0.06),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: z.$4.withValues(alpha: 0.2))),
            child: Row(children: [
              Container(width: 4, height: 36,
                decoration: BoxDecoration(
                  color: z.$4, borderRadius: BorderRadius.circular(2))),
              const SizedBox(width: 12),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(z.$1, style: TextStyle(color: z.$4, fontSize: 12,
                  fontWeight: FontWeight.w700, letterSpacing: 0.5)),
                Text(z.$3, style: const TextStyle(color: _C.onSurface, fontSize: 14,
                  fontWeight: FontWeight.w500)),
              ])),
              Text(z.$2, style: const TextStyle(color: _C.onSurfaceVar, fontSize: 12)),
            ]))),
          const SizedBox(height: 4),
          const Text('Calculate max HR: 220 − your age',
            style: TextStyle(color: _C.onSurfaceVar, fontSize: 11, fontStyle: FontStyle.italic)),
        ]),
      ),
    );
  }

  Future<void> _showLogoutDialog(BuildContext context) async {
    final owner = signedInUid();
    final confirmed = await showDialog<bool>(
      context: context,
      useRootNavigator: true,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: _C.surfaceContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        // The row says "Sign out"; the dialog confirming it must say the same
        // thing, or the client is asked to confirm an action they did not
        // press.
        title: const Text('Sign out', style: TextStyle(color: _C.onSurface, fontWeight: FontWeight.w700)),
        content: const Text('Are you sure you want to logout?',
          style: TextStyle(color: _C.onSurfaceVar)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx, rootNavigator: true).pop(false),
            child: const Text('Cancel', style: TextStyle(color: _C.onSurfaceVar)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogCtx, rootNavigator: true).pop(true),
            child: const Text('Sign out', style: TextStyle(color: _C.error, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      if (signedInUid() != owner) {
        // Not the account that asked.
        reportError('SettingsScreen.signOut',
            StateError('sign out: the signed-in account changed'));
        return;
      }
      // The service, not authNotifierProvider: signing out ends this account's
      // provider container (AccountScope) before the server answers, and the
      // notifier would set state on a disposed one.
      final error = await signOutOfDevice(
          'SettingsScreen.signOut', ref.read(authServiceProvider).signOut);
      if (error != null) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(signOutFailedText(error))));
        }
      } else if (kIsWeb) {
        reloadForLogout();
      } else if (context.mounted) {
        context.go('/login');
      }
    }
  }
}

// ── Coaching Mode Row ─────────────────────────────────────────────────────────
class _CoachingModeRow extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // M18 AW-5: the mode as READ. Unknown ('…' while unread, '—' after a
    // failed read) is not Self Guided: the sheet, which marks the current
    // mode, opens only for a known one; after a failure a tap reads it again.
    final read = ref.watch(coachingModeNotifierProvider);
    final mode = ref.watch(knownCoachingModeProvider);
    // P0-FL-59e · whose mode that is: what it is keyed by, bound into the tap.
    final owner = ref.watch(currentUserProvider.select((u) => u?.id));

    final modeColor = switch (mode) {
      CoachingMode.selfGuided  => _C.primary,
      CoachingMode.aiGuided    => const Color(0xFF6FFBBE),
      CoachingMode.coachGuided => const Color(0xFFF8ACFF),
      null                     => _C.onSurfaceVar,
    };

    return _SettingsRow(
      icon: switch (mode) {
        CoachingMode.selfGuided  => Icons.self_improvement_outlined,
        CoachingMode.aiGuided    => Icons.auto_awesome_outlined,
        CoachingMode.coachGuided => Icons.emoji_people_outlined,
        null                     => Icons.tune_outlined,
      },
      iconColor: modeColor,
      title: 'Coaching Mode',
      trailing: GestureDetector(
        onTap: mode != null
            ? () => _showCoachingModeSheet(context, mode, owner)
            : read.hasError
                ? () => ref.invalidate(coachingModeNotifierProvider)
                : null,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: modeColor.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: modeColor.withValues(alpha: 0.3)),
            ),
            child: Text(coachingModeLabel(read),
              style: TextStyle(color: modeColor, fontSize: 11,
                fontWeight: FontWeight.w700, letterSpacing: 0.5)),
          ),
          const SizedBox(width: 6),
          const Icon(Icons.chevron_right, color: _C.onSurfaceVar, size: 20),
        ]),
      ),
      hasBorder: false,
    );
  }

  void _showCoachingModeSheet(
      BuildContext context, CoachingMode current, String? owner) {
    // A row still up from before a switch shows another member's mode.
    if (Supabase.instance.client.auth.currentUser?.id != owner) {
      reportError('CoachingModeRow.identity',
          StateError('coaching mode: the signed-in account changed'));
      return;
    }
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) =>
          _CoachingModeSheet(current: current, owner: owner, page: context),
    );
  }
}

/// M30 · WS-B: the coaching sheet's held failure, its notice timer and its
/// account listener, for tests only (they are process-wide).
@visibleForTesting
({bool held, bool timing, bool listening}) debugCoachingSaveHold() => (
      held: _CoachingModeSheetState._heldFailure != null,
      timing: _CoachingModeSheetState._holdNotice != null,
      listening: _CoachingModeSheetState._holdAccount != null,
    );

class _CoachingModeSheet extends StatefulWidget {
  final CoachingMode current;

  /// The member whose mode [current] is.
  final String? owner;

  /// M27 · B5 · D-08: the Settings page (the row) the sheet was opened from.
  final BuildContext page;
  const _CoachingModeSheet(
      {required this.current, required this.owner, required this.page});
  @override
  State<_CoachingModeSheet> createState() => _CoachingModeSheetState();
}

class _CoachingModeSheetState extends State<_CoachingModeSheet> {
  late CoachingMode _selected;
  bool _saving = false;

  /// P0-FL-59e · the member whose row opened this sheet, not whoever is signed
  /// in when it is first built. The mode picked here (and the coaching it
  /// ends) is theirs; it closes with them.
  late final String? _owner = widget.owner;
  StreamSubscription<AuthState>? _authSub;

  /// The open "End coaching with …" dialog, which names this member's coach.
  BuildContext? _confirmCtx;

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  @override
  void initState() {
    super.initState();
    _selected = widget.current;
    _authSub = Supabase.instance.client.auth.onAuthStateChange.listen((_) {
      if (_signedIn != _owner) _closeForOwner();
    },
        onError: (Object e, StackTrace s) =>
            reportError('CoachingModeSheet.onAuthStateChange', e, s));
  }

  @override
  void dispose() {
    _authSub?.cancel();
    super.dispose();
  }

  /// The sheet (and its dialog) goes with the member who opened it: at once,
  /// and silently, as the one signed in now did not open it.
  void _closeForOwner() {
    for (final ctx in [_confirmCtx, if (mounted) context]) {
      if (ctx == null || !ctx.mounted) continue;
      final route = ModalRoute.of(ctx);
      if (route != null && route.isActive) route.navigator?.removeRoute(route);
    }
    _confirmCtx = null;
  }

  /// False (recorded, sheet closed) once someone else is signed in.
  bool _stillOwner(String what) {
    if (_signedIn == _owner) return true;
    reportError('CoachingModeSheet.identity',
        StateError('$what: the signed-in account changed'));
    _closeForOwner();
    return false;
  }

  /// M18 · coaching-mode double tap: an apply is running. `_saving` (which
  /// takes Apply away) is set only once the coaches are read and the end of
  /// coaching answered, so a second tap meanwhile ran a second apply — two
  /// "End coaching" dialogs, or the mode written twice.
  bool _applying = false;

  /// M26 · FIXR4 · R4A-3: the newest Apply of any sheet. A dismissed sheet
  /// finishes its switch only while no later Apply was tapped.
  static int _latestApply = 0;

  /// M27 · B6 · B5-F1: the newest Apply whose mode save settled for the
  /// member. An older dismissed sheet's failed save is not said once a later
  /// Apply's save has landed, or its own failure was said (which supersedes
  /// it); a later Apply that saved nothing (its coach kept, its sheet gone),
  /// or whose save failed unsaid (M27 · B6b · B6-F1), does not hide it.
  static int _latestSave = 0;

  /// M28 · B6b-F1: the Applies whose mode save is out.
  static final Set<int> _savesOut = {};

  /// M28 · B6b-F1: an older dismissed Apply's failure, not said while a later
  /// save is out (it would be read as that save's, and that save may still
  /// land). Said once if that save fails unsaid; dropped once it lands or its
  /// own failure is said. One at a time: the newest held (the same sentence).
  static ({int apply, String? owner, ScaffoldMessengerState messenger})?
      _heldFailure;

  /// M30 · Workstream B (OD-M28-01 Option 4): said once if a hold lasts.
  /// It claims no failure, and does not count as the held failure said.
  static const _notConfirmed = "Your coaching change hasn't been confirmed yet.";
  static const _noticeAfter = Duration(seconds: 20);

  /// M30 · WS-B: the hold episode's one notice, from the slot going from empty
  /// to held (AQ-5) until it fires or the slot is cleared. A replacement keeps
  /// it: never restarted (AQ-2), never a second one (AQ-1).
  static Timer? _holdNotice;

  /// M30 · WS-B (OD-M28-02, AQ-4): the account changes, the held failure goes:
  /// at the change, not once a later save settles. By the event's uid, as
  /// AccountScope (A -> B -> A can be heard after the second change).
  static StreamSubscription<AuthState>? _holdAccount;

  /// M30 · WS-B: [apply]'s failure held, a newer one in its place, or the
  /// first of a new hold episode (AQ-5).
  static void _hold(
      int apply, String? owner, ScaffoldMessengerState messenger) {
    // Not one of [owner]'s episodes: theirs starts afresh (AQ-4).
    if (_heldFailure != null && _heldFailure!.owner != owner) _clearHeld();
    final opens = _heldFailure == null;
    _heldFailure = (apply: apply, owner: owner, messenger: messenger);
    if (!opens) return; // AQ-1, AQ-2: the same episode, the same timer
    _holdNotice = Timer(_noticeAfter, _sayNotConfirmed);
    _holdAccount = Supabase.instance.client.auth.onAuthStateChange.listen(
      (state) {
        if (isMixedSession(state.session)) return; // nobody's arrival
        if (state.session?.user.id != _heldFailure?.owner) _clearHeld();
      },
      onError: (Object _, StackTrace __) {}, // a failed refresh ends nothing
    );
  }

  /// M30 · WS-B: the hold episode is over (dropped, released or the account
  /// changed): nothing of it is kept, its timer and its listener included.
  static void _clearHeld() {
    _heldFailure = null;
    _holdNotice?.cancel();
    _holdNotice = null;
    _holdAccount?.cancel();
    _holdAccount = null;
  }

  /// M30 · WS-B: the hold lasted. Only to its member, through a messenger
  /// still there; the hold itself stays as it was (AQ-3: nothing follows).
  static void _sayNotConfirmed() {
    _holdNotice = null;
    final held = _heldFailure;
    if (held == null) return;
    if (_signedIn != held.owner || !held.messenger.mounted) return;
    held.messenger
        .showSnackBar(const SnackBar(content: Text(_notConfirmed)));
  }

  Future<void> _apply() async {
    if (_applying) return;
    _applying = true;
    try {
      await _applyOnce();
    } finally {
      _applying = false;
    }
  }

  Future<void> _applyOnce() async {
    // M26 · FIXR5 · R1: this Apply ended coaching (a step of it went out).
    var ended = false;
    // M18 (review N5): what Apply was tapped for. The options can still be
    // tapped while the coaches are read; the mode then written, and the one
    // the member confirms ending coaching for, must be this one.
    final chosen = _selected;
    if (!_stillOwner('coaching mode')) return;
    final apply = ++_latestApply;
    final messenger = ScaffoldMessenger.of(context);
    final page = widget.page;
    // The lists re-read below outlive this sheet, and the page under it.
    final container = ProviderScope.containerOf(context, listen: false);

    // Self/AI-Guided means no coach. If the client is leaving an active-coach
    // state for self/AI, they must end coaching first. (No prompt for a plain
    // self<->AI switch, where there's no coach involved.)
    if (chosen != CoachingMode.coachGuided) {
      // A failed read is not "no coach": switching on it left the client
      // Self/AI-Guided with the coaching still active, never asked to end it.
      final List<Map<String, dynamic>> coaches;
      try {
        coaches = await container.read(myCoachesProvider.future);
      } catch (e) {
        reportError('CoachingModeSheet.apply.coaches', e);
        if (!mounted || !_stillOwner('coaching mode')) return;
        messenger.showSnackBar(const SnackBar(
          content: Text('Could not save coaching mode.')));
        return; // keep the sheet open: nothing has changed
      }
      if (!mounted || !_stillOwner('coaching mode')) return;
      if (coaches.isNotEmpty) {
        // M27 · B5 · D-11: a sheet swiped away is still mounted while it
        // animates out. It does not ask to end the coaching: nothing has
        // changed, as for a sheet already gone. (One under another page is
        // still active, and asks as before.)
        if (!(ModalRoute.of(context)?.isActive ?? false)) return;
        final confirmed = await _confirmEndCoaching(coaches, chosen);
        if (confirmed != true) return; // kept their coach → abort the switch
        if (!mounted || !_stillOwner('end coaching')) return;
        setState(() => _saving = true);
        final svc = CoachRelationshipService();
        // P0-RM-1 (C15-63b-03): a coach of [_owner]'s was ended (or a step of
        // ending one went out). If the account then changes, what came of it is
        // recorded once as not shown, not as a stop before anything was sent.
        var sent = false;
        bool stillOwnerAfterSent([String what = 'end coaching']) {
          if (!sent || _signedIn == _owner) return _stillOwner(what);
          recordOutcomeNotShown('CoachingModeSheet.apply.cancelCoach', 'end coaching');
          _closeForOwner();
          return false;
        }
        try {
          for (final c in coaches) {
            if (!stillOwnerAfterSent()) return;
            final coachId = c['coach_id'] as String?;
            if (coachId != null) {
              // A paid coach is cancelled at the end of the paid period and
              // coaching lasts until then (owner decision 2): say so.
              // P0-FL-62b: every step for [_owner] (an owner nobody knows is
              // nobody), never for whoever is signed in when a step runs.
              final end = await svc.cancelCoach(
                  coachId, 'switched_to_self_serve', null,
                  expectedUid: boundTo(_owner));
              sent = true;
              if (end.scheduled && _signedIn == _owner && messenger.mounted) {
                messenger.showSnackBar(SnackBar(content: Text(end.describe())));
              }
            }
          }
        } catch (e, st) {
          // Coaching did not end, so the mode does not change either.
          // An AccountChangedError the service has recorded; nothing of it is
          // for whoever is signed in now (P0-FL-62b).
          final accountChanged = e is AccountChangedError;
          if (!accountChanged) {
            reportError('CoachingModeSheet.apply.cancelCoach', e, st);
          }
          if (e is AccountChangedError && e.sent) sent = true;
          if (_signedIn != _owner) {
            if (sent) {
              stillOwnerAfterSent();
            } else if (accountChanged) {
              _closeForOwner();
            } else {
              _stillOwner('end coaching');
            }
            return;
          }
          // One of several may have ended: re-read even if the sheet is gone.
          // M25 · FIX5: in [_owner]'s generation now (A -> B -> A).
          refreshForAccount(container, _owner, (c) {
            c.invalidate(myCoachesProvider);
            c.invalidate(assignedCoachProvider);
            c.invalidate(clientRelationshipProvider);
            // DD-F2: an ended relationship is also a plan (client_plan()
            // answers coach_guided for one) -- re-read it here, not only after
            // setMode succeeds, or PaywallGate keeps coaching features
            // unlocked (#162).
            c.invalidate(clientPlanProvider);
          });
          // M27 · B5 · D-08: dismissed while the coaching was being ended:
          // said on Settings while it is still there. (Settings left too:
          // nothing is said, as coaching_mode_row_keeps_its_owner_test pins.)
          if (!mounted) {
            // M27 · B6 · B5-F1: B5's rule kept here. The coaching did not
            // end, so nothing changed; a later Apply decides.
            if (page.mounted && apply == _latestApply) {
              _sayModeNotSaved(messenger, apply);
            }
            return;
          }
          setState(() => _saving = false);
          messenger.showSnackBar(const SnackBar(
            content: Text('Could not save coaching mode.')));
          return;
        }
        // Ended: the coach lists are re-read even if the sheet was swiped away
        // meanwhile (they are the page's, not the sheet's).
        if (!stillOwnerAfterSent('coaching mode')) return;
        ended = sent;
        // M25 · FIX5: in [_owner]'s generation now (A -> B -> A).
        refreshForAccount(container, _owner, (c) {
          c.invalidate(myCoachesProvider);
          c.invalidate(assignedCoachProvider);
          c.invalidate(clientRelationshipProvider);
          // DD-F2: an ended relationship is also a plan (client_plan()
          // answers coach_guided for one) -- re-read it here, not only after
          // setMode succeeds, or PaywallGate keeps coaching features unlocked
          // (#162).
          c.invalidate(clientPlanProvider);
        });
        if (!mounted) {
          await _finishDismissed(container, messenger, chosen, apply);
          return;
        }
      }
    }

    if (!mounted || !_stillOwner('coaching mode')) return;
    setState(() => _saving = true);
    try {
      await _saveMode(container, chosen, apply);
    } catch (e, st) {
      reportError('CoachingModeSheet.apply.setMode', e, st);
      // M26 · FIXR5 · R1: dismissed while saving, with the coaching ended.
      // M27 · B6b · B6-F1: one that ended no coaching fails unsaid (D-09),
      // and so does not hide an older failure (M28 · B6b-F1: one held for it
      // is said now).
      if (!mounted) {
        if (ended && _sayModeNotSaved(messenger, apply)) _markSaved(apply);
        _releaseHeldFailure();
        return;
      }
      if (!_stillOwner('coaching mode')) {
        _releaseHeldFailure();
        return;
      }
      setState(() => _saving = false);
      messenger.showSnackBar(SnackBar(
        content: Text('Could not save coaching mode.')));
      _markSaved(apply);
      return; // keep the sheet open so the change isn't silently lost
    }
    _markSaved(apply);
    // Refresh coach-dependent views so a mode change is reflected immediately
    // (e.g. the profile's My Coach section), even if the prompt path didn't run.
    // M26 · W2 · REVIEW_FIX5 N4 (M25-SEC-04 R3): in [_owner]'s generation NOW,
    // sheet open or not. After A -> B -> A the sheet is gone, and
    // `if (!mounted …) return` skipped them: A's new tree kept My Coach as it
    // was read before the mode landed. Nothing for another account.
    refreshForAccount(container, _owner, (c) {
      c.invalidate(assignedCoachProvider);
      c.invalidate(clientRelationshipProvider);
      c.invalidate(myCoachesProvider);
    });
    if (!mounted || !_stillOwner('coaching mode')) return;
    // M26 · FIXR5 · R4: a dismissed sheet is still mounted while it animates
    // out, and a pop then closed the page under it. Only the sheet is popped.
    if (!(ModalRoute.of(context)?.isCurrent ?? false)) {
      // M26 · FIXR6: still open under another page, the save is over: Apply,
      // not a spinner for good.
      setState(() => _saving = false);
      return;
    }
    Navigator.pop(context);
    if (chosen == CoachingMode.coachGuided) {
      context.push('/coach-marketplace');
    }
  }

  /// M26 · FIXR4 · R4A-3: the sheet was dismissed while the coaching was being
  /// ended. "End & switch" was confirmed and the end cannot be taken back, so
  /// the mode chosen with it is still saved. Only for [_owner], in the
  /// generation that asked (A -> B -> A: that sheet closed with its session,
  /// and nothing is sent), and only while no later Apply was tapped.
  Future<void> _finishDismissed(ProviderContainer container,
      ScaffoldMessengerState messenger, CoachingMode chosen, int apply) async {
    var sameGeneration = false;
    refreshForAccount(container, _owner,
        (live) => sameGeneration = identical(live, container));
    if (!sameGeneration || apply != _latestApply) return;
    try {
      await _saveMode(container, chosen, apply);
    } catch (e, st) {
      reportError('CoachingModeSheet.apply.setMode', e, st);
      if (_sayModeNotSaved(messenger, apply)) _markSaved(apply);
      _releaseHeldFailure();
      return;
    }
    _markSaved(apply);
  }

  /// M28 · B6b-F1: [apply]'s mode save, counted as out until it settles.
  /// M30 · WS-B (OD-M28-01 Option 6): out only until the mode itself is
  /// written. Then it has landed, as it does when the save returns: an older
  /// failure held for it is dropped, though the plan sync after the write may
  /// still be out (it cannot make the mode unsaved).
  static Future<void> _saveMode(
      ProviderContainer container, CoachingMode chosen, int apply) async {
    _savesOut.add(apply);
    try {
      await container.read(coachingModeNotifierProvider.notifier).setMode(
          chosen, onWritten: () {
        _savesOut.remove(apply);
        _markSaved(apply);
      });
    } finally {
      _savesOut.remove(apply);
    }
  }

  /// M27 · B6b · B6-F1: [apply]'s save landed, or its failure was said.
  /// M28 · B6b-F1: an older failure held for it is dropped.
  static void _markSaved(int apply) {
    if (apply > _latestSave) _latestSave = apply;
    final held = _heldFailure;
    if (held != null && held.apply < _latestSave) _clearHeld();
  }

  /// M28 · B6b-F1: a save settled without landing or saying its failure. The
  /// held failure is said once no later save is out, unless a later save
  /// landed or was said meanwhile, and only to its member, through a
  /// messenger still there (A -> B -> A takes it with its tree).
  static void _releaseHeldFailure() {
    final held = _heldFailure;
    if (held == null || _savesOut.any((s) => s > held.apply)) return;
    _clearHeld();
    if (held.apply < _latestSave) return;
    if (_signedIn != held.owner || !held.messenger.mounted) return;
    held.messenger.showSnackBar(
        const SnackBar(content: Text('Could not save coaching mode.')));
    _markSaved(held.apply);
  }

  /// M26 · FIXR5 · R1: the sheet is gone, the coaching ended and the mode was
  /// not saved (M27 · B5 · D-08: or ending the coaching failed). Said on the
  /// page, to [_owner] only, and not through a messenger that went with its
  /// tree (A -> B -> A). M27 · B5 · D-10: not once a later Apply decided.
  /// M27 · B6 · B5-F1: that is, once a later Apply's save landed or its own
  /// failure was said (M27 · B6b · B6-F1); one that saved nothing, or failed
  /// unsaid, does not hide this one. True when it was said. M28 · B6b-F1:
  /// held, not said, while a later save is out.
  bool _sayModeNotSaved(ScaffoldMessengerState messenger, int apply) {
    if (apply < _latestSave) return false;
    if (_signedIn != _owner || !messenger.mounted) return false;
    // M28 · B6b-F1: a later save is out: held until it settles.
    if (_savesOut.any((s) => s > apply)) {
      final held = _heldFailure;
      if (held == null || held.apply < apply) _hold(apply, _owner, messenger);
      return false;
    }
    messenger.showSnackBar(
        const SnackBar(content: Text('Could not save coaching mode.')));
    return true;
  }

  Future<bool?> _confirmEndCoaching(
      List<Map<String, dynamic>> coaches, CoachingMode mode) {
    final c = coaches.first['coach'] as Map<String, dynamic>? ?? {};
    final coachName = 'Coach ${('${c['first_name'] ?? ''} ${c['last_name'] ?? ''}').trim()}'.trim();
    final who = coaches.length > 1
        ? 'your ${coaches.length} coaches'
        : (coachName == 'Coach' ? 'your coach' : coachName);
    final modeName = mode == CoachingMode.aiGuided ? 'AI-Guided' : 'Self-Guided';
    return showDialog<bool>(
      context: context,
      builder: (dctx) {
        _confirmCtx = dctx;
        // Opened after an await: never drawn once its member has left.
        if (_signedIn != _owner) {
          WidgetsBinding.instance
              .addPostFrameCallback((_) => _closeForOwner());
          return const SizedBox.shrink();
        }
        return AlertDialog(
        backgroundColor: const Color(0xFF1C1B1C),
        title: Text('End coaching with $who?',
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 18)),
        content: Text(
          '$modeName doesn\'t include a personal coach. Switching will end your '
          'current coaching and notify $who. You can choose a new coach any time.',
          style: const TextStyle(color: Color(0xFFCFC2D6), height: 1.4)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dctx, false),
            child: const Text('Keep my coach', style: TextStyle(color: Color(0xFFCFC2D6)))),
          TextButton(
            onPressed: () => Navigator.pop(dctx, true),
            child: const Text('End & switch',
              style: TextStyle(color: Color(0xFFFFB4AB), fontWeight: FontWeight.w700))),
        ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_signedIn != _owner) {
      // However late the change is heard of.
      WidgetsBinding.instance.addPostFrameCallback((_) => _closeForOwner());
      return const SizedBox.shrink();
    }
    final bottom = MediaQuery.of(context).padding.bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(20, 0, 20, bottom + 20),
      decoration: const BoxDecoration(
        color: Color(0xFF1C1B1C),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          margin: const EdgeInsets.only(top: 12, bottom: 20),
          width: 40, height: 4,
          decoration: BoxDecoration(
            color: _C.onSurfaceVar.withValues(alpha: 0.3),
            borderRadius: BorderRadius.circular(2))),
        const Text('Coaching Mode',
          style: TextStyle(color: _C.onSurface, fontSize: 20,
            fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        const Text('You can switch modes at any time.',
          style: TextStyle(color: _C.onSurfaceVar, fontSize: 13)),
        const SizedBox(height: 20),
        ...CoachingMode.values.map((m) {
          final active = _selected == m;
          final color = switch (m) {
            CoachingMode.selfGuided  => _C.primary,
            CoachingMode.aiGuided    => const Color(0xFF6FFBBE),
            CoachingMode.coachGuided => const Color(0xFFF8ACFF),
          };
          // M18 · SA-3: a button that says whether it is chosen (shown by
          // colour and a tick only).
          return MergeSemantics(child: Semantics(button: true, selected: active,
            child: GestureDetector(
            onTap: () => setState(() => _selected = m),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: active ? color.withValues(alpha: 0.08) : _C.surfaceContainer,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: active ? color : Colors.white.withValues(alpha: 0.06),
                  width: active ? 1.5 : 1)),
              child: Row(children: [
                Icon(switch (m) {
                  CoachingMode.selfGuided  => Icons.self_improvement_outlined,
                  CoachingMode.aiGuided    => Icons.auto_awesome_outlined,
                  CoachingMode.coachGuided => Icons.emoji_people_outlined,
                }, color: active ? color : _C.onSurfaceVar, size: 22),
                const SizedBox(width: 14),
                Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(m.displayName, style: TextStyle(
                    color: active ? color : _C.onSurface,
                    fontSize: 15, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(m.description,
                    style: const TextStyle(color: _C.onSurfaceVar, fontSize: 11,
                      height: 1.4)),
                ])),
                const SizedBox(width: 10),
                Container(
                  width: 20, height: 20,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: active ? color : Colors.transparent,
                    border: Border.all(
                      color: active ? color : _C.onSurfaceVar, width: 1.5)),
                  child: active
                    ? const Icon(Icons.check, color: Colors.white, size: 12)
                    : null),
              ]),
            ),
          )));
        }),
        const SizedBox(height: 8),
        GestureDetector(
          onTap: _saving ? null : _apply,
          child: Container(
            height: 52,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              gradient: const LinearGradient(
                colors: [Color(0xFFB76DFF), Color(0xFF7C3AED)],
                begin: Alignment.centerLeft,
                end: Alignment.centerRight),
              boxShadow: const [BoxShadow(color: Color(0x557C3AED), blurRadius: 16)],
            ),
            alignment: Alignment.center,
            child: _saving
              ? const SizedBox(width: 20, height: 20,
                  child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
              : const Text('Apply',
                  style: TextStyle(color: Colors.white, fontSize: 15,
                    fontWeight: FontWeight.w700, letterSpacing: 0.5)),
          ),
        ),
      ]),
    );
  }
}

// ── Section Label ─────────────────────────────────────────────────────────────
class _SectionLabel extends StatelessWidget {
  final String label;
  const _SectionLabel({required this.label});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Text(label,
        style: const TextStyle(
          color: _C.onSurfaceMuted,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 1.5,
        )),
    );
  }
}

// ── Glass Section ─────────────────────────────────────────────────────────────
class _GlassSection extends StatelessWidget {
  final List<Widget> children;
  const _GlassSection({required this.children});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x0DFFFFFF)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(children: children),
    );
  }
}

// ── Settings Row ──────────────────────────────────────────────────────────────
class _SettingsRow extends StatelessWidget {
  final Widget? leading;
  final IconData? icon;
  final Color? iconColor;
  final String title;
  final Color? titleColor;
  final String? subtitle;
  final Widget? trailing;
  final bool hasBorder;
  final VoidCallback? onTap;

  const _SettingsRow({
    this.leading,
    this.icon,
    this.iconColor,
    required this.title,
    this.titleColor,
    this.subtitle,
    this.trailing,
    required this.hasBorder,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final row = GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          border: hasBorder
              ? const Border(bottom: BorderSide(color: Color(0x1A4B444F), width: 1))
              : null,
        ),
        child: Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 14)],
            if (icon != null) ...[
              Icon(icon, color: iconColor ?? _C.onSurfaceVar, size: 22),
              const SizedBox(width: 14),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                    style: TextStyle(
                      color: titleColor ?? _C.onSurface,
                      fontSize: 15,
                      fontWeight: titleColor != null ? FontWeight.w700 : FontWeight.w400,
                    )),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(subtitle!,
                      style: const TextStyle(color: _C.onSurfaceMuted, fontSize: 12)),
                  ],
                ],
              ),
            ),
            if (trailing != null)
              // At most 45% of the row, scaled down rather than overflowing
              // it at large text (P0-FL-45b · 2x text on a 320dp phone).
              ConstrainedBox(
                constraints: BoxConstraints(
                    maxWidth: MediaQuery.sizeOf(context).width * 0.45),
                child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: trailing),
              ),
          ],
        ),
      ),
    );
    // M23 · G-09: a row that acts on a tap is a button to a screen reader, as
    // it looks — one node, its texts read together (as profile_screen.dart's
    // "M18 · 5.2"). A container, not MergeSemantics: merging would also
    // swallow a control in the trailing slot — Subscription's plan chip is
    // its own "Try again" button after a failed read (UX-N1). A row with no
    // tap (Dark Mode, Sound Effects, Language, Default Units, Coaching Mode)
    // is left exactly as it was; the inert rows are OD-M17-08's.
    if (onTap == null) return row;
    return Semantics(container: true, button: true, child: row);
  }
}

// ── Purple Toggle ─────────────────────────────────────────────────────────────
class _PurpleToggle extends StatelessWidget {
  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  const _PurpleToggle(
      {required this.label, required this.value, required this.onChanged});

  // M18 · SA-8: as UX-54's toggle in notification_preferences_screen.dart —
  // a switch named by its row's title, with its state; `excludeSemantics`
  // drops the child's tap, so the press is declared here. Layout unchanged.
  @override
  Widget build(BuildContext context) {
    return Semantics(
      toggled: value,
      label: label,
      excludeSemantics: true,
      onTap: () => onChanged(!value),
      child: GestureDetector(
      onTap: () => onChanged(!value),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 250),
        width: 48, height: 26,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(13),
          color: value ? _C.deepPurple : _C.surfaceContainer,
          boxShadow: value
              ? [const BoxShadow(color: Color(0x55842BD2), blurRadius: 10)]
              : null,
        ),
        child: AnimatedAlign(
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeInOut,
          alignment: value ? Alignment.centerRight : Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.all(3),
            width: 20, height: 20,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              color: Colors.white,
              boxShadow: [BoxShadow(color: Colors.black26, blurRadius: 4)],
            ),
          ),
        ),
      ),
    ));
  }
}
