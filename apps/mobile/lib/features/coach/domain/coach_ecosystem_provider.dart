import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../auth/domain/auth_provider.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/time/local_day.dart' show localNow;
import '../../../core/data/storage_object_missing.dart';
import '../../../core/realtime/realtime.dart';
import '../../../core/utils/read_all_rows.dart';
import '../../../core/utils/storage_path_segment.dart';
import '../../dashboard/domain/still_reading.dart'
    show ClientPageLeft, ownedRead, readAsClientPageOwner;
import '../data/coach_program_service.dart';
import '../data/coach_relationship_service.dart';
import '../data/score_service.dart';

final _programSvc = CoachProgramService();
final _relSvc = CoachRelationshipService();
final _scoreSvc = ScoreService();

// ── Relationship ──────────────────────────────────────────────
final myRelationshipProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  ref.watch(currentUserProvider); // rerun on auth change
  watchTableChanges(ref, 'coach_client_relationships'); // live
  return _relSvc.getMyRelationship();
});

final pendingRequestsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  // P0-FL-59f: by id only (a token refresh is the same coach), and marked as
  // theirs: the tab label keeps the last answer through a reload.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  watchTableChanges(ref, 'coach_client_relationships'); // live: new requests
  final coachId = Supabase.instance.client.auth.currentUser?.id;
  if (coachId == null) return [];
  return ownedRead(uid, () => _relSvc.getPendingRequests(coachId));
});

// ── Programs ─────────────────────────────────────────────────
// QAX-SES-01: the providers below read the signed-in user inside a service, which
// the class guard in per_user_provider_scope_test.dart cannot see. Each watches
// the user so a change of account recomputes it instead of serving the last one's.
final myProgramsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // By id: a token refresh is the same coach. Marked as theirs: it outlives its
  // readers, and what a program write invalidates is re-read as a refresh.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  return ownedRead(uid, _programSvc.getMyPrograms);
});

final myAssignedProgramProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  ref.watch(currentUserProvider);
  return _programSvc.getMyAssignedProgram();
});

// Workouts inside a single program — drives the Program Builder (Module 31).
final programWorkoutsProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((ref, programId) async {
  // P0-FL-59f: RLS answers for them, and the answer is marked as theirs.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  return ownedRead(uid, () => _programSvc.getProgramWorkouts(programId));
});

final todaysWorkoutProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  ref.watch(currentUserProvider);
  return _programSvc.getTodaysWorkout();
});

// ── Nutrition plan ───────────────────────────────────────────
final myNutritionPlanProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  ref.watch(currentUserProvider);
  return _programSvc.getMyNutritionPlan();
});

// ── Habits ───────────────────────────────────────────────────
final myHabitsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider);
  return _programSvc.getMyHabits();
});

final todayHabitLogsProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider);
  return _programSvc.getTodayHabitLogs();
});

// Computed: habits with completion status
final habitsWithStatusProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  final habits = await ref.watch(myHabitsProvider.future);
  final logs = await ref.watch(todayHabitLogsProvider.future);
  final logMap = {for (final l in logs) l['habit_id'] as String: l};
  return habits.map((h) {
    final log = logMap[h['id'] as String];
    return {
      ...h,
      'is_completed_today': log?['completed'] == true,
      'today_value': log?['value'] ?? 0,
    };
  }).toList();
});

// ── Score ────────────────────────────────────────────────────
final todayScoreProvider = FutureProvider<Map<String, dynamic>>((ref) async {
  ref.watch(currentUserProvider);
  // Live: `daily_scores` is written by habits, community posts, progress logs,
  // check-ins and workouts, and is in the realtime publication (037). Without
  // the ticker only a finished workout or check-in re-read this, so a habit
  // ticked or a post made left the Wellness Pulse and Activity as they were.
  watchTableChanges(ref, 'daily_scores');
  return _scoreSvc.getTodayScore();
});

final weekScoresProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  ref.watch(currentUserProvider);
  // Live: `daily_scores` is written by habits, community posts, progress logs,
  // check-ins and workouts, and is in the realtime publication (037). Without
  // the ticker only a finished workout or check-in re-read this, so a habit
  // ticked or a post made left the Wellness Pulse and Activity as they were.
  watchTableChanges(ref, 'daily_scores');
  return _scoreSvc.getWeekScores();
});

final monthScoresProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  ref.watch(currentUserProvider);
  // Live: `daily_scores` is written by habits, community posts, progress logs,
  // check-ins and workouts, and is in the realtime publication (037). Without
  // the ticker only a finished workout or check-in re-read this, so a habit
  // ticked or a post made left the Wellness Pulse and Activity as they were.
  watchTableChanges(ref, 'daily_scores');
  final userId = Supabase.instance.client.auth.currentUser?.id;
  if (userId == null) return [];
  final now = DateTime.now();
  final startOfMonth = DateTime(now.year, now.month, 1);
  final data = await Supabase.instance.client
      .from('daily_scores')
      .select()
      .eq('user_id', userId)
      .gte('score_date', startOfMonth.toIso8601String().split('T')[0])
      .order('score_date');
  return List<Map<String, dynamic>>.from(data);
});

final sentInvitesProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  // P0-FL-59f: and marked as theirs, as the leaderboard is below. Invalidated
  // while a change of account is unflushed, the read is AsyncData of the last
  // coach's rows; their failure is carried the same way.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  final coachId = Supabase.instance.client.auth.currentUser?.id;
  if (coachId == null) return [];
  return ownedRead(uid, () async {
    final data = await Supabase.instance.client
        .from('coach_invites')
        .select()
        .eq('coach_id', coachId)
        .order('created_at', ascending: false)
        .limit(50);
    return List<Map<String, dynamic>>.from(data);
  });
});

final coachLeaderboardProvider = FutureProvider<List<Map<String, dynamic>>>((ref) async {
  // QAX-SES-01: recompute for whoever is signed in now, not whoever was.
  final uid = ref.watch(currentUserProvider.select((u) => u?.id));
  // Live: ticks on the table it READS (P0-FL-47). It watched 'user_scores',
  // which only the award_points / apply_penalty RPCs write; a client's daily
  // score is the app's `daily_scores` upsert, so it never moved this tab.
  // `daily_scores` is published (migration 037) and a coach may read an
  // active client's rows (migration 100), so realtime delivers the change.
  watchTableChanges(ref, 'daily_scores');
  final coachId = Supabase.instance.client.auth.currentUser?.id;
  if (coachId == null) return [];
  return ownedRead(uid, () => _scoreSvc.getCoachLeaderboard(coachId));
});

// ── Client data (coach reads a specific client) ───────────────
// Disposed with the page: reopening a client must read them again, because
// what changes here is the client's doing and nothing else tells this device.
//
// P0-FL-37 (security ledger F3). This used to read the client's WHOLE
// user_profiles row (`select('*')`), so every PAR-Q answer, risk flag, medical
// condition and injury a coach saw on this page was read without a trace in
// `assessment_access_log`. The profile read now names only what the page needs
// that is NOT assessment data; the assessment comes from
// [clientAssessmentProvider], whose RPC logs the read before it returns.
// Names stay here: the page header, notes and video sheets need them even when
// the assessment read fails, and a coach already sees them on the roster.
//
// P0-FL-59f: what comes back is what RLS lets the SIGNED-IN coach read, so every
// read below follows who that is — by id only, so a token refresh is not a
// re-read (and not a second logged assessment read). Keyed by the client alone
// they left one coach's PAR-Q, injuries, photos and weights on the page for the
// next account, with no `assessment_access_log` row naming it. Nor is it asked
// for a page its reader never opened ([readAsClientPageOwner]), nor its later
// steps as an account that signed in during the earlier ones.
const clientDetailProfileColumns =
    'id, first_name, last_name, avatar_url, coaching_mode, created_at, onboarding_complete';

/// M24 · M23-NF-08: set (true) on a progress-photo row whose signature
/// FAILED, so the page tells it apart from a photo that is not there (both
/// have no `url`).
const clientPhotoSignFailed = 'sign_failed';

