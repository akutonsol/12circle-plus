import '../../../core/utils/finite_number.dart';
import 'dart:async' show Completer, StreamSubscription, unawaited;
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show Uint8List, kIsWeb, listEquals;
import 'package:flutter/rendering.dart' show OverflowBoxFit;
import 'package:flutter/services.dart' show PlatformException;
import 'dart:math' as math;
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../features/coach/data/score_service.dart';
import '../../../features/scoring/data/score_engine.dart';
import '../../../shared/widgets/app_scaffold.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/identity/landed_writes.dart';
import '../../../core/data/storage_object_missing.dart';
import '../../../core/utils/decimal_input.dart';
import '../../../core/utils/photo_file_type.dart';
import '../../../core/utils/storage_path_segment.dart' show signedUrlReSignAfter;
import '../../../core/time/local_day.dart';
import '../../workout/presentation/widgets/section_load_failure.dart';
import '../data/baseline_photo_replace.dart';
import '../../../core/widgets/line_width.dart';
import '../../../core/widgets/spread_wrap.dart';

class _C {
  static const surface             = Color(0xFF131314);
  static const surfaceContainer    = Color(0xFF201F20);
  static const surfaceContainerHigh= Color(0xFF2A2A2B);
  static const glassCard           = Color(0x99201F20);
  static const primary             = Color(0xFFDDB7FF);
  static const primaryContainer    = Color(0xFFB76DFF);
  static const inversePrimary      = Color(0xFF842BD2);
  static const onPrimary           = Color(0xFF490080);
  static const onSurface           = Color(0xFFE5E2E3);
  static const onSurfaceVar        = Color(0xFFCDC3D0);
  static const outline             = Color(0xFF968E99);
  static const outlineVar          = Color(0xFF4B444F);
  static const tertiary            = Color(0xFF4EDEA3);
  static const secondary           = Color(0xFFADC6FF);
  static const error               = Color(0xFFFFB4AB);
}

class ProgressScreen extends StatefulWidget {
  const ProgressScreen({super.key, this.initialTab = 0});

  /// M17 · CN-5 · the tab to open on: 0 Weight, 1 Measurements, 2 Photos.
  /// "Measurements" (check-in hub) and "Add a progress photo" (daily
  /// check-in) both landed on Weight.
  final int initialTab;

  /// `/progress?tab=measurements|photos`; anything else is Weight, as before.
  static int tabFor(String? name) => switch (name) {
        'measurements' => 1,
        'photos' => 2,
        _ => 0,
      };

  @override
  State<ProgressScreen> createState() => _ProgressScreenState();
}