/// M25 · FIX4 · M25-SEC-02: true when [path] is inside [clientId]'s own
/// folder: it starts with `<clientId>/`, the rest is not empty, and no segment
/// of it is empty (`//`), `.` or `..`. A nested path in the client's own
/// folder (an older shape, `<clientId>/2026-01/front.jpg`) is the client's;
/// another client's folder, a look-alike prefix (`<clientId>x/…`) or a path
/// that climbs out of the folder is not.
///
/// M25 · FIX4b · F1 (REVIEW_FIX4 F1): checked on the raw string, that let
/// through paths the request rewrites. storage_client sends a single sign
/// to `'$url/object/sign/$bucket/$path'` through `Uri.parse`, which decodes
/// `%2e` to `.`, turns `\` into `/` and then removes dot segments: so
/// `<X>/%2e%2e/<Y>/front.jpg` and `<X>/..\<Y>\front.jpg` signed Y's photo.
/// Now every segment is URL-stable ([isUrlStableSegment]), which a URL parse
/// leaves exactly as it is, so the object signed is the path checked. The
/// app's writer (`<uid>/gallery_<ms>.<ext>`) and the nested shape still
/// pass. M26 · W3 · M25-FIN-04: the segment rule is the shared one
/// (core/utils/storage_path_segment.dart); this path shape stays here.
bool _inClientFolder(String path, String clientId) {
  final segments = path.split('/');
  return clientId.isNotEmpty &&
      segments.length > 1 &&
      segments.first == clientId &&
      segments.every(isUrlStableSegment);
}

/// How many of a client's newest progress photos, weights and weekly
/// check-ins the coach's client page shows.
const kClientPagePhotos = 6;
const kClientPageWeights = 10;
const kClientPageCheckins = 4;

/// Mission 16 · CK-1. Each history on the client page is a window of the
/// newest rows, and the timeline called the oldest row of the window the
/// client's FIRST check-in, weight and photo — false for any longer history.
/// One row more than the window is asked for, in the same request (SEC7: one
/// request per table), so the page knows whether the window holds the whole
/// history; the extra row is dropped before anything else uses the list.
/// `whole_history` says, per history, whether its oldest row is the first.
({List<dynamic> rows, bool whole}) _clientPageWindow(List<dynamic> rows, int shown) =>
    (rows: rows.take(shown).toList(), whole: rows.length <= shown);

/// M25 · PS-I4-14: how long the page's signed photo URLs (3600 s) are shown
/// before they are signed again, as the chat's (M23 · D-09, `_resignAfter`).
/// M26 · W3 · M25-FIN-04: the shared [signedUrlReSignAfter].
const _clientPhotosResignAfter = signedUrlReSignAfter;

/// M25 · W45b · B1 (REVIEW_W5 F1): set on a client page whose re-read the
/// app's return asked for (PS-I4-14), until that read starts.
final _readAgainOnReturn = Expando<bool>('clientDetailProvider return');

/// M25 · W45c · F1 (REVIEW_W45b F1 (a)): the client pages (by client id) whose
/// re-read a write on them asked for, until that read starts. A write's
/// re-read that lands while the return's is still waiting for its rebuild is
/// the same rebuild (riverpod coalesces the two): it is the write's.
final _readAgainForWrite = Expando<Set<String>>('clientDetailProvider write');

/// M25 · W45c · F2 (REVIEW_W45b F2): set on a client page that a failed
/// return re-read kept (W45b · B1), until its next read starts. Its photo
/// URLs are the kept ones; the failed read's times say nothing about them.
final _keptOnReturn = Expando<bool>('clientDetailProvider kept');

/// M25 · TIDY2 (REVIEW_W45c N2): the build a client page is on now. A build
/// a newer one superseded still runs to its end (riverpod drops its result):
/// it must not mark the newer build's page as kept.
final _currentRead = Expando<Object>('clientDetailProvider build');

/// How a write on the client page (Assign Program, Nutrition, Habits, the
/// Copilot) has the page read again: as `container.invalidate` did, and
/// marked as the write's, so a failure of that read ends in the page's
/// error, never in the page as it was before the write (W45c · F1).
void rereadClientPageAfterWrite(ProviderContainer container, String clientId) {
  (_readAgainForWrite[container] ??= <String>{}).add(clientId);
  container.invalidate(clientDetailProvider(clientId));
}

/// M15 D6: what [_readClientDetail] throws for a client this coach can no
/// longer read.
const _noClientProfile = 'clientDetailProvider: no profile this coach can read';

final clientDetailProvider = FutureProvider.autoDispose.family<Map<String, dynamic>, String>((ref, clientId) async {
  final forWrite = _readAgainForWrite[ref.container]?.remove(clientId) ?? false;
  final onReturn = (_readAgainOnReturn[ref] ?? false) && !forWrite;
  _readAgainOnReturn[ref] = null;
  _keptOnReturn[ref] = null;
  final read = _currentRead[ref] = Object();
  final own = readAsClientPageOwner(ref, clientId);
  // M25 · EA-I4-07: "Could not load this client" was said and recorded
  // nowhere. A read that fails is recorded once, unless the coach left
  // ([ClientPageLeft]: nothing of it reaches a screen). A photo whose
  // signature failed is recorded by its own origin and does not fail the page.
  try {
    return await _readClientDetail(
        ref, own, clientId, () => !ref.state.isLoading, onReturn);
  } on ClientPageLeft {
    rethrow;
  } catch (e, st) {
    // The account first, as the photo signatures below (review_post PL-7):
    // a read that failed after the coach left is not their outage.
    own(null);
    // W45b · B3 (REVIEW_W5 F3): a client this coach can no longer read is an
    // answer, recorded apart from an outage (as the assessment's
    // `.notActiveCoach`).
    final noProfile = e is StateError && e.message == _noClientProfile;
    reportError(
        noProfile ? 'clientDetailProvider.noProfile' : 'clientDetailProvider',
        e,
        st);
    // W45b · B1: a re-read the return asked for that failed replaced the page
    // that was showing with "Could not load this client" (no retry). BASE
    // never re-read it, and the page stayed: it still does (its photos may
    // not load, as on BASE). A re-read a write asked for, and a client this
    // coach can no longer read, still end in the error.
    if (onReturn && !noProfile) {
      final shown = ref.state;
      if (!shown.hasError && shown.hasValue) {
        // W45c · F2: the next return reads it again, whatever the age.
        // TIDY2 (REVIEW_W45c N2): only if this build is still the page's.
        if (identical(_currentRead[ref], read)) _keptOnReturn[ref] = true;
        return shown.requireValue;
      }
    }
    rethrow;
  }
});