class _ProgressScreenState extends State<ProgressScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final TabController _tabCtrl;

  // ── Loaded data ──
  Map<String, dynamic>? _profile;
  List<Map<String, dynamic>> _weightLogs = [];
  Map<String, dynamic>? _latestMeasurements;
  List<Map<String, dynamic>> _measurementHistory = [];
  List<Map<String, dynamic>> _photoLogs = [];

  /// M17 · CN-6 · read on its own (`_readPhotoStreak`): it was counted over
  /// the 10 rows the gallery reads.
  int _photoStreak = 0;
  Map<String, String> _galleryUrls = {};
  String? _frontUrl, _sideUrl, _backUrl;
  bool _loading = true;
  /// F-15: a failed load is not an empty history. This screen used to end
  /// `catch (_) { _loading = false; }` and then render "Log your first weight
  /// to see your chart", "No entries yet" and "No check-ins yet" — **all at
  /// once** — to a client whose six reads had simply failed. Three definite
  /// statements about their history, none of which the screen could support.
  bool _loadFailed = false;

  /// A load of this member's landed: from then on a failed refresh keeps it.
  bool _loadedOnce = false;

  /// The photos that are stored but could not be opened (a baseline side, or a
  /// gallery photo's path), and one of the failures. Not "no photo" (routed
  /// from P0-FL-60): an empty slot invites adding one over it.
  Set<String> _unopened = {};
  Object? _photoError;
  bool _reopeningPhotos = false;

  /// Gallery photos whose log is there and whose file is not. Nothing to try
  /// again: asking cannot bring the file back.
  Set<String> _missing = {};

  /// P0-FL-59e · whose weights, measurements and body photos these are. Drawn,
  /// read and written only while this is the member signed in.
  String? _owner = _signedIn;

  /// Bumped by every load and every account change; a late answer is dropped.
  int _loadSeq = 0;

  StreamSubscription<AuthState>? _authSub;

  /// M27 · D-02: a weigh-in, a measurement or a photo saved from another copy
  /// of this screen (one that may be gone: closed, or an account switch
  /// A -> B -> A), or from its sheet, reads this member's progress again
  /// when it lands.
  late final StreamSubscription<void> _landed;

  static String? get _signedIn =>
      Supabase.instance.client.auth.currentUser?.id;

  @override
  void initState() {
    super.initState();
    _tabCtrl = TabController(
        length: 3, vsync: this, initialIndex: widget.initialTab.clamp(0, 2));
    _tabCtrl.addListener(() => setState(() {}));
    WidgetsBinding.instance.addObserver(this);
    _loadData();
    _landed = onLanded(LandedData.progress, () {
      if (mounted) _loadData();
    }, self: this);
    // Heard in a hidden tab too, where nothing is rebuilt. A token refresh is
    // the same member and changes nothing.
    _authSub = Supabase.instance.client.auth.onAuthStateChange.listen(
        (_) => _followAccount(),
        onError: (Object e, StackTrace st) =>
            reportError('ProgressScreen.onAuthStateChange', e, st));
  }

  /// A link to another tab while Progress is open keeps this screen (the
  /// router keys it by path, not by `?tab=`): follow the tab it now names. A
  /// rebuild naming the same tab leaves the member's own choice alone.
  @override
  void didUpdateWidget(covariant ProgressScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialTab != oldWidget.initialTab) {
      _tabCtrl.animateTo(widget.initialTab.clamp(0, 2));
    }
  }

  /// Another member signed in, or this one out: nothing of theirs stays, and
  /// the one signed in now is read for themselves.
  void _followAccount() {
    if (!mounted || _signedIn == _owner) return;
    _loadSeq++;
    // The previous member's pick and refresh are not this one's to wait for.
    _picking = _refreshing = _reopening = null;
    ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
    // The photo source sheet, a filter menu: they go with the member.
    Navigator.of(context).popUntil((r) => r is! PopupRoute);
    setState(() {
      _owner = _signedIn;
      _profile = null;
      _weightLogs = [];
      _latestMeasurements = null;
      _measurementHistory = [];
      _photoLogs = [];
      _photoStreak = 0;
      _galleryUrls = {};
      _frontUrl = _sideUrl = _backUrl = null;
      _photosSignedAt = null;
      _unopened = {};
      _missing = {};
      _photoError = null;
      _reopeningPhotos = false;
      _loadedOnce = false;
      _loading = false;
      _loadFailed = false;
    });
    if (_owner != null) _loadData();
  }

  /// M25 · PS-I4-14: when the photos on screen were signed. Their URLs live
  /// 3600 s and were held for the screen's life, so after an hour in the
  /// background every photo not in the image cache failed to load ("Couldn't
  /// open"). Back in the foreground from [_resignAfter] on (or with the clock
  /// set back before it), the photos — only they — are signed again, as the
  /// chat does (M23 · D-09, `ChatScreen._resignAfter`).
  DateTime? _photosSignedAt;
  // M26 · W4 (REVIEW_W3 F6): the one shared age, not a copy of it.
  static const _resignAfter = signedUrlReSignAfter;
  bool _resigning = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _resignPhotosIfOld();
  }

  Future<void> _resignPhotosIfOld() async {
    final uid = _owner;
    final signedAt = _photosSignedAt;
    if (!mounted || uid == null || signedAt == null || _resigning) return;
    if (_signedIn != uid) return; // [_followAccount] has it
    final age = localNow().difference(signedAt);
    if (!age.isNegative && age < _resignAfter) return;
    // A load that starts meanwhile supersedes this; so does a member change.
    final seq = _loadSeq;
    bool stale() => seq != _loadSeq || _signedIn != uid;
    // REVIEW_W2 F2: so does one already in flight that answers first. Its
    // photo list replaced the one signed here, which is then not shown.
    final logs = _photoLogs;
    // REVIEW_W2b R1: that load may have signed BEFORE the background (its
    // answer delivered at the resume), so once this is released its age is
    // checked again: signed again if old too, else nothing more (no loop).
    var again = false;
    _resigning = true;
    try {
      final photos = await _signPhotos(uid, logs, stale);
      if (photos == null || !mounted || stale()) return;
      if (!identical(logs, _photoLogs)) {
        again = true;
        return;
      }
      // M25 · FIX4 · M25-DI-02 (W45b B1's rule): a re-sign that failed is
      // recorded (above) and does not replace what is shown with "Couldn't
      // load some of your photos", nor make the failed attempt the signing
      // time. A first load that fails still says so ([_load]).
      // M25 · FIX4b · F3 (lead ruling on REVIEW_FIX4 F3: per row): the
      // answer is taken photo by photo ([_keepFailed]). A photo that signed
      // shows its fresh URL; a failed one keeps what is shown for it; the
      // signing time moves only when every photo signed. The coach page
      // differs (cplus-run/mission25/impl/FIX4b/notes.md, lead note 1;
      // M25 · TIDY3, REVIEW_FIX4b R-2).
      setState(() => _showPhotos(
          photos.error == null ? photos : _keepFailed(photos, signedAt)));
    } finally {
      _resigning = false;
      if (again) _resignPhotosIfOld();
    }
  }

  void _showPhotos(_SignedPhotos p) {
    _unopened = p.unopened;
    _missing = p.missing;
    _photoError = p.error;
    _galleryUrls = p.gallery;
    _frontUrl = p.front;
    _sideUrl = p.side;
    _backUrl = p.back;
    _photosSignedAt = p.signedAt;
  }

  /// M25 · FIX4b · F3: a re-sign [p] with failures, photo by photo (a
  /// baseline side, a gallery photo). One that signed shows its fresh URL,
  /// one that is gone shows that (as a load would); one whose signing failed
  /// (`p.unopened`: on its own, or because its request failed) keeps what
  /// is shown for it now. The signing time stays [shownSignedAt], so the
  /// next return tries again. When every photo failed, nothing changes.
  _SignedPhotos _keepFailed(_SignedPhotos p, DateTime shownSignedAt) {
    final failed = p.unopened;
    String? side(String name, String? fresh, String? shown) =>
        failed.contains(name) ? shown : fresh;
    final unopened = {
      for (final k in failed)
        if (_unopened.contains(k)) k
    };
    return (
      front: side('front', p.front, _frontUrl),
      side: side('side', p.side, _sideUrl),
      back: side('back', p.back, _backUrl),
      gallery: {
        ...p.gallery,
        for (final k in failed)
          if (_galleryUrls[k] case final url?) k: url,
      },
      unopened: unopened,
      missing: {
        ...p.missing,
        for (final k in failed)
          if (_missing.contains(k)) k
      },
      error: unopened.isEmpty ? null : _photoError ?? p.error,
      signedAt: shownSignedAt,
    );
  }

  /// The photos' URLs, signed for [uid]: the three baselines and the gallery
  /// photos of [photoLogs]. Not there = no photo (a baseline) or gone (a
  /// logged gallery photo, recorded); any other failure is recorded and kept
  /// in `unopened`. Null once [stale].
  Future<_SignedPhotos?> _signPhotos(String uid,
      List<Map<String, dynamic>> photoLogs, bool Function() stale) async {
    final signedAt = localNow();
    // Signed URLs for onboarding photos (1 hr expiry). Not there = no photo
    // yet; any other failure is recorded and said.
    // Probe EVERY extension the onboarding upload may have written (iOS=heic,
    // web=png/webp), not just one — otherwise a non-jpg photo never shows.
    String? frontUrl, sideUrl, backUrl;
    final unopened = <String>{};
    Object? photoError;
    const exts = ['jpg', 'jpeg', 'png', 'heic', 'webp'];
    // M23 · E-19: every candidate in ONE request (it was up to 15 sequential
    // sign requests on every load), as the coach's page asks (R3-19). Each
    // path is answered on its own: storage-api's "does not exist" answer is
    // no photo there; any other answer for a path is a failure, as before.
    // The request itself failing is a failure for every side.
    // M24 · M23-NF-12: that answer is matched exactly, by the one shared
    // definition ([isMissingSignedUrl]), not by the substring
    // "does not exist" (any message with those words passed for "missing").
    final answers = <String, (String?, Object?)>{};
    Object? requestFailure;
    try {
      final results = await Supabase.instance.client.storage
          .from('progress-photos')
          .createSignedUrlsResult([
        for (final side in const ['front', 'side', 'back'])
          for (final ext in exts) '$uid/$side.$ext',
      ], 3600);
      for (final r in results) {
        if (r is SignedUrlSuccess) {
          answers[r.path] = (r.signedUrl, null);
        } else if (r is SignedUrlFailure && !isMissingSignedUrl(r)) {
          answers[r.path] = (null, StorageException(r.error));
        }
      }
    } catch (e, st) {
      reportError('ProgressScreen.openPhoto', e, st);
      requestFailure = e;
    }
    if (!mounted || stale()) return null;
    var perPathReported = false;
    for (final entry in [
      ('front', (String u) => frontUrl = u),
      ('side',  (String u) => sideUrl  = u),
      ('back',  (String u) => backUrl  = u),
    ]) {
      Object? failure = requestFailure;
      for (final ext in exts) {
        final (url, error) = answers['$uid/${entry.$1}.$ext'] ?? (null, null);
        failure ??= error;
        if (url == null) continue;
        entry.$2(url);
        failure = null;
        break; // found this side — stop trying extensions
      }
      if (failure != null) {
        if (requestFailure == null && !perPathReported) {
          perPathReported = true;
          reportError('ProgressScreen.openPhoto', failure);
        }
        unopened.add(entry.$1);
        photoError ??= failure;
      }
    }

    // M25 · PS-I4-20 (b): the gallery photos in ONE request too (it was one
    // sign request per photo, one after another, on every load), each path
    // answered on its own by the rules above: signed; "does not exist" = the
    // file is gone; anything else = could not be opened. The request itself
    // failing is a failure for every gallery photo, recorded once.
    final galleryUrls = <String, String>{};
    final missing = <String>{};
    final galleryPaths = <String>{};
    for (final log in photoLogs) {
      final path = log['storage_path'] as String?;
      if (path != null && path.isNotEmpty && path.contains('gallery_')) {
        galleryPaths.add(path);
      }
    }
    final galleryAnswers = <String, (String?, Object?)>{};
    Object? galleryFailure;
    if (galleryPaths.isNotEmpty) {
      try {
        final results = await Supabase.instance.client.storage
            .from('progress-photos')
            .createSignedUrlsResult(galleryPaths.toList(), 3600);
        for (final r in results) {
          if (r is SignedUrlSuccess) {
            galleryAnswers[r.path] = (r.signedUrl, null);
          } else if (r is SignedUrlFailure && !isMissingSignedUrl(r)) {
            final e = StorageException(r.error);
            reportError('ProgressScreen.openPhoto', e);
            galleryAnswers[r.path] = (null, e);
          }
        }
      } catch (e, st) {
        reportError('ProgressScreen.openPhoto', e, st);
        galleryFailure = e;
      }
      if (!mounted || stale()) return null;
    }
    for (final path in galleryPaths) {
      final (url, error) = galleryFailure != null
          ? (null, galleryFailure)
          : galleryAnswers[path] ?? (null, null);
      if (url != null) galleryUrls[path] = url;
      if (error != null) unopened.add(path);
      if (url == null && error == null) {
        // Not "no photo yet": its log says it was stored. Not a failure to
        // try again either: the file is gone.
        missing.add(path);
        reportError('ProgressScreen.openPhoto',
            StateError('a logged photo is not in storage'));
      }
      photoError ??= error;
    }
    return (
      front: frontUrl,
      side: sideUrl,
      back: backUrl,
      gallery: galleryUrls,
      unopened: unopened,
      missing: missing,
      error: photoError,
      signedAt: signedAt,
    );
  }

  /// [afterPhotoOf]: a reload after that member's photo was stored. If it
  /// fails, what is on screen stays and the failed refresh is said, with a
  /// Refresh (P0-FL-56a) — the photo IS saved, and "Could not load your
  /// progress" in its place hid both facts.
  /// M32 · M27R · B3b-F8: settles when the newest [_loadData] has; a
  /// [_refresh] whose own load was superseded waits for it.
  Future<void>? _loadOut;

  Future<void> _loadData({String? afterPhotoOf}) async {
    if (!mounted) return;
    if (_signedIn != _owner) return _followAccount();
    final settled = Completer<void>();
    _loadOut = settled.future;
    try {
      await _loadDataFor(afterPhotoOf: afterPhotoOf);
    } finally {
      settled.complete();
    }
  }

  Future<void> _loadDataFor({String? afterPhotoOf}) async {
    final uid = _owner;
    final seq = ++_loadSeq;
    bool stale() => seq != _loadSeq || _signedIn != uid;
    // With nothing loaded there is nothing to keep up meanwhile: a retry that
    // drew the (empty) tabs said "Log your first weight" until it answered.
    setState(() {
      _loadFailed = false;
      _loading = !_loadedOnce && uid != null;
    });
    if (uid == null) return;
    try {
      final profile = await Supabase.instance.client
          .from('user_profiles')
          .select('weight_kg, weight_goal_kg, height_cm')
          .eq('id', uid).maybeSingle();
      if (!mounted || stale()) return;

      final logs = await Supabase.instance.client
          .from('weight_logs')
          .select()
          .eq('user_id', uid)
          .order('logged_at', ascending: false)
          .limit(30);
      if (!mounted || stale()) return;

      // The LATEST 24, oldest first (the chart's order). Ascending with
      // `limit(24)` kept the first 24 ever, and `.last` of those was taken as
      // "latest": from the 25th entry on, the latest values, "Updated…", the
      // waist chart and the comparison froze on the 24th, and a new log never
      // appeared (#76 fixed the weight and photo reads on this screen).
      final measurementRows = await Supabase.instance.client
          .from('body_measurements')
          .select()
          .eq('user_id', uid)
          .order('logged_at', ascending: false)
          .limit(24);
      if (!mounted || stale()) return;
      // M25 · NUM-05: each `*_cm` value read once, here, as a finite number
      // or none (numeric(5,1) can hold NaN/±Infinity, sent as strings: the
      // `as num` reads below threw building the tab and the sheet's prefill).
      // A value that is not one is no value — each reader's missing path —
      // and is recorded once per load with its row.
      final measurementHistory = [
        for (final r in List<Map<String, dynamic>>.from(measurementRows as List)
            .reversed)
          _finiteMeasurementsOf(r),
      ];
      // M18 · NP-9: each measurement's latest KNOWN value. The newest row
      // alone blanked any measurement left out of the last log ("Hips -- cm",
      // its insight gone, the next sheet's field empty) although an older row
      // has it. The newest row's own fields (`logged_at`, …) stay its.
      final measurements = latestKnownMeasurements(measurementHistory);

      final photoLogs = await Supabase.instance.client
          .from('progress_photo_logs')
          .select()
          .eq('user_id', uid)
          .order('logged_at', ascending: false)
          .limit(10);
      if (!mounted || stale()) return;
      final photoStreak = await _readPhotoStreak(uid);
      if (!mounted || stale()) return;

      final photos = await _signPhotos(
          uid, List<Map<String, dynamic>>.from(photoLogs as List), stale);
      if (photos == null || !mounted || stale()) return;

      {
        setState(() {
          _showPhotos(photos);
          _loadedOnce = true;
          _profile = profile;
          // M24 · M23-NF-04: `weight_kg` is numeric(5,2) and can hold NaN,
          // sent as the string "NaN"; every reader below cast it `as num` and
          // the Weight tab threw. A weigh-in whose weight is not a finite
          // number is left out, as WEEKLY AVG already left out one without a
          // number (M15), and is reported; the rest carry the number read.
          _weightLogs = [
            for (final l in List<Map<String, dynamic>>.from(logs))
              if (finiteNumberOrNull(
                      l['weight_kg'], 'weight_logs.weight_kg ${l['id']}')
                  case final kg?)
                {...l, 'weight_kg': kg},
          ];
          _latestMeasurements = measurements;
          _measurementHistory = List<Map<String, dynamic>>.from(measurementHistory);
          _photoLogs = List<Map<String, dynamic>>.from(photoLogs);
          _photoStreak = photoStreak;
          _loading  = false;
        });
      }
    } catch (e, st) {
      reportError('ProgressScreen._loadData', e, st);
      if (!mounted || stale()) return; // not the signed-in member's failure to be told
      if (_loadedOnce) {
        // What is shown stays; the refresh that failed is said.
        final failed = couldntMessage('refresh your progress', e);
        _say(afterPhotoOf == null ? failed : 'Your photo is saved. $failed',
            action: SnackBarAction(
                label: 'Refresh',
                onPressed: () =>
                    _refresh(uid, afterPhotoOf: afterPhotoOf)));
        return;
      }
      setState(() { _loading = false; _loadFailed = true; });
    }
  }

  /// M17 · CN-6 · the photo streak was counted over the gallery's 10 newest
  /// rows: a member who logs the three angles a day could not pass 4 days.
  /// The days are read here, newest first, a page at a time, until the run of
  /// days has ended inside what was read. A failed read fails the load, as
  /// the other reads do (never a 0 standing in for "unknown").
  Future<int> _readPhotoStreak(String uid) async {
    const page = 200;
    final rows = <Map<String, dynamic>>[];
    List<Object?>? previous;
    for (var from = 0;; from += page) {
      final got = List<Map<String, dynamic>>.from(await Supabase.instance.client
          .from('progress_photo_logs')
          // Only `logged_at`: the table has no `created_at` (migrations 000,
          // 003), and asking for one failed the whole load (review of CN-6).
          .select('logged_at')
          .eq('user_id', uid)
          // `id` breaks ties, so a page boundary between rows of the same
          // instant neither skips nor repeats one; rows with no time last.
          .order('logged_at', ascending: false, nullsFirst: false)
          .order('id')
          .range(from, from + page - 1) as List);
      // M24 · REVIEW_W W-R3: a server that answers a later offset with the
      // page before it is read again and again, without end (readAllRows's
      // guard, by the selected column: `id` is not read, see above). Two
      // full pages of the same times would need 400 photos at one instant.
      if (got.length == page) {
        final times = [for (final r in got) r['logged_at']];
        if (previous != null && listEquals(times, previous)) {
          throw StateError('paged read did not advance: the page at offset '
              '$from repeats the one before it');
        }
        previous = times;
      }
      rows.addAll(got);
      final streak = photoStreakDays(rows);
      if (got.length < page || streak == 0) return streak;
      // The run is over once a day older than its first day has been read.
      final now = DateTime.now();
      final first = DateTime(now.year, now.month, now.day - (streak - 1));
      final oldest = _photoDay(got.last);
      if (oldest != null && oldest.isBefore(first)) return streak;
    }
  }

  /// The reopen that set [_reopeningPhotos]; an account change drops it.
  Object? _reopening;

  /// Asks again for the photos that could not be opened. Busy-aware.
  Future<void> _reopenPhotos() async {
    if (_reopeningPhotos) return;
    final mine = _reopening = Object();
    setState(() => _reopeningPhotos = true);
    await _loadData();
    // M33 · PK-5 · D8 (B3b-F8 class, `_refresh`'s pattern): a newer load (a
    // landed signal's) may have superseded this one; busy until the newest
    // has settled too.
    for (var out = _loadOut; out != null;) {
      await out;
      if (identical(out, _loadOut)) break;
      out = _loadOut;
    }
    // Only the reopen that set the flag clears it (A -> B -> A: B's switch
    // cleared it, and A's new reopen is not this one's to end).
    if (mounted && identical(_reopening, mine)) {
      _reopening = null;
      setState(() => _reopeningPhotos = false);
    }
  }

  bool _isSignedIn(String uid) =>
      Supabase.instance.client.auth.currentUser?.id == uid;

  /// The Refresh that is loading: another one does nothing until it is done.
  Object? _refreshing;

  /// The failed-refresh notice's Refresh, for the member it was said to.
  Future<void> _refresh(String uid, {String? afterPhotoOf}) async {
    if (!mounted) return;
    if (!_isSignedIn(uid)) {
      reportError('progress.photo.refresh.identity',
          StateError('the member changed before a refresh'));
      _followAccount();
      return;
    }
    if (_refreshing != null) return;
    final mine = _refreshing = Object();
    try {
      await _loadData(afterPhotoOf: afterPhotoOf);
      // M32 · M27R · B3b-F8 (REVIEW_B3 F2's pattern): a newer load (a landed
      // signal's) may have superseded this one; another Refresh does nothing
      // until the newest has settled too.
      for (var out = _loadOut; out != null;) {
        await out;
        if (identical(out, _loadOut)) break;
        out = _loadOut;
      }
    } finally {
      if (identical(_refreshing, mine)) _refreshing = null;
    }
  }

  double get _currentWeightKg {
    if (_weightLogs.isNotEmpty) {
      return ((_weightLogs.first['weight_kg']) as num).toDouble();
    }
    // M23 · M22-N1: the profile's numeric columns can hold NaN/±Infinity (sent
    // as strings); `as num` threw while drawing. Read as missing, i.e. 0, as a
    // null always was.
    return finiteNumberOrNull(_profile?['weight_kg'], 'user_profiles.weight_kg') ??
        0;
  }

  double get _goalWeightKg =>
      finiteNumberOrNull(
          _profile?['weight_goal_kg'], 'user_profiles.weight_goal_kg') ??
      0;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authSub?.cancel();
    _landed.cancel();
    _tabCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final changed = _signedIn != _owner;
    // Never drawn for anyone else, however late the change is heard of.
    if (changed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _followAccount());
    }
    final owner = _owner;
    // Bound into each button: the member it was drawn for.
    VoidCallback of(VoidCallback act) => () {
          if (owner == _owner && _signedIn == owner) return act();
          reportError('ProgressScreen.identity',
              StateError('a button: the signed-in account changed'));
          _followAccount();
        };
    return AppScaffold(
      title: 'PERFORMANCE',
      body: !changed && _owner == null
          // Signed out: nothing is known, and "No entries yet" is a claim.
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text("You're signed out — sign in again to see your "
                    'progress.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _C.onSurfaceVar, fontSize: 15))))
          : _loading || changed
          ? const Center(child: CircularProgressIndicator(color: _C.primary))
          : _loadFailed
          // NOT three empty states. The screen knows nothing about this
          // client's history, so it says that and offers a retry instead of
          // telling them to log their first weight.
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.cloud_off_rounded,
                      color: Color(0xFFFFB4AB), size: 40),
                  const SizedBox(height: 14),
                  // Follows the `Could not load [noun]` pattern this
                  // repository renders in fifteen files.
                  const Text('Could not load your progress',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: Color(0xFFFFB4AB),
                          fontSize: 15,
                          fontWeight: FontWeight.w600)),
                  const SizedBox(height: 14),
                  Semantics(
                    button: true,
                    child: GestureDetector(
                      onTap: _loadData,
                      behavior: HitTestBehavior.opaque,
                      child: Container(
                        constraints:
                            const BoxConstraints(minWidth: 44, minHeight: 44),
                        alignment: Alignment.center,
                        padding: const EdgeInsets.symmetric(horizontal: 18),
                        decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.05),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12))),
                        // The package's own label, 16 declarations.
                        child: const Text('Try again',
                            style: TextStyle(
                                color: _C.onSurface,
                                fontSize: 13,
                                fontWeight: FontWeight.w700)),
                      ),
                    ),
                  ),
                ]),
              ),
            )
          : Column(
              children: [
                // ── Tab bar ──
                Container(
                  margin: const EdgeInsets.fromLTRB(20, 16, 20, 0),
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: _C.surfaceContainer.withValues(alpha: 0.6),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: _C.outlineVar.withValues(alpha: 0.3)),
                  ),
                  // UX-14: three equal tabs while every label fits its third
                  // (normal text, as before); otherwise each tab is as wide
                  // as its label and the bar scrolls sideways, so a label is
                  // never cut, broken mid-word or shrunk. Each tab is a
                  // button, selected when shown, at least 44 dp tall.
                  child: LayoutBuilder(builder: (boxCtx, box) {
                    const labels = ['Weight', 'Measurements', 'Photos'];
                    TextStyle style(bool active) => TextStyle(
                      color: active ? _C.onPrimary : _C.outline,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.5,
                    );
                    final even = labels.every((l) =>
                        lineWidth(boxCtx, l, style(true)) + 16 <=
                            box.maxWidth / 3);
                    Widget tab(int i) {
                      final active = _tabCtrl.index == i;
                      return MergeSemantics(child: Semantics(
                        button: true,
                        selected: active,
                        child: GestureDetector(
                          onTap: () => _tabCtrl.animateTo(i),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 250),
                            constraints: const BoxConstraints(minHeight: 44),
                            padding: EdgeInsets.symmetric(
                                vertical: 8, horizontal: even ? 0 : 16),
                            decoration: BoxDecoration(
                              color: active ? _C.primaryContainer : Colors.transparent,
                              borderRadius: BorderRadius.circular(10),
                              boxShadow: active ? [
                                const BoxShadow(color: Color(0x44842BD2), blurRadius: 10)
                              ] : null,
                            ),
                            alignment: Alignment.center,
                            child: Text(labels[i], style: style(active)),
                          ),
                        ),
                      ));
                    }
                    if (even) {
                      return Row(children: [
                        for (var i = 0; i < labels.length; i++)
                          Expanded(child: tab(i)),
                      ]);
                    }
                    return SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(children: [
                        for (var i = 0; i < labels.length; i++) tab(i),
                      ]),
                    );
                  }),
                ),
                const SizedBox(height: 8),

                // ── Tab content ──
                Expanded(
                  child: TabBarView(
                    controller: _tabCtrl,
                    children: [
                      _WeightTab(
                        currentKg: _currentWeightKg,
                        goalKg: _goalWeightKg,
                        logs: _weightLogs,
                        onLogWeight: of(() => _showLogWeightSheet(context)),
                      ),
                      _MeasurementsTab(
                        measurements: _latestMeasurements,
                        history: _measurementHistory,
                        frontPhotoUrl: _frontUrl,
                        // Filled from the photo logs newest first, so the
                        // latest is the first of them, not the last.
                        latestGalleryUrl: _latestGalleryUrl,
                        latestGalleryLog: _latestGalleryLog,
                        frontUnopened: _unopened.contains('front'),
                        latestUnopened: _latestUnopened,
                        latestMissing: _missing.contains(_latestGalleryPath),
                        onLog: of(() => _showLogMeasurementSheet(context)),
                      ),
                      _PhotosTab(
                        frontUrl: _frontUrl,
                        sideUrl: _sideUrl,
                        backUrl: _backUrl,
                        photoLogs: _photoLogs,
                        photoStreak: _photoStreak,
                        galleryUrls: _galleryUrls,
                        unopened: _unopened,
                        missing: _missing,
                        photoError: _photoError,
                        reopening: _reopeningPhotos,
                        onReopen: _reopenPhotos,
                        onRefresh: _loadData,
                        onAddPhoto: of(() => _pickAndUploadPhoto(context)),
                        onSetBaseline: (side) =>
                            of(() => _setBaselinePhoto(context, side))(),
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }

  /// The newest photo log's path, when it is a gallery photo.
  String? get _latestGalleryPath {
    for (final log in _photoLogs) {
      final path = log['storage_path'] as String?;
      if (path != null && path.contains('gallery_')) return path;
    }
    return null;
  }

  /// "Today" is the newest photo or nothing: an older one in its place, when
  /// the newest could not be opened, was shown as today's.
  String? get _latestGalleryUrl => _galleryUrls[_latestGalleryPath];

  /// M19 · NP-10: the newest gallery photo's row: its own date is the one
  /// under it in Visual Comparison.
  Map<String, dynamic>? get _latestGalleryLog {
    for (final log in _photoLogs) {
      final path = log['storage_path'] as String?;
      if (path != null && path.contains('gallery_')) return log;
    }
    return null;
  }

  bool get _latestUnopened {
    final path = _latestGalleryPath;
    return path == null
        ? _unopened.contains('front')
        : _unopened.contains(path);
  }

  void _showLogWeightSheet(BuildContext context) {
    if (_signedIn != _owner) return _followAccount();
    // Made now, for this member: the builder runs at the next frame.
    final sheet = LogWeightSheet(
      owner: _owner,
      initialKg: _currentWeightKg,
      onSaved: _loadData,
      page: this,
    );
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => sheet,
    );
  }

  void _showLogMeasurementSheet(BuildContext context) {
    if (_signedIn != _owner) return _followAccount();
    final sheet = LogMeasurementSheet(
      owner: _owner,
      initial: _latestMeasurements,
      onSaved: _loadData,
      page: this,
    );
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => sheet,
    );
  }

  void _say(String message, {SnackBarAction? action}) {
    if (!mounted) return;
    // A SnackBar is a live region on its own. One with an action would stay
    // until it is pressed; it must not hold up the notices after it.
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: Duration(seconds: action == null ? 6 : 10),
        persist: false,
        action: action,
        content: Text(message)));
  }

  /// Source sheet → picker → read in flight: a second tap opens nothing (this
  /// member's: the next one's does not wait for it).
  Object? _picking;

  /// P0-FL-56a · one photo, picked and read, with the member it belongs to.
  /// Null is the person cancelling (silent: legitimate absence) or a failure
  /// that was recorded and said here. The picker call was unguarded: a denied
  /// permission or a missing camera was an uncaught error and the button did
  /// nothing.
  Future<({XFile file, Uint8List bytes, String uid})?> _pickPhoto(String origin,
      {bool webUsesGallery = false}) async {
    if (_picking != null) return null;
    final mine = _picking = Object();
    try {
      final auth = Supabase.instance.client.auth;
      // The member whose screen this is, not whoever is signed in by now.
      final uid = _owner;
      if (auth.currentUser?.id != uid) {
        reportError('$origin.identity',
            StateError('the member changed before a pick'));
        _followAccount();
        return null;
      }
      var source = await _showPhotoSourceSheet();
      if (source == null) return null;
      if (auth.currentUser?.id != uid) {
        reportError('$origin.identity',
            StateError('the member changed before a pick'));
        _followAccount();
        return null;
      }
      if (uid == null) {
        reportError('$origin.signedOut', StateError('no session'));
        _say("You're signed out — sign in again to add your photo.");
        return null;
      }
      // The browser can't open a native camera — fall back to the file picker.
      if (webUsesGallery && kIsWeb && source == ImageSource.camera) {
        source = ImageSource.gallery;
      }
      final XFile? file;
      try {
        file = await ImagePicker().pickImage(source: source, imageQuality: 85);
      } catch (e, st) {
        reportError('$origin.pick.${source.name}', e, st);
        if (auth.currentUser?.id != uid) return null; // theirs, not said
        final camera = source == ImageSource.camera;
        final what = camera ? 'camera' : 'photos';
        // image_picker's permission codes end `_access_denied`.
        _say(e is PlatformException && e.code.endsWith('_access_denied')
            ? "Couldn't open your $what — allow ${camera ? 'camera' : 'photo'} "
                'access in Settings, then try again.'
            : couldntMessage('open your $what', e));
        return null;
      }
      if (file == null) return null;
      final Uint8List bytes;
      try {
        bytes = await file.readAsBytes();
      } catch (e, st) {
        reportError('$origin.read', e, st);
        if (auth.currentUser?.id != uid) return null; // theirs, not said
        _say(couldntMessage('use that photo', e));
        return null;
      }
      // Another member signed in meanwhile: their folder never receives this
      // member's photo.
      if (auth.currentUser?.id != uid) {
        reportError('$origin.identity',
            StateError('the member changed during a pick'));
        return null;
      }
      return (file: file, bytes: bytes, uid: uid);
    } finally {
      if (identical(_picking, mine)) _picking = null;
    }
  }

  /// Best effort: a failed award never turns the saved photo into a failure.
  Future<void> _awardCheckinPoints(String uid) async {
    try {
      await ScoreService(forUid: uid).addCheckinPoints();
    } catch (e, st) {
      reportError('progress.photo.points', e, st);
    }
  }

  Future<void> _pickAndUploadPhoto(BuildContext context) async {
    final photo = await _pickPhoto('progress.photo');
    if (photo == null) return;
    final uid = photo.uid;
    var step = 'upload';
    try {
      // M17 · CN-7 · was `file.path.split('.').last` and `image/$ext`: a path
      // with no extension (on web, a `blob:` URL) became the "extension", its
      // type did not parse and the photo was not stored; a .jpg went up as
      // `image/jpg`. As the baseline upload below: the file's name, then its
      // type, else jpg.
      final ext = pickedPhotoExt(photo.file);
      final ts = DateTime.now().millisecondsSinceEpoch;
      final storagePath = '$uid/gallery_${ts}.$ext';
      await Supabase.instance.client.storage
          .from('progress-photos')
          .uploadBinary(storagePath, photo.bytes,
            fileOptions: FileOptions(contentType: photoMimeOf(ext), upsert: false));
      step = 'save';
      if (!_isSignedIn(uid)) {
        reportError('progress.photo.identity',
            StateError('the member changed while a photo was stored'));
        return;
      }
      // Every progress log's `logged_at` is timestamptz and goes out as a UTC
      // instant. Local time with no zone is read by Postgres as UTC, so the
      // dates and times this screen converts back (`toLocal`) were shifted by
      // the user's offset: a 01:00 weigh-in in New York read as the day before,
      // a 21:00 one in Sydney as tomorrow, and "Updated 5h ago" just after.
      await Supabase.instance.client.from('progress_photo_logs').insert({
        'user_id': uid,
        'storage_path': storagePath,
        'side': 'gallery',
        'logged_at': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (e, st) {
      reportError('progress.photo.$step', e, st);
      // Another member is never told about this one's photo.
      if (_isSignedIn(uid)) _say(couldntMessage('save your photo', e));
      return;
    }
    // Both read the session: the points would be B's for A's photo.
    if (!_isSignedIn(uid)) {
      reportError('progress.photo.identity',
          StateError('the member changed while a photo was stored'));
      return;
    }
    unawaited(_awardCheckinPoints(uid));
    unawaited(ScoreEngine(forUid: uid).progressPhotos());
    // M27 · D-02: the other copies read again; this one does here (if it is
    // still open).
    sayLanded(LandedData.progress, uid, from: this);
    _loadData(afterPhotoOf: uid);
  }

  // Sets one of the baseline (start) photos — front / side / back — writing to
  // the SAME `<uid>/<side>.<ext>` path the onboarding step uses, so it shows in
  // the Comparison Tool here and in the coach's client view.
  Future<void> _setBaselinePhoto(BuildContext context, String side) async {
    final photo = await _pickPhoto('progress.baseline', webUsesGallery: true);
    if (photo == null) return;
    final uid = photo.uid;
    Object? cleanupError;
    try {
      final ext = pickedPhotoExt(photo.file);
      final mime = photoMimeOf(ext);
      final storage = Supabase.instance.client.storage.from('progress-photos');
      // Upload first, then clear other-extension copies (QAX-COR-07): the
      // bucket grants the owner UPDATE (migration 029), so upsert replaces in
      // place and a failed upload can no longer delete the existing photo.
      await replaceBaselinePhoto(
        uid: uid, side: side, ext: ext,
        upload: (path) => storage.uploadBinary(path, photo.bytes,
            fileOptions: FileOptions(contentType: mime, upsert: true)),
        remove: (paths) async {
          // Once someone else is signed in, this member's folder looks empty
          // to them: nothing is asked as them, and an unchecked leftover is a
          // cleanup failure.
          void requireUploader() {
            if (!_isSignedIn(uid)) {
              throw StateError('earlier baseline photos could not be cleaned '
                  'up: their owner is no longer signed in');
            }
          }

          requireUploader();
          await storage.remove(paths);
          requireUploader();
          // `remove` does not throw for a copy it could not delete, and an
          // empty answer is normal (there was no other copy). Look: a copy
          // still there can be the one this screen finds first.
          final left = await storage.list(
              path: uid, searchOptions: SearchOptions(search: '$side.'));
          requireUploader();
          if (left.any((o) => paths.contains('$uid/${o.name}'))) {
            throw StateError('an earlier baseline photo is still in storage');
          }
        },
        onCleanupError: (e, s) {
          cleanupError = e;
          reportError('ProgressScreen._setBaselinePhoto.cleanup', e, s);
        },
      );
    } catch (e, st) {
      reportError('progress.baseline.upload', e, st);
      if (_isSignedIn(uid)) _say(couldntMessage('update your $side photo', e));
      return;
    }
    if (!_isSignedIn(uid)) {
      reportError('progress.baseline.identity',
          StateError('the member changed while a photo was stored'));
      return;
    }
    final name = '${side[0].toUpperCase()}${side.substring(1)}';
    final stale = cleanupError;
    _say(stale == null
        ? '$name photo updated'
        : '$name photo saved. '
            '${couldntMessage('remove the earlier one, so it may still show', stale)}');
    // M27 · D-02: as after a gallery photo (above).
    sayLanded(LandedData.progress, uid, from: this);
    _loadData(afterPhotoOf: uid);
  }

  // The picked photo's extension and MIME type (`pickedPhotoExt`,
  // `photoMimeOf`) were `_photoExt` / `_photoMime` here (M17 · CN-7). They are
  // shared from core/utils/photo_file_type.dart, unchanged, so the chat photo
  // send uses the same rule (M24 · PS-I4-02).

  Future<ImageSource?> _showPhotoSourceSheet() {
    return showModalBottomSheet<ImageSource>(
      context: context,
      backgroundColor: _C.surface,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 8),
          Container(width: 36, height: 4,
            decoration: BoxDecoration(color: _C.outlineVar,
              borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 12),
          ListTile(
            leading: Icon(Icons.camera_alt_outlined, color: _C.primary),
            title: Text('Take Photo', style: TextStyle(color: _C.onSurface)),
            onTap: () => Navigator.pop(context, ImageSource.camera)),
          ListTile(
            leading: Icon(Icons.photo_library_outlined, color: _C.primary),
            title: Text('Choose from Gallery', style: TextStyle(color: _C.onSurface)),
            onTap: () => Navigator.pop(context, ImageSource.gallery)),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }
}

// ── Weight Tab ────────────────────────────────────────────────────────────────
class _WeightTab extends StatelessWidget {
  final double currentKg;
  final double goalKg;
  final List<Map<String, dynamic>> logs;
  final VoidCallback onLogWeight;
  const _WeightTab({
    required this.currentKg, required this.goalKg,
    required this.logs, required this.onLogWeight,
  });

  double get _delta {
    if (logs.length < 2) return 0;
    final prev = (logs[1]['weight_kg'] as num).toDouble();
    return currentKg - prev;
  }

  String _fmtDate(String iso) {
    final d = DateTime.parse(iso).toLocal();
    final now = DateTime.now();
    if (d.year == now.year && d.month == now.month && d.day == now.day) {
      return 'Today, ${d.hour.toString().padLeft(2,'0')}:${d.minute.toString().padLeft(2,'0')}';
    }
    return '${_month(d.month)} ${d.day}, ${d.year}';
  }

  String _month(int m) => const ['','Jan','Feb','Mar','Apr','May','Jun',
      'Jul','Aug','Sep','Oct','Nov','Dec'][m];

  @override
  Widget build(BuildContext context) {
    final remaining = (currentKg - goalKg).abs();
    final weeklyAvg = weeklyAverageKg(logs, DateTime.now());
    final delta = _delta;

    return Stack(
      children: [
        SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 120),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [

              // Current weight card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: _C.glassCard,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0x0DFFFFFF)),
                ),
                child: Column(
                  children: [
                    const Text('CURRENT WEIGHT',
                      style: TextStyle(color: _C.primary, fontSize: 10,
                        fontWeight: FontWeight.w700, letterSpacing: 2)),
                    const SizedBox(height: 8),
                    // UX-14: on one baseline when it fits, else stacked.
                    _FigureWithUnit(
                      figure: currentKg > 0 ? currentKg.toStringAsFixed(1) : '--',
                      unit: 'kg',
                      figureStyle: const TextStyle(color: _C.onSurface, fontSize: 56,
                        fontWeight: FontWeight.w800, letterSpacing: -2)),
                    const SizedBox(height: 12),
                    if (logs.length >= 2)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                      decoration: BoxDecoration(
                        color: _C.tertiary.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(delta <= 0 ? Icons.trending_down : Icons.trending_up,
                            color: delta <= 0 ? _C.tertiary : _C.error, size: 16),
                          const SizedBox(width: 6),
                          // UX-14: Text.rich, not RichText: RichText ignores
                          // the member's text size. It wraps when it must.
                          Flexible(child: Text.rich(
                            TextSpan(children: [
                              TextSpan(
                                text: '${delta > 0 ? '+' : ''}${delta.toStringAsFixed(1)} kg',
                                style: TextStyle(
                                  color: delta <= 0 ? _C.tertiary : _C.error,
                                  fontWeight: FontWeight.w700, fontSize: 13)),
                              TextSpan(text: ' since last entry',
                                style: TextStyle(color: _C.outline.withValues(alpha: 0.8),
                                  fontSize: 13)),
                            ]),
                          )),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),

              // Weight history chart. UX-14: a Wrap, so the two stay on one
              // row where they fit and stack where they do not.
              SpreadWrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12, runSpacing: 4,
                children: [
                  const Text('Weight History',
                    style: TextStyle(color: _C.onSurface, fontSize: 20,
                      fontWeight: FontWeight.w700)),
                  Text('Last ${logs.length} ${logs.length == 1 ? 'Entry' : 'Entries'}',
                    style: const TextStyle(color: _C.primary, fontSize: 11,
                      fontWeight: FontWeight.w600, letterSpacing: 1)),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                height: 180,
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                decoration: BoxDecoration(
                  color: _C.glassCard,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0x0DFFFFFF)),
                ),
                child: logs.isEmpty
                  ? const Center(
                      child: Text('Log your first weight to see your chart',
                        style: TextStyle(color: _C.outline, fontSize: 13)))
                  : Column(
                      children: [
                        Expanded(
                          child: CustomPaint(
                            size: Size.infinite,
                            // `logs` is newest first, for the list below; a
                            // chart reads left to right, oldest to latest, and
                            // ends on the latest weigh-in.
                            painter: _WeightChartPainter(
                                logs: logs.reversed.toList()),
                          ),
                        ),
                        const SizedBox(height: 8),
                        _ChartDateLabels(
                          labels: _chartLabels(logs.reversed.toList()),
                          style: TextStyle(
                            color: _C.outline.withValues(alpha: 0.5),
                            fontSize: 9, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 8),
                      ],
                    ),
              ),
              const SizedBox(height: 20),

              // Stats grid
              Row(children: [
                Expanded(child: _StatCard(
                  label: 'GOAL',
                  value: goalKg > 0 ? goalKg.toStringAsFixed(1) : '--',
                  unit: 'kg', color: _C.primary)),
                const SizedBox(width: 12),
                Expanded(child: _StatCard(
                  label: 'REMAINING',
                  value: (currentKg > 0 && goalKg > 0) ? remaining.toStringAsFixed(1) : '--',
                  unit: 'kg', color: _C.tertiary, highlight: true)),
                const SizedBox(width: 12),
                Expanded(child: _StatCard(
                  label: 'WEEKLY AVG',
                  value: weeklyAvg != null ? weeklyAvg.toStringAsFixed(1) : '--',
                  unit: 'kg', color: _C.secondary)),
              ]),
              const SizedBox(height: 24),

              // Recent history (UX-14: a Wrap, as Weight History)
              const SpreadWrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12, runSpacing: 4,
                children: [
                  Text('Recent History',
                    style: TextStyle(color: _C.onSurface, fontSize: 20,
                      fontWeight: FontWeight.w700)),
                  Text('View All',
                    style: TextStyle(color: _C.primary, fontSize: 13,
                      fontWeight: FontWeight.w600)),
                ],
              ),
              const SizedBox(height: 12),
              if (logs.isEmpty)
                const Center(
                  child: Text('No entries yet — tap + to log your weight',
                    style: TextStyle(color: _C.outline, fontSize: 13)))
              else
                ...logs.take(10).toList().asMap().entries.map((e) => _HistoryRow(
                  weight: '${(e.value['weight_kg'] as num).toStringAsFixed(1)} kg',
                  date: _fmtDate(e.value['logged_at'] as String),
                  isToday: e.key == 0,
                )),
            ],
          ),
        ),

        // FAB
        Positioned(
          bottom: 110, right: 16,
          child: _ProgressFab(onTap: onLogWeight),
        ),
      ],
    );
  }
}