Future<Map<String, dynamic>> _readClientDetail(
    Ref ref,
    T Function<T>(T answer) own,
    String clientId,
    bool Function() settled,
    bool onReturn) async {
  // M25 · PS-I4-14: the photo URLs below live 3600 s and were held for as
  // long as the page was open, so after an hour in the background every photo
  // not in the image cache failed to load ("Couldn't open"). Back in the
  // foreground from [_clientPhotosResignAfter] on (or with the clock set back
  // before the signing), a page that shows a signed photo is read again, as a
  // write on it already re-reads it; the assessment is not (its own
  // provider). Listened for before the first wait: [ref] may not be used
  // once the page has closed.
  DateTime? signedAt;
  // W45b · B2 (REVIEW_W5 F2): while the signatures are out, when they were
  // asked for. A return during them found no `signedAt` yet and read nothing
  // again; the URLs then kept were as old as the signing.
  DateTime? signing;
  final lifecycle = AppLifecycleListener(onResume: () {
    // W45c · F2: a page a failed return re-read kept is read again on the
    // next return, whatever the age (once per return: this listener goes
    // with the read it asks for).
    final kept = _keptOnReturn[ref] ?? false;
    final at = signedAt ?? signing;
    if (at == null && !kept) return;
    final age = at == null ? Duration.zero : localNow().difference(at);
    if (kept || age.isNegative || age >= _clientPhotosResignAfter) {
      // W45c · F1 (REVIEW_W45b F1 (b)): only a page that has settled is the
      // return's to keep. A read still out (a write's) keeps its own end:
      // its failure is the page's error, as on W5 and BASE.
      // TIDY2 (REVIEW_W45c N1): or a read still out that is a return's. This
      // listener is always the current build's (a write's invalidate disposes
      // it first: riverpod 2.6.1 invalidateSelf runs runOnDispose at once),
      // so a return's read that is out was never superseded by a write.
      _readAgainOnReturn[ref] = onReturn || settled();
      ref.invalidateSelf();
    }
  });
  ref.onDispose(lifecycle.dispose);
  final db = Supabase.instance.client;
  final profile = own(await db
      .from('user_profiles')
      .select(clientDetailProfileColumns)
      .eq('id', clientId)
      .maybeSingle());
  // Mission 15 (coach–client D6): no profile is not an empty client. RLS shows
  // a client's profile only to their active coach, so a former client's page
  // (opened from a stale card) read nothing and drew the four tabs over an
  // empty map, as if that were the client's record. The page's error state
  // says it could not load this client.
  if (profile == null) {
    throw StateError(_noClientProfile);
  }

  final photoWindow = _clientPageWindow(
      own(await db
          .from('progress_photo_logs')
          .select()
          .eq('user_id', clientId)
          .order('logged_at', ascending: false)
          .limit(kClientPagePhotos + 1)),
      kClientPagePhotos);
  final photoRows = photoWindow.rows;
  // M25 · PS-I4-14: taken before the first signature is asked for.
  final signingAt = localNow();
  signing = signingAt;
  // Attach a short-lived signed URL for each stored photo so the coach view
  // can render them (bucket is private).
  final photos = <Map<String, dynamic>>[];
  // M18 · CL-8: a signature that failed (not "not found") was swallowed: a
  // blank tile, recorded nowhere. It is recorded, once per load (as P0-FL-60
  // tells the member's own photo apart, and M18 OA-6 records intake's).
  var signFailureRecorded = false;
  // M25 · FIX4 · M25-SEC-02: storage lets a coach read every active client's
  // folder (137), and a client writes their own log row, path included. A
  // row naming another folder had the coach's device sign that photo and
  // show it here as this client's. The app stores a gallery photo as
  // `<uid>/gallery_<ts>.<ext>` (progress_screen.dart), so only a path inside
  // this client's own folder ([_inClientFolder]) is signed. Any other path
  // is not asked for: the row is marked as a failed signature (the tile's
  // existing "Couldn't open"), and recorded once per load, without the path.
  var outsideFolderRecorded = false;
  for (final row in photoRows) {
    final m = Map<String, dynamic>.from(row);
    final path = m['storage_path'] as String?;
    if (path != null && path.isNotEmpty && !_inClientFolder(path, clientId)) {
      m[clientPhotoSignFailed] = true;
      if (!outsideFolderRecorded) {
        outsideFolderRecorded = true;
        reportError('clientDetailProvider.photoOutsideClientFolder',
            StateError('a progress photo row names a path outside the client folder'));
      }
    } else if (path != null && path.isNotEmpty) {
      try {
        m['url'] = await db.storage.from('progress-photos').createSignedUrl(path, 3600);
      } catch (e, st) {
        // M18 · review_post PL-7: the account first. A signature that failed
        // after the coach left is not a storage outage, and is not recorded.
        own(null);
        // M24 · M23-NF-08: "not there" is the shared definition (404 /
        // not_found, as Body Progress decides it). A bare HTTP 400 is not
        // it: storage sends "not found" as a 400 whose body says 404, and a
        // refused token is a 400 too. A failure is marked on the row, so
        // the tile says "Couldn't open", not that the photo is gone.
        final missing = isMissingStorageObject(e);
        if (!missing) m[clientPhotoSignFailed] = true;
        if (!missing && !signFailureRecorded) {
          signFailureRecorded = true;
          reportError('clientDetailProvider.signPhoto', e, st);
        }
      }
      own(null); // outside the try: a missing photo is skipped, this is not
    }
    photos.add(m);
  }

  // Onboarding baseline photos (front/side/back) live as fixed files at
  // `<clientId>/<side>.<ext>` (separate from the progress_photo_logs gallery).
  // Sign each so the coach can see the client's "Day 1" starting point.
  //
  // R3-19: the extension is not recorded anywhere, so every candidate is still
  // asked for — but in ONE request (it was up to 15 sequential round trips on
  // every open). Each path is signed or refused on its own; for each side the
  // first existing extension, in this order, wins. A failed request shows no
  // baseline photos, as a failed probe did.
  const sides = ['front', 'side', 'back'];
  const exts = ['jpg', 'jpeg', 'png', 'heic', 'webp'];
  final onboardingPhotos = <String, String>{};
  final signed = <String, String>{};
  // M24 · REVIEW_P P-4: a path answered with anything but storage-api's "not
  // there" ([isMissingSignedUrl]) failed, and was dropped like a missing
  // photo, recorded nowhere. It is recorded once per load (after the account
  // check below), by its message only: never the path. What the page shows is
  // unchanged (such a side has no photo; a failed slot would be new UI).
  StorageException? pathFailure;
  try {
    final results = await db.storage.from('progress-photos').createSignedUrlsResult([
      for (final side in sides)
        for (final ext in exts) '$clientId/$side.$ext',
    ], 3600);
    for (final r in results) {
      if (r is SignedUrlSuccess) {
        signed[r.path] = r.signedUrl;
      } else if (r is SignedUrlFailure && !isMissingSignedUrl(r)) {
        pathFailure ??= StorageException(r.error);
      }
    }
  } catch (e, st) {
    // M18 · CL-8: a missing photo is a per-path answer above; the request
    // itself failing was swallowed. Still no Day 1 photos, now recorded.
    // review_post PL-7: once the account is known to be the same.
    own(null);
    reportError('clientDetailProvider.signOnboardingPhotos', e, st);
  }
  own(null); // outside the try: a missing photo is skipped, this is not
  if (pathFailure != null) {
    reportError('clientDetailProvider.signOnboardingPhotos', pathFailure);
  }
  for (final side in sides) {
    for (final ext in exts) {
      final url = signed['$clientId/$side.$ext'];
      if (url != null) {
        onboardingPhotos[side] = url;
        break; // first existing extension wins
      }
    }
  }
  if (onboardingPhotos.isNotEmpty || photos.any((p) => p['url'] != null)) {
    signedAt = signingAt;
  }
  signing = null;

  final weightWindow = _clientPageWindow(
      own(await db
          .from('weight_logs')
          .select()
          .eq('user_id', clientId)
          .order('logged_at', ascending: false)
          .limit(kClientPageWeights + 1)),
      kClientPageWeights);
  final weights = weightWindow.rows;

  final checkinWindow = _clientPageWindow(
      own(await db
          .from('weekly_checkins')
          .select()
          .eq('user_id', clientId)
          .order('week_start_date', ascending: false)
          .limit(kClientPageCheckins + 1)),
      kClientPageCheckins);
  final checkins = checkinWindow.rows;

  // C-APP-06 · the NEWEST active assignment, as the client's own read takes it
  // (DD-B1, `getMyAssignedProgram`): two active rows are reachable, and a bare
  // `.maybeSingle()` threw on them -- failing the coach's whole client page.
  final assignment = own(await db
      .from('workout_program_assignments')
      .select('*, workout_programs(name, goal, duration_weeks)')
      .eq('client_id', clientId)
      .eq('status', 'active')
      .order('assigned_at', ascending: false)
      .order('id', ascending: false)
      .limit(1)
      .maybeSingle());

  final nutrition = own(await db
      .from('client_nutrition_plans')
      .select()
      .eq('client_id', clientId)
      .eq('is_active', true)
      .maybeSingle());

  final habits = own(await db
      .from('client_habits')
      .select()
      .eq('client_id', clientId)
      .eq('is_active', true));

  // `workout_sessions`, not `workout_logs`: the latter is owner-only by
  // 003:193 and returns 200 + [] to a coach, so `client_detail_screen.dart:933`
  // showed every client as having trained never. Coach-readable by
  // 100_rls_harden_client_data.sql; `completed` only, because the screen reads
  // `completed_at` and an unfinished session has none.
  //
  // C-APP-07 · every completed session, newest first: "Total Logged", "Current
  // Streak" and "Avg / Week" are computed from this list, and `.limit(20)` held
  // the first at 20 and the streak at 20 days. Recent Sessions shows four.
  final workoutLogs = own(await readAllRows(() => db
      .from('workout_sessions')
      .select('id, user_id, workout_title, completed_at, duration_seconds')
      .eq('user_id', clientId)
      .eq('status', 'completed')
      .order('completed_at', ascending: false)
      .order('id', ascending: false)));

  final todayScore = own(await db
      .from('daily_scores')
      .select()
      .eq('user_id', clientId)
      .eq('score_date', DateTime.now().toIso8601String().split('T')[0])
      .maybeSingle());

  return {
    ...profile,
    'progress_photos': List.from(photos),
    'onboarding_photos': Map<String, String>.from(onboardingPhotos),
    'weight_logs': List.from(weights),
    'weekly_checkins': List.from(checkins),
    'workout_logs': List.from(workoutLogs),
    'program_assignment': assignment,
    'nutrition_plan': nutrition,
    'habits': List.from(habits),
    'today_score': todayScore,
    'whole_history': <String, bool>{
      'progress_photos': photoWindow.whole,
      'weight_logs': weightWindow.whole,
      'weekly_checkins': checkinWindow.whole,
    },
  };
}