/// "WEEKLY AVG": the mean of the weigh-ins logged in the seven days up to
/// [now], or null (drawn "--") when there are none.
///
/// M15: it was the mean of the last seven ENTRIES whatever their dates, or the
/// current weight when there were fewer than seven: three weigh-ins this week
/// showed only the latest, and seven spread over two months were "weekly".
@visibleForTesting
double? weeklyAverageKg(List<Map<String, dynamic>> logs, DateTime now) {
  final from = now.subtract(const Duration(days: 7));
  final week = <double>[
    for (final l in logs)
      if (DateTime.tryParse('${l['logged_at']}') case final at?
          when at.isAfter(from) && l['weight_kg'] is num)
        (l['weight_kg'] as num).toDouble(),
  ];
  if (week.isEmpty) return null;
  return week.reduce((a, b) => a + b) / week.length;
}

List<String> _chartLabels(List<Map<String, dynamic>> logs) {
  if (logs.isEmpty) return [];
  final indices = [logs.length - 1, (logs.length * 2 ~/ 3), (logs.length ~/ 3), 0]
      .where((i) => i >= 0 && i < logs.length).toSet().toList()..sort();
  return indices.map((i) {
    final d = DateTime.parse(logs[i]['logged_at'] as String).toLocal();
    return '${_monthShort(d.month)} ${d.day}';
  }).toList();
}

String _monthShort(int m) => const ['','Jan','Feb','Mar','Apr','May','Jun',
    'Jul','Aug','Sep','Oct','Nov','Dec'][m];

// ── Measurements Tab ──────────────────────────────────────────────────────────
class _MeasurementsTab extends StatelessWidget {
  final Map<String, dynamic>? measurements;
  final List<Map<String, dynamic>> history;
  final String? frontPhotoUrl;
  final String? latestGalleryUrl;
  final Map<String, dynamic>? latestGalleryLog;
  final bool frontUnopened, latestUnopened, latestMissing;
  final VoidCallback onLog;
  const _MeasurementsTab({
    this.measurements,
    required this.history,
    this.frontPhotoUrl,
    this.latestGalleryUrl,
    this.latestGalleryLog,
    this.frontUnopened = false,
    this.latestUnopened = false,
    this.latestMissing = false,
    required this.onLog,
  });

  /// M19 · NP-10: the words under the latest photo. It always said "Today":
  /// for an older gallery photo, and for the Start photo standing in when
  /// there is no gallery photo. "Today" is now a photo logged today; an older
  /// one shows its own date, as its gallery card does; the Start photo says
  /// "Start". With no photo at all, as before.
  String _latestLabel() {
    final log = latestGalleryLog;
    if (log == null) {
      return frontPhotoUrl != null || frontUnopened ? 'Start' : 'Today';
    }
    final day = _photoDay(log);
    if (day == null) return '—';
    final now = DateTime.now();
    if (day == DateTime(now.year, now.month, now.day)) return 'Today';
    return '${_monthShort(day.month)} ${day.day}, ${day.year}';
  }

  List<Widget> _buildHealthInsights() {
    final waist = (measurements?['waist_cm'] as num?)?.toDouble();
    final hips  = (measurements?['hips_cm']  as num?)?.toDouble();
    final chest = (measurements?['chest_cm'] as num?)?.toDouble();

    final insights = <Widget>[];

    if (waist != null && hips != null && hips > 0) {
      final whr = waist / hips;
      final whrLabel = whr.toStringAsFixed(2);
      final isHealthy = whr <= 0.85;
      insights.add(_InsightRow(
        icon: isHealthy ? Icons.check_circle_outline : Icons.warning_amber_outlined,
        color: isHealthy ? _C.tertiary : _C.error,
        text: 'Waist-to-hip ratio: $whrLabel — ${isHealthy ? 'within healthy athletic range (≤0.85).' : 'above recommended range. Reducing waist can improve this.'}',
      ));
      insights.add(const SizedBox(height: 8));
    }

    if (history.length >= 2) {
      final firstWaist = (history.first['waist_cm'] as num?)?.toDouble();
      final lastWaist  = (history.last['waist_cm']  as num?)?.toDouble();
      // M25 · NUM-05: a first waist not above 0 (a legacy 0) is no starting
      // point, as when it is missing (the sheet stores only above 0 cm).
      if (firstWaist != null && lastWaist != null && firstWaist > 0) {
        final change = lastWaist - firstWaist;
        final improving = change < 0;
        insights.add(_InsightRow(
          icon: improving ? Icons.trending_down : Icons.trending_up,
          color: improving ? _C.primary : _C.outline,
          text: improving
            ? 'Waist reduced by ${change.abs().toStringAsFixed(1)} cm since your first measurement. Great progress!'
            : 'Waist has changed by +${change.toStringAsFixed(1)} cm. Focus on nutrition and cardio to see reduction.',
        ));
        insights.add(const SizedBox(height: 8));
      }
    }

    if (chest != null && waist != null && waist > 0) {
      final ratio = chest / waist;
      insights.add(_InsightRow(
        icon: Icons.straighten_outlined,
        color: _C.secondary,
        text: 'Chest-to-waist ratio: ${ratio.toStringAsFixed(2)}. ${ratio >= 1.2 ? 'Good hourglass proportion.' : 'Keep building upper body strength to improve this ratio.'}',
      ));
      insights.add(const SizedBox(height: 8));
    }

    if (insights.isEmpty) {
      insights.add(const _InsightRow(
        icon: Icons.info_outline,
        color: _C.outline,
        text: 'Log at least two measurements to see personalised health insights.',
      ));
    }

    return insights;
  }

  String _updatedAgo() {
    final raw = measurements?['logged_at'] as String?;
    if (raw == null) return 'No entries yet';
    final dt = DateTime.tryParse(raw);
    if (dt == null) return '';
    final diff = DateTime.now().difference(dt.toLocal());
    if (diff.inDays >= 1) return 'Updated ${diff.inDays}d ago';
    if (diff.inHours >= 1) return 'Updated ${diff.inHours}h ago';
    return 'Updated just now';
  }

  @override
  Widget build(BuildContext context) {
    String _v(String key) {
      final v = measurements?[key];
      return v != null ? '${(v as num).toStringAsFixed(1)} cm' : '-- cm';
    }
    final rows = [
      ('Chest',  _v('chest_cm'),  false),
      ('Waist',  _v('waist_cm'),  true),
      ('Hips',   _v('hips_cm'),   false),
      ('Arms',   _v('arms_cm'),   false),
      ('Thighs', _v('thighs_cm'), false),
    ];
    final measurementDisplay = rows.map((r) => (r.$1, r.$2, '', r.$3)).toList();

    // Waist stats from history
    final waistValues = history
        .where((r) => r['waist_cm'] != null)
        .map((r) => (r['waist_cm'] as num).toDouble())
        .toList();
    final waistPeak   = waistValues.isNotEmpty ? waistValues.reduce(math.max) : 0.0;
    final waistLowest = waistValues.isNotEmpty ? waistValues.reduce(math.min) : 0.0;
    // M25 · NUM-05: a percentage of the first waist only when it is above 0
    // (PEAK and LOWEST's own rule): 0 first gave "+Infinity%" / "NaN%", a
    // negative one a meaningless figure. Otherwise "--", as with one value.
    final hasWaistTrend = waistValues.length >= 2 && waistValues.first > 0;
    final waistTrend  = hasWaistTrend
        ? ((waistValues.last - waistValues.first) / waistValues.first * 100)
        : 0.0;

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 120),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [

          // Body progress card
          Container(
            decoration: BoxDecoration(
              color: _C.glassCard,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0x0DFFFFFF)),
            ),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  // UX-14: a Wrap, as the Weight tab's headers.
                  child: SpreadWrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12, runSpacing: 4,
                    children: [
                      const Text('Body Progress',
                        style: TextStyle(color: _C.onSurface, fontSize: 16,
                          fontWeight: FontWeight.w700)),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: _C.primary.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(_updatedAgo(),
                          style: const TextStyle(color: _C.primary, fontSize: 10,
                            fontWeight: FontWeight.w600)),
                      ),
                    ],
                  ),
                ),
                ...measurementDisplay.map((m) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    border: Border(top: BorderSide(
                      color: _C.outlineVar.withValues(alpha: 0.2))),
                  ),
                  child: Row(children: [
                    Icon(Icons.straighten_outlined,
                      color: m.$4 ? _C.primary : _C.onSurfaceVar, size: 18),
                    const SizedBox(width: 12),
                    // UX-14: the name and its value share a Wrap, so a large
                    // value goes under the name instead of off the card.
                    Expanded(
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        spacing: 12,
                        children: [
                          Text(m.$1,
                            style: TextStyle(
                              color: m.$4 ? _C.primary : _C.onSurface,
                              fontSize: 15,
                              fontWeight: m.$4 ? FontWeight.w700 : FontWeight.w400,
                            )),
                          Text(m.$2,
                            style: TextStyle(
                              color: m.$4 ? _C.primary : _C.onSurface,
                              fontSize: 15, fontWeight: FontWeight.w700)),
                        ]),
                    ),
                  ]),
                )),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: GestureDetector(
                    onTap: onLog,
                    // UX-14: at least 48 dp, growing when its label wraps.
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 48),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        gradient: const LinearGradient(
                          colors: [_C.inversePrimary, _C.primaryContainer],
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.add, color: Colors.white, size: 18),
                          SizedBox(width: 8),
                          Flexible(child: Text('Log Measurement',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white, fontSize: 14,
                              fontWeight: FontWeight.w700))),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Tip card
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: _C.tertiary.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _C.tertiary.withValues(alpha: 0.2)),
            ),
            child: Row(children: [
              Icon(Icons.lightbulb_outline, color: _C.tertiary, size: 18),
              const SizedBox(width: 10),
              const Expanded(
                child: Text(
                  'Consistency is key! Try measuring at the same time each week.',
                  style: TextStyle(color: _C.onSurfaceVar, fontSize: 12,
                    fontStyle: FontStyle.italic, height: 1.4)),
              ),
            ]),
          ),
          const SizedBox(height: 24),

          // Waist progress chart (UX-14: a Wrap, as the other headers)
          SpreadWrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12, runSpacing: 4,
            children: [
              const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Waist Progress',
                    style: TextStyle(color: _C.onSurface, fontSize: 18,
                      fontWeight: FontWeight.w700)),
                  Text('Last 6 Months',
                    style: TextStyle(color: _C.outline, fontSize: 12)),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: _C.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text('6M ▾',
                  style: TextStyle(color: _C.onSurface, fontSize: 12,
                    fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Container(
            height: 160,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: _C.glassCard,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0x0DFFFFFF)),
            ),
            child: waistValues.length < 2
              ? const Center(child: Text('Log measurements to see your chart',
                  style: TextStyle(color: _C.outline, fontSize: 13)))
              : Column(
                  children: [
                    Expanded(
                      child: CustomPaint(
                        size: Size.infinite,
                        painter: _WaistChartPainter(values: waistValues, history: history),
                      ),
                    ),
                    const SizedBox(height: 8),
                    _ChartDateLabels(
                      labels: _waistChartLabels(history),
                      style: const TextStyle(color: _C.outline, fontSize: 9,
                        fontWeight: FontWeight.w600, letterSpacing: 0.5)),
                    const SizedBox(height: 4),
                  ],
                ),
          ),
          const SizedBox(height: 16),

          // Stats row
          Row(children: [
            Expanded(child: _StatCard(
              label: 'PEAK',
              value: waistPeak > 0 ? waistPeak.toStringAsFixed(1) : '--',
              unit: 'cm', color: _C.outline)),
            const SizedBox(width: 12),
            Expanded(child: _StatCard(
              label: 'LOWEST',
              value: waistLowest > 0 ? waistLowest.toStringAsFixed(1) : '--',
              unit: 'cm', color: _C.tertiary)),
            const SizedBox(width: 12),
            Expanded(child: _StatCard(
              label: 'TREND',
              value: hasWaistTrend
                ? '${waistTrend >= 0 ? '+' : ''}${waistTrend.toStringAsFixed(1)}%'
                : '--',
              unit: '', color: waistTrend <= 0 ? _C.tertiary : _C.error)),
          ]),
          const SizedBox(height: 24),

          // Visual comparison
          const Text('Visual Comparison',
            style: TextStyle(color: _C.onSurface, fontSize: 20,
              fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          const Text('Side-by-side comparison from your first progress photo vs. your latest.',
            style: TextStyle(color: _C.onSurfaceVar, fontSize: 13, height: 1.4)),
          const SizedBox(height: 12),
          _VisualComparison(
            firstUrl: frontPhotoUrl,
            latestUrl: latestUnopened || latestMissing
                ? null
                : latestGalleryUrl ?? frontPhotoUrl,
            firstNote: frontUnopened ? progressPhotoCouldntOpenMessage : null,
            latestNote: latestUnopened
                ? progressPhotoCouldntOpenMessage
                : latestMissing
                    ? progressPhotoMissingMessage
                    : null,
            latestLabel: _latestLabel(),
          ),
          const SizedBox(height: 16),

          // Health insights from real data
          const Text('Health Insights',
            style: TextStyle(color: _C.onSurface, fontSize: 18,
              fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          ..._buildHealthInsights(),
        ],
      ),
    );
  }
}