// ── Client assessment (logged read) ───────────────────────────
/// What the coach's assessment read answered (P0-FL-37).
enum ClientAssessmentStatus {
  /// The RPC returned the client's row. `has_assessment` may still be false.
  loaded,

  /// The RPC returned no row: there is no assessment on file.
  noRow,

  /// 42501: the signed-in coach is not this client's ACTIVE coach.
  notActiveCoach,
}

class ClientAssessment {
  final ClientAssessmentStatus status;

  /// The RPC row, keyed by the same column names `user_profiles` uses, so the
  /// screen's readers (`parq_answers`, `risk_level`, …) are unchanged. Empty
  /// unless [status] is [ClientAssessmentStatus.loaded].
  final Map<String, dynamic> row;
  const ClientAssessment(this.status, [this.row = const {}]);

  /// The client completed (some of) their intake. False for every status but
  /// [ClientAssessmentStatus.loaded].
  bool get hasAssessment =>
      status == ClientAssessmentStatus.loaded && row['has_assessment'] == true;
}

/// The client's assessment (PAR-Q, risk, medical, injuries, lifestyle, goals,
/// consent), read ONLY through `get_client_assessment` (migrations 140/141),
/// which writes an `assessment_access_log` row before it returns — so every
/// time a coach opens this, it is on the record (SEC-PHI-AUDIT).
///
/// Once per page open and coach: autoDispose, and nothing here watches a
/// ticker, so rebuilds and re-reads of [clientDetailProvider] do not log extra
/// reads.
///
/// A network or server failure is an ERROR (the page shows "Couldn't load"),
/// never an empty assessment: an empty one would read as no PAR-Q flags.
final clientAssessmentProvider = FutureProvider.autoDispose
    .family<ClientAssessment, String>((ref, clientId) async {
  readAsClientPageOwner(ref, clientId);
  final dynamic res;
  try {
    res = await Supabase.instance.client
        .rpc('get_client_assessment', params: {'p_client': clientId});
  } on PostgrestException catch (e, st) {
    if (e.code == '42501') {
      // Not this client's active coach. An answer, not an outage — but the
      // profile read admits the same coaches, so seeing it is worth a record.
      reportError('clientAssessmentProvider.notActiveCoach', e, st);
      return const ClientAssessment(ClientAssessmentStatus.notActiveCoach);
    }
    reportError('clientAssessmentProvider', e, st);
    rethrow;
  } catch (e, st) {
    reportError('clientAssessmentProvider', e, st);
    rethrow;
  }
  final Object? first = res is List ? (res.isEmpty ? null : res.first) : res;
  if (first is! Map) {
    return const ClientAssessment(ClientAssessmentStatus.noRow);
  }
  final row = Map<String, dynamic>.from(first)
    // `client_id` is the RPC's name for the profile's `id`; nothing on the
    // page reads it, and it must not shadow the profile's own keys.
    ..remove('client_id');
  return ClientAssessment(ClientAssessmentStatus.loaded, row);
});

// Services exposed as providers for use in screens
final coachProgramServiceProvider = Provider((_) => _programSvc);
final coachRelServiceProvider = Provider((_) => _relSvc);
final scoreServiceProvider = Provider((_) => _scoreSvc);

/// Whether the given client has paid for a plan with the current coach.
/// Coaches can only assign work (programs/nutrition/habits/etc.) once true.
final clientHasPaidPlanProvider =
    FutureProvider.autoDispose.family<bool, String>((ref, clientId) async {
  readAsClientPageOwner(ref, clientId);
  return _programSvc.clientHasPaidPlan(clientId);
});