// ── Photos Tab ────────────────────────────────────────────────────────────────
/// The local calendar day a photo was logged on (`logged_at`, else
/// `created_at`); null when neither reads.
DateTime? _photoDay(Map<String, dynamic> log) {
  final raw = (log['logged_at'] ?? log['created_at']) as String?;
  final d = raw == null ? null : DateTime.tryParse(raw)?.toLocal();
  return d == null ? null : DateTime(d.year, d.month, d.day);
}

/// The days in a row, ending today, with a photo logged. Visible for testing.
///
/// M17 · CN-6 · a day back was `subtract(Duration(days: 1))`: 24 hours, and
/// around a clock change a local day is 23 or 25, so a day was skipped (the
/// streak broke) or counted twice. The step is now a calendar day. As before,
/// today must have a photo for the streak to be more than 0.
int photoStreakDays(Iterable<Map<String, dynamic>> logs, {DateTime? now}) {
  final days = logs.map(_photoDay).whereType<DateTime>().toSet();
  if (days.isEmpty) return 0;
  final today = (now ?? DateTime.now()).toLocal();
  var streak = 0;
  while (days.contains(
      DateTime(today.year, today.month, today.day - streak))) {
    streak++;
  }
  return streak;
}

/// A photo that was logged and whose file is no longer stored; and (M22 ·
/// E-01) a logged row that is not one of this app's gallery uploads, whose
/// own photo the app does not open. The wording for that second case is an
/// owner item (FIX_REVIEW_E01 P2-1).
const progressPhotoMissingMessage = 'This photo is no longer available.';

/// There is a photo; it could not be opened. Shared with the coach's client
/// page (M24 · M23-NU-FU-1: it was a copy there), so the two say the same.
const progressPhotoCouldntOpenMessage = "Couldn't open";

class _PhotosTab extends StatelessWidget {
  final String? frontUrl, sideUrl, backUrl;
  final List<Map<String, dynamic>> photoLogs;
  final Map<String, String> galleryUrls;
  final Set<String> unopened, missing;
  final Object? photoError;
  final bool reopening;
  final VoidCallback onReopen;
  final VoidCallback onRefresh;
  final VoidCallback onAddPhoto;
  final void Function(String side) onSetBaseline;
  final int photoStreak;
  const _PhotosTab({
    this.frontUrl, this.sideUrl, this.backUrl,
    required this.photoLogs, required this.photoStreak, required this.galleryUrls,
    required this.unopened, required this.missing, required this.photoError,
    required this.reopening, required this.onReopen,
    required this.onRefresh, required this.onAddPhoto,
    required this.onSetBaseline,
  });

  // One baseline angle (front / side / back). Always tappable — empty shows an
  // "Add" placeholder; set shows the photo with an edit affordance.
  Widget _baselineSlot(String side, String label, String? url) {
    final slot = GestureDetector(
      onTap: () => onSetBaseline(side),
      child: Column(children: [
        _baselinePhoto(side, label, url),
        const SizedBox(height: 6),
        _baselineLabel(label, url),
      ]),
    );
    return url == null && unopened.contains(side)
        ? _unopenedSemantics(side, label, slot)
        : _slotButton(slot);
  }

  /// Large text: photo on the left, its words beside it, where they can wrap
  /// and grow. In a third of the width they were cut off.
  Widget _baselineRow(BuildContext context, String side, String label, String? url) {
    final isUnopened = url == null && unopened.contains(side);
    final slot = GestureDetector(
      onTap: () => onSetBaseline(side),
      behavior: HitTestBehavior.opaque,
      child: Row(children: [
        SizedBox(width: 86,
            child: _baselinePhoto(side, label, url, words: false)),
        const SizedBox(width: 12),
        Expanded(child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _baselineLabel(label, url),
            if (isUnopened)
              const Text(progressPhotoCouldntOpenMessage,
                  style: TextStyle(color: _C.onSurfaceVar, fontSize: 11))
            else if (url == null)
              const Text('Add',
                  style: TextStyle(color: _C.outline, fontSize: 11)),
          ])),
      ]),
    );
    return isUnopened ? _unopenedSemantics(side, label, slot) : _slotButton(slot);
  }

  /// M19 · NP-11: an empty or set slot is a button too (it read as its words
  /// only); the "couldn't open" one already was ([_unopenedSemantics]).
  Widget _slotButton(Widget slot) =>
      MergeSemantics(child: Semantics(button: true, child: slot));

  Widget _unopenedSemantics(String side, String label, Widget slot) => Semantics(
    container: true,
    button: true,
    label: "$label photo, couldn't open",
    excludeSemantics: true,
    onTap: () => onSetBaseline(side),
    child: slot,
  );

  Widget _baselineLabel(String label, String? url) => Text(label,
      style: TextStyle(
        color: url != null ? _C.onSurface : _C.outline,
        fontSize: 12, fontWeight: FontWeight.w600));

  Widget _baselinePhoto(String side, String label, String? url,
      {bool words = true}) =>
      AspectRatio(
        aspectRatio: 3 / 4,
        child: Container(
          decoration: BoxDecoration(
            color: _C.glassCard,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: url != null
                  ? _C.primary.withValues(alpha: 0.4)
                  : _C.outlineVar.withValues(alpha: 0.3)),
          ),
          clipBehavior: Clip.antiAlias,
          child: url != null
              ? Stack(fit: StackFit.expand, children: [
                  Image.network(url, fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Semantics(
                        container: true,
                        label: "$label photo, couldn't open",
                        excludeSemantics: true,
                        child: _slotUnopened(words: words))),
                  Positioned(bottom: 6, right: 6, child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(6)),
                    child: const Icon(Icons.edit, color: Colors.white, size: 13))),
                ])
              : unopened.contains(side)
                  ? _slotUnopened(words: words)
                  : _slotEmpty(words: words),
        ),
      );

  /// There is a photo; it could not be opened.
  Widget _slotUnopened({bool words = true}) => Center(child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const Icon(Icons.broken_image_outlined, color: _C.outline, size: 24),
      if (words) ...const [
        SizedBox(height: 4),
        Text(progressPhotoCouldntOpenMessage, textAlign: TextAlign.center,
            style: TextStyle(color: _C.onSurfaceVar, fontSize: 11)),
      ],
    ],
  ));

  Widget _slotEmpty({bool words = true}) => Center(child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const Icon(Icons.add_a_photo_outlined, color: _C.outline, size: 24),
      if (words) ...const [
        SizedBox(height: 4),
        Text('Add', style: TextStyle(color: _C.outline, fontSize: 11)),
      ],
    ],
  ));

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 120),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [

          // Start / baseline photos — front, side & back, each independently set
          const Text('Start Photos',
            style: TextStyle(color: _C.onSurface, fontSize: 20,
              fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          const Text('Tap a slot to add or replace each angle. These are your Day 1 baseline.',
            style: TextStyle(color: _C.outline, fontSize: 12)),
          const SizedBox(height: 12),
          if (unopened.isNotEmpty || reopening) ...[
            SectionLoadFailure(
              what: 'some of your photos',
              error: photoError,
              busy: reopening,
              onRetry: onReopen,
              accent: _C.primary),
            const SizedBox(height: 12),
          ],
          if (MediaQuery.textScalerOf(context).scale(11) > 11 * 1.3) ...[
            _baselineRow(context, 'front', 'Front', frontUrl),
            const SizedBox(height: 10),
            _baselineRow(context, 'side', 'Side', sideUrl),
            const SizedBox(height: 10),
            _baselineRow(context, 'back', 'Back', backUrl),
          ] else
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _baselineSlot('front', 'Front', frontUrl)),
              const SizedBox(width: 10),
              Expanded(child: _baselineSlot('side', 'Side', sideUrl)),
              const SizedBox(width: 10),
              Expanded(child: _baselineSlot('back', 'Back', backUrl)),
            ],
          ),
          const SizedBox(height: 16),

          // Streak + Add Photo side by side
          Row(
            children: [
              // Streak card
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: _C.glassCard,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0x0DFFFFFF)),
                  ),
                  child: Column(
                    children: [
                      Container(
                        width: 48, height: 48,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _C.tertiary.withValues(alpha: 0.15),
                        ),
                        child: Icon(Icons.emoji_events_outlined,
                          color: _C.tertiary, size: 24),
                      ),
                      const SizedBox(height: 8),
                      const Text('STREAK',
                        style: TextStyle(color: _C.outline, fontSize: 10,
                          fontWeight: FontWeight.w600, letterSpacing: 2)),
                      Text(photoStreak.toString(),
                        style: const TextStyle(color: _C.tertiary, fontSize: 40,
                          fontWeight: FontWeight.w800, height: 1)),
                      const Text('Days Consistent',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: _C.onSurfaceVar, fontSize: 12)),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              // Add photo card (M19 · NP-11: a button)
              Expanded(
                child: MergeSemantics(child: Semantics(button: true,
                  child: GestureDetector(
                  onTap: onAddPhoto,
                  child: Container(
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: _C.glassCard,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: _C.outlineVar.withValues(alpha: 0.3)),
                    ),
                    child: const Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.add_a_photo_outlined, color: _C.primary, size: 32),
                        SizedBox(height: 8),
                        Text('Add Photo',
                          style: TextStyle(color: _C.onSurface, fontSize: 15,
                            fontWeight: FontWeight.w600)),
                        SizedBox(height: 4),
                        Text('Capture current form',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: _C.onSurfaceVar, fontSize: 12)),
                      ],
                    ),
                  ),
                ))),
              ),
            ],
          ),
          const SizedBox(height: 24),

          // Progress gallery (with working side-filter + grid/list toggle)
          _ProgressGallery(
            photoLogs: photoLogs,
            galleryUrls: galleryUrls,
            unopened: unopened,
            missing: missing,
          ),
        ],
      ),
    );
  }
}

/// P0-FL-59e · a progress sheet belongs to the member who opened it ([owner]):
/// what it is prefilled with, and what it saves, are theirs. It closes, unsaved
/// and silently, when someone else is signed in. Null (no session at all, as
/// in a test of the sheet alone) follows nobody.
mixin _OwnedSheet<T extends StatefulWidget> on State<T> {
  String? get owner;
  StreamSubscription<AuthState>? _authSub;

  bool get isOwner =>
      owner == null || Supabase.instance.client.auth.currentUser?.id == owner;

  /// Withdraws what was typed or prefilled.
  void forget();

  void followOwner() {
    if (owner == null) return;
    _authSub = Supabase.instance.client.auth.onAuthStateChange.listen((_) {
      if (!isOwner) closeForOwner();
    }, onError: (Object e, StackTrace st) =>
        reportError('ProgressSheet.onAuthStateChange', e, st));
  }

  void closeForOwner() {
    if (!mounted) return;
    forget();
    setState(() {});
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive || route.isFirst) return;
    route.navigator?.removeRoute(route);
  }

  /// False (recorded, sheet closed) once someone else is signed in.
  bool stillOwner(String what) {
    if (isOwner) return true;
    reportError('ProgressSheet.identity',
        StateError('$what: the signed-in account changed'));
    closeForOwner();
    return false;
  }

  @override
  void dispose() {
    _authSub?.cancel();
    super.dispose();
  }
}

/// M25 · NUM-05: [row] with each measurement a finite number (double) or
/// null; one that is not is recorded as `body_measurements.<column> <id>`.
Map<String, dynamic> _finiteMeasurementsOf(Map<String, dynamic> row) => {
      ...row,
      for (final key in _measurementColumns)
        if (row[key] != null)
          key: finiteNumberOrNull(row[key], 'body_measurements.$key ${row['id']}'),
    };

const _measurementColumns = [
  'chest_cm', 'waist_cm', 'hips_cm', 'arms_cm', 'thighs_cm'
];

/// M18 · NP-9 · the newest of [history] (oldest first), with each
/// measurement it leaves out taken from the newest row that has it. Null
/// when nothing is logged.
@visibleForTesting
Map<String, dynamic>? latestKnownMeasurements(
    List<Map<String, dynamic>> history) {
  if (history.isEmpty) return null;
  final latest = Map<String, dynamic>.of(history.last);
  for (final key in const [
    'chest_cm', 'waist_cm', 'hips_cm', 'arms_cm', 'thighs_cm'
  ]) {
    if (latest[key] != null) continue;
    for (final row in history.reversed) {
      if (row[key] != null) {
        latest[key] = row[key];
        break;
      }
    }
  }
  return latest;
}

// ── Log Measurement Bottom Sheet ─────────────────────────────────────────────
class LogMeasurementSheet extends StatefulWidget {
  final Map<String, dynamic>? initial;
  final VoidCallback? onSaved;
  /// The member whose sheet this is.
  final String? owner;
  /// M27 · D-02: the screen that opened it, which [onSaved] reads again.
  final Object? page;
  @visibleForTesting
  final ProgressRowWriter? writeRow;
  const LogMeasurementSheet({super.key, this.initial, this.onSaved, this.owner,
    this.page, this.writeRow});

  @override
  State<LogMeasurementSheet> createState() => LogMeasurementSheetState();
}

class LogMeasurementSheetState extends State<LogMeasurementSheet>
    with _OwnedSheet {
  @override
  String? get owner => widget.owner;

  @override
  void forget() {
    for (final c in _ctrls.values) {
      c.clear();
    }
    _error = null;
  }

  late final Map<String, TextEditingController> _ctrls;
  bool _saving = false;
  String? _error;

  static const _fields = [
    ('Chest', 'chest_cm', Icons.straighten_outlined),
    ('Waist', 'waist_cm', Icons.accessibility_new_outlined),
    ('Hips',  'hips_cm',  Icons.straighten_outlined),
    ('Arms',  'arms_cm',  Icons.fitness_center_outlined),
    ('Thighs','thighs_cm',Icons.straighten_outlined),
  ];

  @override
  void initState() {
    super.initState();
    _ctrls = {
      for (final f in _fields)
        f.$2: TextEditingController(
          text: widget.initial?[f.$2] != null
              ? (widget.initial![f.$2] as num).toStringAsFixed(1)
              : ''),
    };
    followOwner();
  }

  @override
  void dispose() {
    for (final c in _ctrls.values) c.dispose();
    super.dispose();
  }

  /// The values typed, by column, or why one of them cannot be saved.
  ///
  /// M15: each field was read with `double.tryParse` and an unreadable one
  /// ("85,5" from a comma-decimal keyboard, "abc") silently dropped, while the
  /// row was still inserted — with only `logged_at` when nothing was readable,
  /// and that empty row became the "latest" and blanked Body Progress. 0 and
  /// negatives were stored as lengths. A field typed in is now read
  /// ([parseDecimalInput]) and must be more than 0, or nothing is saved and
  /// the field is named. Nothing typed is rewritten.
  ({Map<String, double> values, String? problem}) _read() {
    final values = <String, double>{};
    for (final f in _fields) {
      final text = _ctrls[f.$2]!.text.trim();
      if (text.isEmpty) continue;
      final what = f.$1.toLowerCase();
      // M18 · CL-5: one decimal, as the column (numeric(5,1)) keeps: "82.25"
      // was stored as 82.3, and "9999.95" overflowed as a "connection" error.
      final problem = numberInputProblem(text, what: what, maxDecimals: 1);
      if (problem != null) return (values: values, problem: problem);
      final v = parseDecimalInput(text, maxDecimals: 1)!;
      if (v <= 0) {
        return (
          values: values,
          problem: 'Check the $what: "$text" is not a measurement. '
              'Enter a length above 0 cm, or leave it empty.',
        );
      }
      values[f.$2] = v;
    }
    return (values: values, problem: null);
  }

  Future<void> _save() async {
    if (_saving || !stillOwner('measurement')) return;
    final read = _read();
    if (read.problem != null) {
      setState(() => _error = read.problem);
      return;
    }
    // Independent review (mission 15): with every field blank the row held
    // only logged_at; it became the "latest" measurement, blanked Body
    // Progress, and awarded check-in points.
    if (read.values.isEmpty) {
      setState(() => _error = 'Enter at least one measurement.');
      return;
    }
    setState(() { _saving = true; _error = null; });
    try {
      final data = <String, dynamic>{
        'logged_at': DateTime.now().toUtc().toIso8601String(),
        ...read.values,
      };
      await (widget.writeRow ?? _insertFor(owner))('body_measurements', data);
    } catch (e, s) {
      reportError('LogMeasurementSheet._save', e, s);
      if (mounted && stillOwner('measurement')) setState(() { _saving = false; _error = progressSaveFailedMessage; });
      return;
    }
    if (!stillOwner('measurement points')) return;
    // The row is stored. Points are a follow-up: their failure must not make a
    // saved entry look failed (a retry would insert a duplicate measurement).
    try {
      await ScoreService(forUid: owner).addCheckinPoints();
    } catch (e, s) {
      reportError('LogMeasurementSheet._save.points', e, s);
    }
    // M27 · D-02: the other copies of the screen read again. The screen
    // that opened this sheet reads by itself only through [onSaved], below,
    // while the sheet is open; once it is gone, that screen hears this too.
    sayLanded(LandedData.progress, owner,
        from: mounted && isOwner ? widget.page : null);
    if (mounted && stillOwner('measurement refresh')) {
      Navigator.pop(context);
      widget.onSaved?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!isOwner) return const SizedBox.shrink();
    // CN-1: above the keyboard, as every other sheet with a text field: the
    // sheet ignored it, and the keyboard covered the lower fields and Save.
    final bottom = MediaQuery.of(context).padding.bottom +
        MediaQuery.viewInsetsOf(context).bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(20, 0, 20, bottom + 20),
      decoration: const BoxDecoration(
        color: Color(0xFF1C1B1C),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              margin: const EdgeInsets.only(top: 12, bottom: 20),
              width: 40, height: 4,
              decoration: BoxDecoration(color: _C.outlineVar,
                borderRadius: BorderRadius.circular(2))),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // UX-14: the title wraps beside Close.
                const Expanded(child: Text('Log Measurements',
                  style: TextStyle(color: _C.onSurface, fontSize: 22,
                    fontWeight: FontWeight.w700))),
                // F-22: "Close" is the design package's own word (declared on
                // its sheet frames), so naming this invents nothing. It was an
                // icon-only control reporting no name at all.
                Semantics(
                  button: true,
                  label: 'Close',
                  child: GestureDetector(
                  onTap: () => Navigator.pop(context),
                  behavior: HitTestBehavior.opaque,
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                    alignment: Alignment.center,
                    child: Container(
                    width: 36, height: 36,
                    decoration: BoxDecoration(shape: BoxShape.circle,
                      color: _C.surfaceContainerHigh),
                    child: const Icon(Icons.close, color: _C.onSurfaceVar, size: 18))))),
              ],
            ),
            const SizedBox(height: 8),
            const Text('Enter measurements in centimetres',
              style: TextStyle(color: _C.outline, fontSize: 13)),
            const SizedBox(height: 20),
            ..._fields.map((f) => Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(children: [
                Icon(f.$3, color: _C.onSurfaceVar, size: 20),
                const SizedBox(width: 12),
                SizedBox(width: 80, child: Text(f.$1,
                  style: const TextStyle(color: _C.onSurface, fontSize: 15))),
                // M17 · UX-55: named by the word beside it — by its unit
                // alone, a typed figure was announced as "82, cm".
                Expanded(
                  child: MergeSemantics(child: Semantics(label: f.$1, child: TextField(
                    controller: _ctrls[f.$2],
                    keyboardType: decimalKeyboard,
                    style: const TextStyle(color: _C.onSurface, fontSize: 15),
                    decoration: InputDecoration(
                      suffixText: 'cm',
                      suffixStyle: const TextStyle(color: _C.outline, fontSize: 13),
                      filled: true,
                      fillColor: _C.surfaceContainerHigh,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none),
                    ),
                  ))),
                ),
              ]),
            )),
            const SizedBox(height: 8),
            if (_error != null) _ProgressSaveError(_error!),
            GestureDetector(
              onTap: _saving ? null : _save,
              child: Container(
                // M17 · UX-51: at least 56 high, and taller when the label
                // wraps at large text (a fixed 56 cut it off from 2x).
                constraints: const BoxConstraints(minHeight: 56),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  gradient: const LinearGradient(
                    colors: [_C.inversePrimary, _C.primaryContainer],
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                  ),
                  boxShadow: const [BoxShadow(color: Color(0x55842BD2), blurRadius: 20)],
                ),
                alignment: Alignment.center,
                child: _saving
                  ? const SizedBox(width: 20, height: 20,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                  : const Text('Save Measurements',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white, fontSize: 15,
                        fontWeight: FontWeight.w700, letterSpacing: 1)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shown in a progress sheet when its save did not land (QAX-COR-06).
const progressSaveFailedMessage = "Couldn't save — check your connection and try again.";

class _ProgressSaveError extends StatelessWidget {
  const _ProgressSaveError(this.message);
  final String message;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(message, textAlign: TextAlign.center,
            style: const TextStyle(color: Color(0xFFFF6B8A), fontSize: 13)),
      );
}

/// Persists one progress row. Injected in tests; the default writes to Supabase.
typedef ProgressRowWriter = Future<void> Function(String table, Map<String, dynamic> row);

/// Writes rows of [owner] only: refused, with nothing sent, once someone else
/// is signed in.
ProgressRowWriter _insertFor(String? owner) =>
    (table, row) => _supabaseProgressInsert(table, row, owner);

Future<void> _supabaseProgressInsert(
    String table, Map<String, dynamic> row, String? owner) async {
  final db = Supabase.instance.client;
  final uid = owner;
  // Refuse rather than no-op: a silently discarded save looked like a hang.
  if (uid == null || db.auth.currentUser?.id != uid) {
    throw StateError('Not signed in as the owner — the entry was not saved.');
  }
  await db.from(table).insert({...row, 'user_id': uid});
}

// ── Log Weight Bottom Sheet ───────────────────────────────────────────────────
class LogWeightSheet extends StatefulWidget {
  final double initialKg;
  final VoidCallback? onSaved;
  /// The member whose sheet this is.
  final String? owner;
  /// M27 · D-02: the screen that opened it, which [onSaved] reads again.
  final Object? page;
  @visibleForTesting
  final ProgressRowWriter? writeRow;
  const LogWeightSheet({super.key, this.initialKg = 80.0, this.onSaved,
    this.owner, this.page, this.writeRow});

  @override
  State<LogWeightSheet> createState() => LogWeightSheetState();
}

class LogWeightSheetState extends State<LogWeightSheet> with _OwnedSheet {
  @override
  String? get owner => widget.owner;

  @override
  void forget() {
    _noteCtrl.clear();
    _weight = 0;
    _error = null;
  }

  bool _isLbs = false;
  late double _weight;
  bool _saving = false;
  String? _error;
  bool _showNote = false;
  final _noteCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _weight = widget.initialKg;
    followOwner();
  }

  @override
  void dispose() {
    _noteCtrl.dispose();
    super.dispose();
  }

  /// The ruler's own ends: it is always kg, and only these can be chosen on it.
  static const _rulerMinKg = 30.0;
  static const _rulerMaxKg = 250.0;

  Future<void> _save() async {
    if (_saving || !stillOwner('weight')) return;
    // M15: the sheet opens at the member's current weight, which is 0 for a
    // member with none yet, below the ruler's minimum; Save stored 0.0 kg as a
    // weigh-in. Only a weight the ruler can show is saved.
    // M19 · RS-N4: the figure drawn (and stored, NP-7) is what is checked:
    // 250.04 drawn "250.0" was refused "between 30 and 250 kg".
    final drawnKg = double.parse(_weight.toStringAsFixed(1));
    if (drawnKg < _rulerMinKg || drawnKg > _rulerMaxKg) {
      setState(() => _error = 'Move the ruler to your weight, between '
          '${_rulerMinKg.toStringAsFixed(0)} and ${_rulerMaxKg.toStringAsFixed(0)} kg, '
          'then save.');
      return;
    }
    setState(() { _saving = true; _error = null; });
    try {
      // The ruler holds kilograms; LBS only changes the number drawn
      // (`_weight * 2.20462`). Dividing again here stored 80 kg shown as
      // 176.4 lbs as 36.3 kg (mission 15, lead review; present at cb3b883).
      //
      // M18 · NP-7: what is stored is the figure shown (one decimal, in the
      // unit shown). The ruler rests between ticks (a drag, or a stored 80.09
      // it opened on) and "80.1" was stored as 80.09; in LBS the lbs figure
      // shown is stored: the one-decimal kg when it shows as the same lbs
      // figure (80 kg stays 80), else that lbs figure converted back at the
      // column's two decimals (numeric(5,2)).
      // Review F2: "shown" is the figure as drawn (`toStringAsFixed(1)`),
      // which rounds some halves down (80.05 draws "80.0"); `round()` did not.
      double drawn(double v) => double.parse(v.toStringAsFixed(1));
      final shownKg = drawn(_weight);
      final shownLbs = drawn(_weight * 2.20462);
      final kg = !_isLbs || drawn(shownKg * 2.20462) == shownLbs
          ? shownKg
          : (shownLbs / 2.20462 * 100).round() / 100;
      await (widget.writeRow ?? _insertFor(owner))('weight_logs', {
        'weight_kg': kg,
        // M21 · E-03: a note the member removed ("Remove Note") is not
        // saved; the field only hid it, and the coach reads weigh-in notes.
        'note': !_showNote || _noteCtrl.text.trim().isEmpty
            ? null
            : _noteCtrl.text.trim(),
        'logged_at': DateTime.now().toUtc().toIso8601String(),
      });
    } catch (e, s) {
      reportError('LogWeightSheet._save', e, s);
      if (mounted && stillOwner('weight')) setState(() { _saving = false; _error = progressSaveFailedMessage; });
      return;
    }
    // M27 · D-02: as after a measurement (LogMeasurementSheetState._save).
    sayLanded(LandedData.progress, owner,
        from: mounted && isOwner ? widget.page : null);
    if (mounted && stillOwner('weight refresh')) {
      Navigator.pop(context);
      widget.onSaved?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!isOwner) return const SizedBox.shrink();
    // CN-1: above the keyboard, as every other sheet with a text field: the
    // sheet ignored it, and the keyboard covered the lower fields and Save.
    final bottom = MediaQuery.of(context).padding.bottom +
        MediaQuery.viewInsetsOf(context).bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(20, 0, 20, bottom + 20),
      decoration: const BoxDecoration(
        color: Color(0xFF1C1B1C),
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      // CN-1: scrolls when the keyboard (the note) leaves too little room.
      child: SingleChildScrollView(child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [

          // Handle
          Container(
            margin: const EdgeInsets.only(top: 12, bottom: 20),
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: _C.outlineVar,
              borderRadius: BorderRadius.circular(2),
            ),
          ),

          // Header
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // QAX-UI (Mission 17): the title takes what the close button
              // leaves, and wraps there at large text.
              const Expanded(
                child: Text('Log Weight',
                  style: TextStyle(color: _C.onSurface, fontSize: 22,
                    fontWeight: FontWeight.w700))),
              Semantics(
                button: true,
                label: 'Close',
                child: GestureDetector(
                onTap: () => Navigator.pop(context),
                behavior: HitTestBehavior.opaque,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                  alignment: Alignment.center,
                  child: Container(
                  width: 36, height: 36,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _C.surfaceContainerHigh,
                  ),
                  child: const Icon(Icons.close, color: _C.onSurfaceVar, size: 18),
                ),
                ),
              ),
              ),
            ],
          ),
          const SizedBox(height: 20),

          // Date + unit toggle. QAX-UI-01 (Mission 17): a spaceBetween Row of
          // two pills overflowed every phone up to 414 dp, and a release build
          // clipped the toggle. The two share a row, apart, when they fit;
          // otherwise the toggle goes under the date, and the date wraps.
          SpreadWrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 12,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: _C.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.calendar_today_outlined,
                    color: _C.onSurfaceVar, size: 16),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text('Today, ${_monthShort(DateTime.now().month)} ${DateTime.now().day}',
                      style: const TextStyle(color: _C.onSurface, fontSize: 14,
                        fontWeight: FontWeight.w500))),
                ]),
              ),
              Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: _C.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Row(mainAxisSize: MainAxisSize.min,
                    children: ['LBS', 'KG'].map((u) {
                  final active = (_isLbs && u == 'LBS') || (!_isLbs && u == 'KG');
                  // M18 · NP-11: a button that says which unit is in use.
                  return MergeSemantics(child: Semantics(button: true,
                    selected: active, child: GestureDetector(
                    onTap: () => setState(() => _isLbs = u == 'LBS'),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 6),
                      decoration: BoxDecoration(
                        color: active ? _C.primaryContainer : Colors.transparent,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(u,
                        style: TextStyle(
                          color: active ? _C.onPrimary : _C.outline,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        )),
                    ),
                  )));
                }).toList()),
              ),
            ],
          ),
          const SizedBox(height: 32),

          // Weight display. QAX-UI (Mission 17): on one baseline, as before,
          // when the figure and its unit measure as fitting; otherwise the
          // unit goes under the figure and the figure may wrap. Never shrunk
          // (its size at large text is OD-M17-12).
          _FigureWithUnit(
            figure: (_isLbs ? _weight * 2.20462 : _weight).toStringAsFixed(1),
            unit: _isLbs ? 'lbs' : 'kg',
            figureStyle: _weightFigureStyle),
          const SizedBox(height: 16),

          // Ruler slider (always kg internally, 30–250 kg). As tall as its
          // ticks and their labels at this text size (QAX-UI-02).
          SizedBox(
            height: _RulerSlider.heightFor(context),
            child: _RulerSlider(
              value: _weight,
              min: _rulerMinKg,
              max: _rulerMaxKg,
              onChanged: (v) => setState(() => _weight = v),
              // M26 · W4 · M26-TRI-03: what a screen reader says for a
              // weight: the figure and unit drawn above, as drawn.
              say: (kg) =>
                  '${(_isLbs ? kg * 2.20462 : kg).toStringAsFixed(1)} '
                  '${_isLbs ? 'lbs' : 'kg'}',
            ),
          ),
          const SizedBox(height: 8),

          // Add note (M19 · NP-11: a button)
          MergeSemantics(child: Semantics(button: true, child: GestureDetector(
            onTap: () => setState(() => _showNote = !_showNote),
            child: Row(children: [
              Icon(_showNote ? Icons.remove_circle_outline : Icons.add_circle_outline,
                color: _C.onSurfaceVar, size: 20),
              const SizedBox(width: 8),
              Flexible(
                child: Text(_showNote ? 'Remove Note' : 'Add Note',
                  style: const TextStyle(color: _C.onSurfaceVar, fontSize: 14,
                    fontWeight: FontWeight.w500))),
            ]),
          ))),
          if (_showNote) ...[
            const SizedBox(height: 12),
            TextField(
              controller: _noteCtrl,
              maxLines: 2,
              style: const TextStyle(color: _C.onSurface, fontSize: 14),
              decoration: InputDecoration(
                hintText: 'How are you feeling today?',
                hintStyle: const TextStyle(color: _C.outlineVar, fontSize: 13),
                filled: true,
                fillColor: _C.surfaceContainerHigh,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: BorderSide.none),
              ),
            ),
          ],
          const SizedBox(height: 24),

          // Save button
          if (_error != null) _ProgressSaveError(_error!),
          GestureDetector(
            onTap: _saving ? null : _save,
            child: Container(
              // At least 56, and taller when its words wrap (QAX-UI).
              constraints: const BoxConstraints(minHeight: 56),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(999),
                gradient: const LinearGradient(
                  colors: [_C.inversePrimary, _C.primaryContainer],
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                ),
                boxShadow: const [
                  BoxShadow(color: Color(0x55842BD2), blurRadius: 20),
                ],
              ),
              alignment: Alignment.center,
              child: _saving
                ? const SizedBox(width: 20, height: 20,
                    child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                : const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.check_circle_outline, color: Colors.white, size: 20),
                      SizedBox(width: 8),
                      Flexible(
                        child: Text('Save Entry',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: Colors.white, fontSize: 15,
                            fontWeight: FontWeight.w700, letterSpacing: 1))),
                    ],
                  ),
            ),
          ),
        ],
      )),
    );
  }
}

// ── Shared sub-widgets ────────────────────────────────────────────────────────
class _StatCard extends StatelessWidget {
  final String label;
  final String value;
  final String unit;
  final Color color;
  final bool highlight;
  const _StatCard({required this.label, required this.value,
    required this.unit, required this.color, this.highlight = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(12),
        border: Border(top: BorderSide(color: color.withValues(alpha: 0.4), width: 2)),
      ),
      child: Column(children: [
        Text(label,
          style: const TextStyle(color: _C.outline, fontSize: 9,
            fontWeight: FontWeight.w600, letterSpacing: 1)),
        const SizedBox(height: 4),
        Text(value,
          style: TextStyle(color: highlight ? color : _C.onSurface,
            fontSize: 18, fontWeight: FontWeight.w700)),
        if (unit.isNotEmpty)
          Text(unit, style: const TextStyle(color: _C.outline, fontSize: 10)),
      ]),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  final String weight;
  final String date;
  final bool isToday;
  const _HistoryRow({required this.weight, required this.date,
    required this.isToday});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0x0DFFFFFF)),
      ),
      child: Row(children: [
        Container(
          width: 40, height: 40,
          decoration: BoxDecoration(
            color: _C.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(Icons.scale_outlined,
            color: isToday ? _C.primary : _C.onSurfaceVar, size: 20),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(weight,
                style: const TextStyle(color: _C.onSurface, fontSize: 15,
                  fontWeight: FontWeight.w600)),
              Text(date,
                style: const TextStyle(color: _C.outline, fontSize: 13)),
            ],
          ),
        ),
        const Icon(Icons.chevron_right, color: _C.outline, size: 20),
      ]),
    );
  }
}

class _InsightRow extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;
  const _InsightRow({required this.icon, required this.color, required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: color, size: 18),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text,
            style: const TextStyle(color: _C.onSurfaceVar,
              fontSize: 13, height: 1.4)),
        ),
      ],
    );
  }
}

// ── Progress gallery with functional side-filter + grid/list toggle ──────────
class _ProgressGallery extends StatefulWidget {
  final List<Map<String, dynamic>> photoLogs;
  final Map<String, String> galleryUrls;
  final Set<String> unopened, missing;
  const _ProgressGallery({
    required this.photoLogs, required this.galleryUrls,
    required this.unopened, required this.missing,
  });
  @override
  State<_ProgressGallery> createState() => _ProgressGalleryState();
}

class _ProgressGalleryState extends State<_ProgressGallery> {
  bool _grid = true;
  String _side = 'all'; // all | front | side | back

  List<Map<String, dynamic>> get _filtered => _side == 'all'
      ? widget.photoLogs
      : widget.photoLogs.where((l) => (l['side'] as String? ?? '') == _side).toList();

  /// M22 · E-01: every row is its own photo or nothing. A row that is not
  /// one of this app's gallery uploads (no `gallery_` in its path, or no path:
  /// the QA seed, older app versions) was drawn with the member's CURRENT
  /// baseline for its side — another day's photo, or one replaced since,
  /// under this row's date. Only gallery uploads are opened (`_loadData`), so
  /// such a row has no photo of its own to show, and says so.
  String? _urlFor(Map<String, dynamic> log) =>
      widget.galleryUrls[log['storage_path']];

  bool _unopened(Map<String, dynamic> log) =>
      widget.unopened.contains(log['storage_path']);

  /// Logged, and its photo cannot be shown: its file is gone, or it is not a
  /// gallery upload (E-01). Nothing is deleted.
  bool _missing(Map<String, dynamic> log) {
    final path = log['storage_path'] as String?;
    return path == null ||
        !path.contains('gallery_') ||
        widget.missing.contains(path);
  }

  String _dateOf(Map<String, dynamic> log) {
    final raw = (log['logged_at'] ?? log['created_at']) as String?;
    final d = raw != null ? DateTime.tryParse(raw)?.toLocal() : null;
    return d != null ? '${_monthShort(d.month)} ${d.day}, ${d.year}' : '—';
  }

  String _labelOf(Map<String, dynamic> log) {
    final side = log['side'] as String? ?? '';
    return side.isNotEmpty ? '${side[0].toUpperCase()}${side.substring(1)} photo' : 'Progress photo';
  }

  @override
  Widget build(BuildContext context) {
    final logs = _filtered;
    // A tile has no room for a sentence: a photo that is gone is a row, under
    // the grid, where it can wrap.
    final tiles = _grid ? [for (final l in logs) if (!_missing(l)) l] : logs;
    final rows = _grid ? [for (final l in logs) if (_missing(l)) l] : logs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            // UX-14: the title wraps beside its two controls.
            const Expanded(child: Text('Progress Gallery',
                style: TextStyle(color: _C.onSurface, fontSize: 20, fontWeight: FontWeight.w700))),
            Row(children: [
              PopupMenuButton<String>(
                color: _C.surfaceContainer,
                tooltip: 'Filter',
                onSelected: (v) => setState(() => _side = v),
                itemBuilder: (_) => [
                  for (final s in const ['all', 'front', 'side', 'back'])
                    PopupMenuItem(
                      value: s,
                      // M25 · EA-I4-08: the side in force was drawn (a check)
                      // and not announced; flags only, the name is the text.
                      child: Semantics(selected: _side == s, child: Row(children: [
                        Icon(_side == s ? Icons.check : Icons.circle_outlined,
                            size: 16, color: _side == s ? _C.primary : _C.outline),
                        const SizedBox(width: 8),
                        Text(s == 'all' ? 'All photos' : '${s[0].toUpperCase()}${s.substring(1)}',
                            style: const TextStyle(color: _C.onSurface)),
                      ])),
                    ),
                ],
                child: Icon(Icons.filter_list,
                    color: _side == 'all' ? _C.onSurfaceVar : _C.primary, size: 20),
              ),
              const SizedBox(width: 14),
              GestureDetector(
                onTap: () => setState(() => _grid = !_grid),
                child: Icon(_grid ? Icons.view_list_rounded : Icons.grid_view_rounded,
                    color: _C.onSurfaceVar, size: 20),
              ),
            ]),
          ],
        ),
        const SizedBox(height: 12),
        if (logs.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 32),
            alignment: Alignment.center,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.photo_library_outlined, color: _C.outline, size: 40),
              const SizedBox(height: 12),
              Text(_side == 'all' ? 'No check-ins yet' : 'No ${_side} photos',
                  style: const TextStyle(color: _C.outline, fontSize: 14)),
              const SizedBox(height: 4),
              const Text('Upload progress photos to start your gallery',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _C.outlineVar, fontSize: 12)),
            ]),
          )
        else if (_grid && tiles.isNotEmpty)
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 2, crossAxisSpacing: 12, mainAxisSpacing: 12, childAspectRatio: 0.8),
            itemCount: tiles.length,
            itemBuilder: (_, i) => _GalleryCard(
                date: _dateOf(tiles[i]), label: _labelOf(tiles[i]), url: _urlFor(tiles[i]),
                unopened: _unopened(tiles[i])),
          ),
        if (_grid && tiles.isNotEmpty && rows.isNotEmpty)
          const SizedBox(height: 12),
        if (rows.isNotEmpty)
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: rows.length,
            separatorBuilder: (_, __) => const SizedBox(height: 10),
            itemBuilder: (_, i) {
              final url = _urlFor(rows[i]);
              return Container(
                decoration: BoxDecoration(
                  color: _C.glassCard,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0x0DFFFFFF))),
                clipBehavior: Clip.antiAlias,
                child: Row(children: [
                  SizedBox(
                    width: 84, height: 84,
                    // M25 · FIX4 · M25-A11Y-08: a photo that could not be
                    // opened (its image failed, or it could not be signed) is
                    // said, in the existing words, not only drawn as an icon.
                    // A photo that is gone says so in its visible line below.
                    child: url != null
                        ? Image.network(url, fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Container(color: _C.surfaceContainer,
                                child: const Icon(Icons.image_outlined, color: _C.outline,
                                    semanticLabel: progressPhotoCouldntOpenMessage)))
                        : Container(color: _C.surfaceContainer,
                            child: Icon(
                                _unopened(rows[i]) || _missing(rows[i])
                                    ? Icons.broken_image_outlined
                                    : Icons.image_outlined,
                                color: _C.outline,
                                semanticLabel: _unopened(rows[i])
                                    ? progressPhotoCouldntOpenMessage
                                    : null)),
                  ),
                  const SizedBox(width: 14),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(_labelOf(rows[i]),
                        style: const TextStyle(color: _C.onSurface, fontSize: 14, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 3),
                    Text(_dateOf(rows[i]), style: const TextStyle(color: _C.onSurfaceVar, fontSize: 12)),
                    if (_missing(rows[i])) ...const [
                      SizedBox(height: 3),
                      Text(progressPhotoMissingMessage,
                          style: TextStyle(color: _C.onSurfaceVar, fontSize: 12)),
                    ],
                  ])),
                  const Padding(
                    padding: EdgeInsets.only(right: 14),
                    child: Icon(Icons.chevron_right, color: _C.outline)),
                ]),
              );
            },
          ),
      ],
    );
  }
}

class _GalleryCard extends StatelessWidget {
  final String date;
  final String label;
  final String? url;
  final bool unopened;
  const _GalleryCard({required this.date, required this.label, this.url,
    this.unopened = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: _C.surfaceContainer,
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // M25 · FIX4 · M25-A11Y-08: "couldn't open" is said, not only drawn.
          url != null
            ? Image.network(url!, fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Container(color: _C.surfaceContainer,
                  child: const Icon(Icons.broken_image_outlined, color: _C.outline, size: 32,
                      semanticLabel: progressPhotoCouldntOpenMessage)))
            : Container(color: _C.surfaceContainer,
                child: Icon(
                    unopened ? Icons.broken_image_outlined : Icons.photo_outlined,
                    color: _C.outline, size: 32,
                    semanticLabel: unopened ? progressPhotoCouldntOpenMessage : null)),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [Colors.transparent, Color(0xCC000000)],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
          ),
          Positioned(
            bottom: 10, left: 10, right: 10,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(date,
                  style: const TextStyle(color: _C.primary, fontSize: 9,
                    fontWeight: FontWeight.w600, letterSpacing: 1)),
                Text(label,
                  style: const TextStyle(color: Colors.white, fontSize: 12,
                    fontWeight: FontWeight.w700)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ── Visual Comparison Widget ──────────────────────────────────────────────────
class _VisualComparison extends StatelessWidget {
  final String? firstUrl;
  final String? latestUrl;
  /// Why a photo that exists is not shown; null when there is none.
  final String? firstNote, latestNote;
  /// Under the latest photo ([_MeasurementsTab._latestLabel]).
  final String latestLabel;
  const _VisualComparison({this.firstUrl, this.latestUrl,
    this.firstNote, this.latestNote,
    required this.latestLabel});

  Widget _photoCard(String? url, String label, bool isLatest, String? note) {
    final borderColor = isLatest ? _C.primary : Colors.white.withValues(alpha: 0.1);
    Widget image;
    if (url != null) {
      image = Image.network(url, fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => _placeholder(progressPhotoCouldntOpenMessage));
    } else {
      image = _placeholder(note);
    }
    final height = isLatest ? 150.0 : 130.0;
    // As tall as ever (the card's 220 less its border and padding); taller for
    // words at large text, which were cut off.
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 186),
      child: Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Container(
          height: url != null ? height : null,
          constraints: BoxConstraints(minHeight: height),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor, width: isLatest ? 1.5 : 1),
            boxShadow: isLatest ? [BoxShadow(color: _C.primary.withValues(alpha: 0.2), blurRadius: 20)] : null,
          ),
          clipBehavior: Clip.antiAlias,
          child: image,
        ),
        const SizedBox(height: 8),
        isLatest
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: _C.primary.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: _C.primary.withValues(alpha: 0.4)),
              ),
              child: Text(label, style: const TextStyle(color: _C.primary, fontSize: 11, fontWeight: FontWeight.w700)))
          : Text(label, style: TextStyle(color: _C.outline.withValues(alpha: 0.8), fontSize: 10, fontWeight: FontWeight.w600)),
      ],
    ));
  }

  Widget _placeholder(String? note) => Container(
    color: _C.surfaceContainer,
    child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
      Icon(note != null ? Icons.broken_image_outlined : Icons.add_a_photo_outlined,
          color: _C.outline, size: 28),
      const SizedBox(height: 4),
      Text(note ?? 'No photo',
          textAlign: TextAlign.center,
          style: TextStyle(
              color: note != null ? _C.onSurfaceVar : _C.outlineVar, fontSize: 10)),
    ])),
  );

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minHeight: 220),
      decoration: BoxDecoration(
        color: _C.glassCard,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x0DFFFFFF)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(children: [
        if (latestUrl != null)
          Positioned.fill(child: Image.network(latestUrl!, fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => Container(color: _C.surfaceContainer))),
        Positioned.fill(child: Container(color: Colors.black.withValues(alpha: 0.45))),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            // M19 · NP-10: the Start photo has no logged date (only gallery
            // photos are logged); it was captioned with the first BODY
            // MEASUREMENT's month.
            Expanded(child: _photoCard(firstUrl, 'Start', false, firstNote)),
            const SizedBox(width: 12),
            Expanded(child: _photoCard(latestUrl, latestLabel, true, latestNote)),
          ]),
        ),
      ]),
    );
  }
}

// ── Chart painters ────────────────────────────────────────────────────────────
/// Where each of [weights] (oldest first) is drawn in a chart of [size]: one
/// point per weigh-in, oldest at the left edge, latest at the right.
///
/// M15: with exactly one weigh-in the chart drew six made-up points rising to
/// the top right, a trend the member never logged. One weigh-in is one point,
/// in the middle; none is no point.
@visibleForTesting
List<Offset> weightChartPoints(List<double> weights, Size size) {
  if (weights.isEmpty) return const [];
  if (weights.length == 1) return [Offset(size.width / 2, size.height / 2)];
  final minW = weights.reduce((a, b) => a < b ? a : b);
  final maxW = weights.reduce((a, b) => a > b ? a : b);
  final range = (maxW - minW).clamp(1.0, double.infinity);
  return List.generate(weights.length, (i) {
    final x = size.width * i / (weights.length - 1);
    final y = size.height * (1 - (weights[i] - minW) / range) * 0.8 + size.height * 0.1;
    return Offset(x, y);
  });
}

class _WeightChartPainter extends CustomPainter {
  final List<Map<String, dynamic>> logs;
  const _WeightChartPainter({this.logs = const []});

  @override
  void paint(Canvas canvas, Size size) {
    final points = weightChartPoints(
        [for (final l in logs) (l['weight_kg'] as num).toDouble()], size);
    if (points.isEmpty) return;

    final linePaint = Paint()
      ..color = const Color(0xFFDDB7FF)
      ..strokeWidth = 3
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);

    final fillPaint = Paint()
      ..shader = LinearGradient(
        colors: [
          const Color(0xFFDDB7FF).withValues(alpha: 0.3),
          const Color(0xFFDDB7FF).withValues(alpha: 0.0),
        ],
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
      ).createShader(Rect.fromLTWH(0, 0, size.width, size.height))
      ..style = PaintingStyle.fill;

    final path = Path();
    final fillPath = Path();

    path.moveTo(points[0].dx, points[0].dy);
    fillPath.moveTo(points[0].dx, size.height);
    fillPath.lineTo(points[0].dx, points[0].dy);

    for (int i = 0; i < points.length - 1; i++) {
      final cp1 = Offset((points[i].dx + points[i + 1].dx) / 2, points[i].dy);
      final cp2 = Offset((points[i].dx + points[i + 1].dx) / 2, points[i + 1].dy);
      path.cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, points[i + 1].dx, points[i + 1].dy);
      fillPath.cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, points[i + 1].dx, points[i + 1].dy);
    }

    fillPath.lineTo(points.last.dx, size.height);
    fillPath.close();

    canvas.drawPath(fillPath, fillPaint);
    canvas.drawPath(path, linePaint);

    // End dot
    canvas.drawCircle(points.last, 5, Paint()
      ..color = const Color(0xFFDDB7FF)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4));
    canvas.drawCircle(points.last, 4, Paint()..color = const Color(0xFFDDB7FF));
  }

  @override
  bool shouldRepaint(covariant _WeightChartPainter old) => old.logs != logs;
}

List<String> _waistChartLabels(List<Map<String, dynamic>> history) {
  final withWaist = history.where((r) => r['waist_cm'] != null).toList();
  if (withWaist.isEmpty) return [];
  final count = withWaist.length;
  final indices = count <= 6
      ? List.generate(count, (i) => i)
      : [0, count ~/ 4, count ~/ 2, count * 3 ~/ 4, count - 1];
  // (UX-14: the dates; [_ChartDateLabels] draws them. A row without a date
  // gave an empty slot before; it gives no label now.)
  return [
    for (final i in indices)
      if (DateTime.tryParse('${withWaist[i]['logged_at']}')?.toLocal()
          case final d?)
        '${_monthShort(d.month)} ${d.day}',
  ];
}

class _WaistChartPainter extends CustomPainter {
  final List<double> values;
  final List<Map<String, dynamic>> history;
  const _WaistChartPainter({required this.values, required this.history});

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final minV = values.reduce(math.min);
    final maxV = values.reduce(math.max);
    final range = (maxV - minV).clamp(1.0, double.infinity);

    final points = List.generate(values.length, (i) {
      final x = size.width * i / (values.length - 1);
      final y = size.height * (1 - (values[i] - minV) / range) * 0.8 + size.height * 0.1;
      return Offset(x, y);
    });

    final linePaint = Paint()
      ..color = const Color(0xFF4EDEA3)
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2);

    final path = Path();
    path.moveTo(points[0].dx, points[0].dy);
    for (int i = 0; i < points.length - 1; i++) {
      final cp1 = Offset((points[i].dx + points[i + 1].dx) / 2, points[i].dy);
      final cp2 = Offset((points[i].dx + points[i + 1].dx) / 2, points[i + 1].dy);
      path.cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, points[i + 1].dx, points[i + 1].dy);
    }
    canvas.drawPath(path, linePaint);

    final lastPt = points.last;
    final label = '${values.last.toStringAsFixed(1)}cm';
    final tooltipPaint = Paint()..color = const Color(0xFF2A2A2B)..style = PaintingStyle.fill;
    final tooltipRect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset(lastPt.dx - 28, lastPt.dy - 20), width: 56, height: 22),
      const Radius.circular(6));
    canvas.drawRRect(tooltipRect, tooltipPaint);

    final tp = TextPainter(
      text: TextSpan(text: label,
        style: const TextStyle(color: Color(0xFF4EDEA3), fontSize: 10, fontWeight: FontWeight.w700)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, Offset(lastPt.dx - 28 - tp.width / 2, lastPt.dy - 29));

    canvas.drawCircle(lastPt, 4, Paint()..color = const Color(0xFF4EDEA3));
  }

  @override
  bool shouldRepaint(_WaistChartPainter old) =>
      old.values != values;
}

// ── Ruler Slider ──────────────────────────────────────────────────────────────
class _RulerSlider extends StatefulWidget {
  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;
  /// The text drawn for a weight in kg (the figure and its unit), said as
  /// the ruler's value. M26 · W4 · M26-TRI-03.
  final String Function(double kg) say;
  const _RulerSlider({required this.value, required this.min,
    required this.max, required this.onChanged, required this.say});

  @override
  State<_RulerSlider> createState() => _RulerSliderState();

  /// The tallest tick (36) and the gap under it (4), a label at this text
  /// size, and room around them; never less than the 64 it always had.
  static double heightFor(BuildContext context) {
    final label = TextPainter(
      text: const TextSpan(text: '250', style: _rulerLabelStyle),
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final height = 36 + 4 + label.height + 12;
    label.dispose();
    return math.max(64.0, height);
  }
}

const _rulerLabelStyle =
    TextStyle(color: _C.outline, fontSize: 9, fontWeight: FontWeight.w600);
const _weightFigureStyle = TextStyle(color: _C.onSurface, fontSize: 52,
    fontWeight: FontWeight.w800, letterSpacing: -2);
const _weightUnitStyle =
    TextStyle(color: _C.outline, fontSize: 20, fontWeight: FontWeight.w600);

/// A chart's date labels, spread under it: all of them when they fit the
/// width at this text size, otherwise the first and the last (the chart's
/// ends). Never cut, never shrunk (UX-14).
class _ChartDateLabels extends StatelessWidget {
  final List<String> labels;
  final TextStyle style;
  const _ChartDateLabels({required this.labels, required this.style});

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (boxCtx, box) {
        var shown = labels;
        final needed = labels.fold<double>(
            0, (sum, l) => sum + lineWidth(boxCtx, l, style) + 8);
        if (needed > box.maxWidth && labels.length > 2) {
          shown = [labels.first, labels.last];
        }
        return SpreadWrap(
          spacing: 8,
          children: [for (final l in shown) Text(l, style: style)],
        );
      });
}

/// A figure and its unit: on one baseline when both measure as fitting the
/// width, otherwise the unit under the figure (which may then wrap). Never
/// shrunk. QAX-UI (the Log Weight sheet) and UX-14 (the Weight tab).
class _FigureWithUnit extends StatelessWidget {
  final String figure;
  final String unit;
  final TextStyle figureStyle;
  const _FigureWithUnit(
      {required this.figure, required this.unit, required this.figureStyle});

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (boxCtx, box) {
        final f = Text(figure, textAlign: TextAlign.center, style: figureStyle);
        final u = Text(unit, style: _weightUnitStyle);
        final fits = lineWidth(boxCtx, figure, figureStyle) +
                6 + lineWidth(boxCtx, unit, _weightUnitStyle) <=
            box.maxWidth;
        if (!fits) return Column(children: [f, u]);
        return Row(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [f, const SizedBox(width: 6), u],
        );
      });
}

// M18 · R2-F5: the sheet measures with the core lineWidth, which merges the
// inherited DefaultTextStyle as the Text it measures does (its private copy
// measured the bare style).

class _RulerSliderState extends State<_RulerSlider> {
  late ScrollController _scrollCtrl;
  static const double _tickSpacing = 8.0;

  /// What one tick is worth. UX-12 (Mission 17): the ticks were drawn half a
  /// kilogram apart but read and set at a kilogram each, so the line stood
  /// over another weight than the figure (80 kg over "55").
  static const double _kgPerTick = 0.5;
  bool _isScrolling = false;

  @override
  void initState() {
    super.initState();
    final initialOffset =
        (widget.value - widget.min) / _kgPerTick * _tickSpacing;
    _scrollCtrl = ScrollController(initialScrollOffset: initialOffset);
    _scrollCtrl.addListener(_onScroll);
  }

  void _onScroll() {
    if (!_isScrolling) return;
    final v = _scrollCtrl.offset / _tickSpacing * _kgPerTick + widget.min;
    widget.onChanged(v.clamp(widget.min, widget.max));
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onScroll);
    _scrollCtrl.dispose();
    super.dispose();
  }

  /// A screen reader's step: the weight, and the ruler under the line with
  /// it. Not the member's drag, so [_onScroll] leaves the weight alone.
  void _stepTo(double kg) {
    widget.onChanged(kg);
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo((kg - widget.min) / _kgPerTick * _tickSpacing);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Both ends drawn: the last tick is [max] itself (UX-12).
    final totalTicks = ((widget.max - widget.min) / _kgPerTick).round() + 1;
    // M26 · W4 · M26-TRI-03: the weight was set only by a drag (a screen
    // reader's scroll is no drag, so `_onScroll` ignored it), and nothing
    // said it could be adjusted. The ruler is now a slider to a screen
    // reader: its value is the weight drawn above it ([say]), and increase /
    // decrease move it one tick ([_kgPerTick]) within [min]..[max], the
    // ruler with it. A weight off the ruler (none yet: 0) steps onto it.
    final v = widget.value;
    final up = v < widget.max
        ? (v + _kgPerTick).clamp(widget.min, widget.max).toDouble()
        : null;
    final down = v > widget.min
        ? (v - _kgPerTick).clamp(widget.min, widget.max).toDouble()
        : null;
    return Semantics(
      container: true,
      slider: true,
      value: widget.say(v),
      increasedValue: up == null ? null : widget.say(up),
      decreasedValue: down == null ? null : widget.say(down),
      onIncrease: up == null ? null : () => _stepTo(up),
      onDecrease: down == null ? null : () => _stepTo(down),
      child: LayoutBuilder(builder: (context, box) => Stack(
      alignment: Alignment.center,
      children: [
        // Scrollable ruler
        NotificationListener<ScrollNotification>(
          // Only a scroll the member starts (a drag, and the fling after
          // it) moves the weight. The ruler settling itself — a weight past
          // its end, opened — is not the member choosing 250 (UX-12: at its
          // own scale, 300 kg opens past the end).
          onNotification: (n) {
            if (n is ScrollStartNotification) {
              _isScrolling = n.dragDetails != null;
            } else if (n is ScrollEndNotification) {
              _isScrolling = false;
            }
            return false;
          },
          child: ListView.builder(
            controller: _scrollCtrl,
            scrollDirection: Axis.horizontal,
            itemCount: totalTicks,
            itemExtent: _tickSpacing,
            // Tick i is centred under the line at offset i × spacing: half
            // the RULER's width (not the screen's — the sheet is narrower)
            // less half a tick, on each side (UX-12).
            padding: EdgeInsets.symmetric(
              horizontal: math.max(0.0, box.maxWidth / 2 - _tickSpacing / 2)),
            itemBuilder: (_, i) {
              final val = widget.min + i * _kgPerTick;
              final isMajor = val % 5 == 0 && val == val.roundToDouble();
              final isMid   = val == val.roundToDouble();
              return Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      width: 1.5,
                      height: isMajor ? 36 : isMid ? 24 : 14,
                      color: isMajor
                          ? _C.primary.withValues(alpha: 0.8)
                          : isMid
                              ? _C.onSurfaceVar.withValues(alpha: 0.5)
                              : _C.outlineVar.withValues(alpha: 0.3),
                    ),
                    if (isMajor) ...[
                      const SizedBox(height: 4),
                      // QAX-UI-02 (Mission 17): the label is wider than its
                      // 8 dp tick. It wrapped a character a line and
                      // overflowed the column; it is now one line, centred
                      // over the tick and drawn past its sides.
                      OverflowBox(
                        fit: OverflowBoxFit.deferToChild,
                        maxWidth: double.infinity,
                        child: Text('${val.toInt()}',
                          maxLines: 1,
                          softWrap: false,
                          style: _rulerLabelStyle)),
                    ],
                  ],
                ),
              );
            },
          ),
        ),

        // Center indicator line
        Container(
          width: 2, height: 48,
          decoration: BoxDecoration(
            color: _C.primary,
            borderRadius: BorderRadius.circular(1),
            boxShadow: [
              BoxShadow(color: _C.primary.withValues(alpha: 0.6), blurRadius: 8),
            ],
          ),
        ),
      ],
    )));
  }
}

// ── Progress Premium FAB ──────────────────────────────────────────────────────
class _ProgressFab extends StatefulWidget {
  final VoidCallback onTap;
  const _ProgressFab({required this.onTap});
  @override
  State<_ProgressFab> createState() => _ProgressFabState();
}

class _ProgressFabState extends State<_ProgressFab>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _pulseAnim;
  late final Animation<double> _glowAnim;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this,
        duration: const Duration(milliseconds: 1600))..repeat(reverse: true);
    _pulseAnim = Tween<double>(begin: 1.0, end: 1.12)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));
    _glowAnim = Tween<double>(begin: 0.3, end: 0.7)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut));
  }

  @override
  void dispose() { _ctrl.dispose(); super.dispose(); }

  // M18 · 5.2: an icon-only "+" with no name, and no node of its own (its
  // tap went to the whole tab panel). It is named with the title of the
  // sheet it opens.
  @override
  Widget build(BuildContext context) {
    return MergeSemantics(child: Semantics(
      button: true,
      label: 'Log Weight',
      child: GestureDetector(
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
                BoxShadow(color: _C.inversePrimary.withValues(alpha: _glowAnim.value),
                  blurRadius: 24, spreadRadius: 2),
                BoxShadow(color: _C.primary.withValues(alpha: _glowAnim.value * 0.4),
                  blurRadius: 40, spreadRadius: 4),
              ],
            ),
            child: const Icon(Icons.add, color: Colors.white, size: 24),
          ),
        ),
      ),
    )));
  }
}

/// M25 · PS-I4-14 / PS-I4-20: what one signing of Body Progress's photos
/// found, and when it was asked.
typedef _SignedPhotos = ({
  String? front,
  String? side,
  String? back,
  Map<String, String> gallery,
  Set<String> unopened,
  Set<String> missing,
  Object? error,
  DateTime signedAt,
});
