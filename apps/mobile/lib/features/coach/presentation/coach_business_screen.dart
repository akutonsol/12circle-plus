import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException, Uint8List;
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/identity/landed_writes.dart';
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/observability/write_refused.dart';
import '../../../core/utils/decimal_input.dart';
import '../../../core/utils/photo_file_type.dart' show photoMimeOf;
import '../../../core/utils/storage_path_segment.dart' show changesUploadPath;
import '../../../core/widgets/line_width.dart';
import '../../../core/widgets/spread_wrap.dart';
import '../../auth/domain/auth_provider.dart' show confirmedProfileRead;

// ── Palette ───────────────────────────────────────────────────────────────────
const _bg    = Color(0xFF030303);
const _card  = Color(0xFF0E0B16);
const _brd   = Color(0xFF1A1020);
const _brand = Color(0xFFA855F7);
const _wht   = Colors.white;
const _mut   = Color(0xFFCFC2D6);

/// M26 · FIXR4 · R4N-2: what may follow `image/` (an RFC 7230 token, in the
/// lower case the picked end has here).
final _typeToken = RegExp(r"^[!#$%&'*+\-.^_`|~0-9a-z]+$");

// ── UC35 Coach Business Profile ───────────────────────────────────────────────
class CoachBusinessScreen extends StatefulWidget {
  const CoachBusinessScreen({super.key});
  @override
  State<CoachBusinessScreen> createState() => _CoachBusinessScreenState();
}

class _CoachBusinessScreenState extends State<CoachBusinessScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tab;
  final _db = Supabase.instance.client;

  // Profile fields
  final _bioCtrl = TextEditingController();
  final _priceCtrl = TextEditingController();
  final _yearsCtrl = TextEditingController();
  final _taglineCtrl = TextEditingController();
  List<String> _specialties = [];
  List<String> _certifications = [];
  bool _saving = false;
  bool _loading = true;
  Map<String, dynamic>? _profile;

  // P0-FL-57b · MERGE RULE for a refresh of the SAME coach (Retry, the reload
  // after a photo): a field the coach has not touched takes the fresh value; a
  // field they changed keeps what they typed until they save it. "Touched" is
  // "differs from what the server last confirmed for that field" (below).
  // Specialties follow the same rule as one list (also unsaved until Save).
  // Another coach or a sign-out clears it all ([_forget]).
  final _confirmedText = <TextEditingController, String>{};
  List<String> _confirmedSpecialties = [];

  /// Bumped by [_forget]: a write started before the form was dropped must not
  /// mark the form filled afterwards (even the same coach's) as saved.
  int _formEpoch = 0;

  /// Confirmed profile writes: a read that started before one of them may
  /// predate it, so it is read again instead of being applied.
  int _confirmedWrites = 0;

  /// The certification or invite dialog's route, from the moment it is opened
  /// (before its first frame): what is typed in it belongs to the coach it was
  /// opened for.
  Route<Object?>? _dialog;

  // Team members
  List<Map<String, dynamic>> _team = [];
  List<Map<String, dynamic>> _reviews = [];

  static const _specialtyOptions = [
    'Fat Loss', 'Muscle Building', 'Women\'s Fitness', 'Bikini Prep',
    'Strength Training', 'Nutrition Coaching', 'Functional Fitness',
    'Online Only', 'Powerlifting', 'HIIT', 'Yoga', 'Mobility',
  ];

  /// P0-FL-54 · the coach this screen belongs to: the one whose read is in
  /// flight or whose profile, team and reviews are shown. Null when signed out.
  ///
  /// Everything above is State, so it outlived a sign-out/sign-in: coach A's
  /// bio, price, certifications and photos stayed on screen for coach B, a
  /// late A read could land after B signed in, and Save/certifications/photo
  /// wrote A's state with `.eq('id', <B's id>)` — A's data into B's row.
  String? _owner;

  /// The coach whose data is in the form, team and reviews ([_owner] once
  /// their read landed). Every write refuses unless the signed-in id is this.
  String? _loadedFor;

  /// Bumped by every load and by every account change: a read that answers
  /// after a newer one started (or after the account changed) is dropped.
  int _loadSeq = 0;
  StreamSubscription<AuthState>? _authSub;

  /// M27 · D-02: a profile, certification or photo write made by another
  /// copy of this screen is read again when it lands (that copy may be gone:
  /// closed, or an account switch A -> B -> A).
  late final StreamSubscription<void> _landed;

  /// M27 · REVIEW_B2 F2: a refresh was asked for, or answered, while this
  /// screen's own Save was out; it is read once that Save is answered.
  bool _loadAfterSave = false;

  /// The coaches whose transformation photo is on its way. While the coach
  /// shown has one, a second tap would copy the same list and one of the two
  /// photos would be lost. Keyed per coach so another coach who signs in
  /// meanwhile is not shown "Adding…" for the previous coach's pick — and
  /// (r3) so that coach's own guard is still there when they come back.
  final _uploadingFor = <String>{};
  bool get _uploadingPhoto => _loadedFor != null && _uploadingFor.contains(_loadedFor);

  @override
  void initState() {
    super.initState();
    _tab = TabController(length: 4, vsync: this);
    _load();
    // Follow the session every write is filtered by. Same coach (token
    // refresh, the stream's replay of the current session) changes nothing.
    _authSub = _db.auth.onAuthStateChange.listen((_) => _followAccount(),
        onError: (Object e, StackTrace s) =>
            reportError('CoachBusinessScreen.onAuthStateChange', e, s));
    _landed = onLanded(LandedData.coachBusiness, () {
      if (!mounted) return;
      // REVIEW_B2 F2: not while this screen's own Save is out (a refresh
      // answered before that Save commits would be shown over it, and Save
      // keeps it): read once the Save is answered.
      if (_saving) {
        _loadAfterSave = true;
      } else {
        _load();
      }
    }, self: this);
  }

  void _followAccount() {
    if (!mounted) return;
    final uid = _db.auth.currentUser?.id;
    if (uid == _owner) return;
    _forget();
    if (uid == null) {
      _loadSeq++;
      setState(() {
        _loading = false;
        _loadError = _signedOutBody;
      });
      return;
    }
    _load();
  }

  /// Nothing of the previous coach's stays: form, lists, team, reviews.
  void _forget() {
    _closeDialog();
    _formEpoch++;
    _confirmedText.clear();
    _confirmedSpecialties = [];
    for (final c in [_bioCtrl, _priceCtrl, _yearsCtrl, _taglineCtrl]) {
      c.clear();
    }
    _specialties = [];
    _certifications = [];
    _profile = null;
    _team = [];
    _reviews = [];
    _owner = null;
    _loadedFor = null;
    _priceErrorText = null;
    _yearsErrorText = null;
  }

  /// P0-FL-57b: the open dialog goes with the coach it was opened for — at
  /// once (no closing animation still showing what they typed), and silently
  /// (the coach now signed in did not open it). Nothing is submitted.
  void _closeDialog() {
    final route = _dialog;
    _dialog = null;
    if (route != null && route.isActive) route.navigator?.removeRoute(route);
  }

  /// [showDialog], with the route known at once: one whose first frame has not
  /// been built yet closes with its coach too. One at a time (a second one
  /// would go untracked), and only over the signed-in coach's own profile;
  /// null when it did not open.
  Future<String?> _openDialog(String what, Widget dialog) {
    if (_dialog?.isActive ?? false) return Future.value();
    if (_requireShownCoach(what) == null) return Future.value();
    final nav = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<String>(
        context: context,
        builder: (_) => dialog,
        barrierColor: DialogTheme.of(context).barrierColor ?? Colors.black54,
        themes: InheritedTheme.capture(from: context, to: nav.context),
        traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop);
    _dialog = route;
    return nav.push(route);
  }

  /// [c] takes the server's value unless the coach changed it meanwhile.
  void _takeFresh(TextEditingController c, String fresh) {
    final touched = c.text != (_confirmedText[c] ?? '');
    _confirmedText[c] = fresh;
    if (!touched && c.text != fresh) c.text = fresh;
  }

  /// After the server confirmed a write for [uid] started at [epoch]: true
  /// when the form it was made from is still the one shown. If [uid]'s profile
  /// was dropped and (being) read again meanwhile, that read may predate the
  /// write, so it is read once more.
  bool _writeConfirmed(String uid, int epoch) {
    if (!mounted) return false;
    if (epoch == _formEpoch && _loadedFor == uid) {
      _confirmedWrites++;
      return true;
    }
    if (_db.auth.currentUser?.id == uid) unawaited(_load());
    return false;
  }

  /// The signed-in coach's id when the shown data is theirs; otherwise says
  /// why nothing is written and returns null.
  String? _requireShownCoach(String what) {
    final uid = _requireSignedIn();
    if (uid == null) return null;
    if (uid != _loadedFor) {
      _say(_otherAccount(what), error: true);
      return null;
    }
    return uid;
  }

  /// The shown data belongs to the coach signed in now.
  bool get _showsSignedInCoach =>
      _loadedFor != null && _loadedFor == _db.auth.currentUser?.id;

  @override
  void dispose() {
    _authSub?.cancel();
    _landed.cancel();
    _tab.dispose();
    _bioCtrl.dispose(); _priceCtrl.dispose();
    _yearsCtrl.dispose(); _taglineCtrl.dispose();
    _priceFocus.dispose(); _yearsFocus.dispose();
    super.dispose();
  }

  final _priceFocus = FocusNode(debugLabel: 'business price');
  final _yearsFocus = FocusNode(debugLabel: 'business years');

  /// True while a certification write is on its way: a second add/remove is
  /// ignored so two optimistic updates never race each other, and Save is
  /// disabled — Save writes the whole certifications list, so a Save sent
  /// during a cert write would carry the optimistic list, and if that cert
  /// write then failed and rolled back, the database would keep a list the
  /// screen no longer shows. The other direction: while Save is in flight,
  /// cert add/remove are ignored.
  bool _certWriteInFlight = false;

  // ── What happened, said plainly ───────────────────────────────────────────
  // A failed read is never an editable blank form (one Save would overwrite
  // the coach's real profile with blanks), and nothing says "updated/added"
  // unless the server returned the row it changed — RLS filters a refused
  // update to 0 rows without an error.
  static const _signedOutMsg = "You're signed out — sign in again to save.";
  static const _signedOutBody =
      "You're signed out — sign in again to see your business profile.";

  /// A write refused because the shown profile is no longer the signed-in
  /// coach's (another account signed in since it was read).
  static String _otherAccount(String what) =>
      "Couldn't $what — you're signed in to a different account now. "
      'Nothing was changed. Check the profile shown, then try again.';

  /// The invite started for [uid] may still go on: [uid] is still the coach
  /// signed in and the coach whose team was shown (the screen may be gone).
  bool _stillInvitingAs(String uid) =>
      _db.auth.currentUser?.id == uid && _loadedFor == uid;
  static const _priceError = 'Enter a monthly price in dollars, e.g. 150.';
  static const _yearsError = 'Enter years of experience as a whole number, e.g. 5.';
  static const _bothError =
      'Enter the monthly price in dollars (e.g. 150) and years of experience '
      'as a whole number (e.g. 5).';
  static const _checkConnection = 'Check your connection and try again.';
  static const _tryLater =
      'Try again in a moment. If it keeps happening, contact support.';
  static const _blankKept =
      'Profile updated. A blank price or years field keeps its saved value.';
  static const _inviteEmailNotSent =
      "Invite saved, but the email couldn't be sent — ask them to check back, "
      'or send the invite again later.';

  /// "Couldn't WHAT — NEXT STEP." for a thrown failure.
  static String _couldnt(String what, Object e) => isNetworkFailure(e)
      ? "Couldn't $what — check your connection and try again."
      : "Couldn't $what — try again in a moment. If it keeps happening, "
          'contact support.';

  /// "Couldn't WHAT — nothing was changed." for a 0-row write.
  static String _couldntNothingChanged(String what) =>
      "Couldn't $what — nothing was changed. $_tryLater";

  /// Whole numbers read back as "149", not "149.0".
  static String _numText(Object? v) =>
      v is num && v.isFinite && v == v.roundToDouble()
          ? v.toInt().toString()
          : (v ?? '').toString();

  /// M17 · MNY-3: a stored price, to the cent the field reads (149.5 is
  /// "149.5", 149 is "149"): one saved with more decimals is put back to the
  /// cent, so the price reader does not refuse it on the next Save.
  static String _priceText(Object? v) =>
      v is num && v.isFinite ? decimalFieldText(v) : _numText(v);

  /// Set when the last load did not produce the coach's profile. While set,
  /// the form and Save are not shown.
  String? _loadError;
  String? _priceErrorText;
  String? _yearsErrorText;

  /// The signed-in coach's id, or null after telling them they are signed out.
  String? _requireSignedIn() {
    final uid = _db.auth.currentUser?.id;
    if (uid == null) _say(_signedOutMsg, error: true);
    return uid;
  }

  void _say(String msg,
      {bool error = false, SnackBarAction? action, bool long = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(_snack(msg, error: error, action: action, long: long));
  }

  /// The one SnackBar style on this screen (also used where only a captured
  /// messenger is available, e.g. after a dialog closed). With an [action]
  /// it stays longer (time to reach it) but still goes by itself; so does a
  /// [long] text.
  static SnackBar _snack(String msg,
          {bool error = false, SnackBarAction? action, bool long = false}) =>
      SnackBar(
          content: Text(msg),
          action: action,
          persist: action == null ? null : false,
          duration: action == null && !long
              ? const Duration(milliseconds: 4000)
              : const Duration(seconds: 10),
          backgroundColor:
              error ? const Color(0xFFFFB4AB) : const Color(0xFF6FFBBE));

  void _clearPriceError() {
    if (_priceErrorText != null) setState(() => _priceErrorText = null);
  }

  void _clearYearsError() {
    if (_yearsErrorText != null) setState(() => _yearsErrorText = null);
  }

  /// Brings the Profile tab back (if needed) and then focuses [node].
  void _focusOnProfileTab(FocusNode node) {
    if (_tab.index == 0 && !_tab.indexIsChanging) {
      node.requestFocus();
      return;
    }
    void onTab() {
      if (_tab.indexIsChanging || _tab.index != 0) return;
      _tab.removeListener(onTab);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) node.requestFocus();
      });
    }
    _tab.addListener(onTab);
    if (_tab.index != 0) _tab.animateTo(0);
  }

  /// True only when an update's `.select('id')` returned the changed row (RLS
  /// filters a refused update to 0 rows without an error). Each update keeps
  /// its column keys literal at the call site so the schema contract guard
  /// can read which `user_profiles` columns this screen writes.
  bool _changedRow(Object? rows) => (rows as List).isNotEmpty;

  /// True while the read numbered [seq] for [uid] is still the one to apply:
  /// no newer load started and [uid] is still the signed-in coach.
  bool _isCurrentLoad(int seq, String uid) =>
      mounted && seq == _loadSeq && _db.auth.currentUser?.id == uid;

  Future<void> _load() async {
    // r3 · a Retry SnackBar can outlive the screen: nothing to load into.
    if (!mounted) return;
    final uid = _db.auth.currentUser?.id;
    final seq = ++_loadSeq;
    if (uid == null) {
      _forget();
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = _signedOutBody;
        });
      }
      return;
    }
    // A refresh of the coach already shown keeps what is shown until the new
    // read lands (and if it fails). Anyone else starts from nothing.
    final refresh = _loadedFor == uid;
    final writes = _confirmedWrites;
    if (!refresh) {
      _forget();
      _owner = uid;
      _loading = true;
      _loadError = null;
      if (mounted) setState(() {});
    }
    try {
      final profileData = await _db.from('user_profiles').select('*').eq('id', uid).maybeSingle();
      if (!_isCurrentLoad(seq, uid)) return;
      if (profileData == null) {
        // No row came back: the profile was not read, so there is nothing
        // the form may show or save over.
        throw StateError('user_profiles: no row for the signed-in coach');
      }
      // P0-FL-54: only this coach's own row fills the screen.
      if (confirmedProfileRead(AsyncData(profileData), _db.auth.currentUser) ==
          null) {
        throw StateError('user_profiles: the row read is not the signed-in coach');
      }
      // Wave 1 (migration 132): a team lead no longer reads `user_profiles`, so
      // the embedded resource above this line used to return nothing. D1(iii)
      // limits a lead to the minimum-necessary columns, which are served by
      // `team_member_profiles` — and a PostgREST embed cannot traverse a view,
      // so this is a two-step read. The rows are re-shaped under the same
      // `user_profiles` key the team tab already renders.
      final memberships = await _db.from('coach_team_members')
          .select()
          .eq('coach_id', uid);
      // M33 · PK-1 (D5): after EVERY await, not only the first and the last
      // (the `readAsClientPageOwner` rule, M32 OW-2): another coach signed in
      // (or this one signed out) while a read was out, and the next would go
      // out with their token, filtered on this coach's id and team. A newer
      // load of the same coach makes the same reads itself.
      if (!_isCurrentLoad(seq, uid)) return;
      final memberIds = List<Map<String, dynamic>>.from(memberships as List)
          .map((m) => m['member_id'] as String?)
          .whereType<String>()
          .toList();
      final rosterProfiles = memberIds.isEmpty
          ? const <Map<String, dynamic>>[]
          : List<Map<String, dynamic>>.from(await _db
              .from('team_member_profiles')
              .select('id, first_name, last_name, email, avatar_url')
              .inFilter('id', memberIds) as List);
      if (!_isCurrentLoad(seq, uid)) return; // M33 · PK-1 (D5), as above
      final profileById = {
        for (final r in rosterProfiles) r['id'] as String: r,
      };
      final teamData = [
        for (final m in List<Map<String, dynamic>>.from(memberships as List))
          {...m, 'user_profiles': profileById[m['member_id'] as String?] ?? const {}},
      ];
      final reviewData = await _db
          .from('coach_reviews')
          .select('*, public_profiles!client_id(first_name, last_name, avatar_url)')
          .eq('coach_id', uid)
          .order('created_at', ascending: false);
      // Every await above is a point where the account can change or a newer
      // load can start: only the current one is applied.
      if (!mounted || !_isCurrentLoad(seq, uid)) return;
      // A write confirmed since this read began may be missing from it.
      if (writes != _confirmedWrites) return _load();
      // REVIEW_B2 F2: a refresh answered while this screen's own Save is out
      // may predate that Save, which then keeps it: read again after it.
      if (refresh && _saving) {
        // M27 · REVIEW_B2b F2: Save never writes the photos, so the list
        // read now is taken: a photo added before the Save answers copies
        // it (an unconfirmed photo's own read is one of these).
        setState(() => _profile = {
              ...?_profile,
              'transformation_photo_urls':
                  profileData['transformation_photo_urls'],
            });
        _loadAfterSave = true;
        return;
      }
      final team = teamData;
      final p = profileData;
      if (!refresh) {
        // Not the coach whose form was shown: nothing to merge. Text or a tap
        // that reached the previous coach's fields after they were dropped
        // (before the form was rebuilt) is theirs, not an edit of this one.
        for (final c in [_bioCtrl, _priceCtrl, _yearsCtrl, _taglineCtrl]) {
          c.clear();
        }
        _specialties = [];
      }
      _takeFresh(_bioCtrl, p['bio'] as String? ?? '');
      _takeFresh(_priceCtrl, _priceText(p['pricing_monthly']));
      _takeFresh(_yearsCtrl, _numText(p['years_experience']));
      _takeFresh(_taglineCtrl, p['tagline'] as String? ?? '');
      final specialties = List<String>.from(p['specialties'] as List? ?? []);
      final chosen = _specialties.toSet(), was = _confirmedSpecialties.toSet();
      if (chosen.length == was.length && chosen.containsAll(was)) {
        _specialties = specialties;
      }
      _confirmedSpecialties = List<String>.from(specialties);
      // While a certification is being written the list shown is ahead of any
      // read; its own outcome settles it.
      if (!refresh || !_certWriteInFlight) {
        _certifications = List<String>.from(p['certifications'] as List? ?? []);
      }
      setState(() {
        _profile = p;
        _team = List<Map<String, dynamic>>.from(team as List);
        _reviews = List<Map<String, dynamic>>.from(reviewData as List);
        _owner = uid;
        _loadedFor = uid;
        _loading = false;
        _loadError = null;
      });
    } catch (e, s) {
      reportError('CoachBusinessScreen._load', e, s);
      if (!mounted || !_isCurrentLoad(seq, uid)) return;
      if (_loadedFor == uid) {
        // A failed refresh of the coach already shown: keep what is shown
        // (it is still this coach's last confirmed profile) and say so.
        _say(_couldnt('refresh your business profile', e),
            error: true,
            action: SnackBarAction(
                label: 'Retry', textColor: _bg, onPressed: _load));
        return;
      }
      setState(() {
        _loading = false;
        _loadError = isNetworkFailure(e) ? _checkConnection : _tryLater;
      });
    }
  }

  Future<void> _save() async {
    if (_loadError != null || _loading || _saving || _certWriteInFlight) return;
    // Validate before anything is written. An empty field is left out of the
    // update (the stored value stays); a non-empty one must be a number >= 0.
    // An explicit 0 price is still written as 0 (Decision 18 is open).
    final priceText = _priceCtrl.text.trim();
    final yearsText = _yearsCtrl.text.trim();
    // M17 · MNY-3: read as every other price is (MNY-1) — `double.tryParse`
    // saved "1e3" as $1,000 and "149.999" with three decimals, and refused
    // "149,99". Anything parsePriceInput refuses ("abc", "-5") is null here.
    final price = priceText.isEmpty ? null : parsePriceInput(priceText);
    final years = yearsText.isEmpty ? null : int.tryParse(yearsText);
    final priceBad = priceText.isNotEmpty && price == null;
    final yearsBad = yearsText.isNotEmpty && (years == null || years < 0);
    setState(() {
      _priceErrorText = priceBad ? _priceError : null;
      _yearsErrorText = yearsBad ? _yearsError : null;
    });
    if (priceBad || yearsBad) {
      _focusOnProfileTab(priceBad ? _priceFocus : _yearsFocus);
      _say(
          priceBad && yearsBad
              ? '$_bothError Nothing was saved.'
              : priceBad
                  ? '$_priceError Nothing was saved.'
                  : '$_yearsError Nothing was saved.',
          error: true);
      return;
    }
    // P0-FL-54: the form must be the signed-in coach's (it is what is saved).
    final uid = _requireShownCoach('save your profile');
    if (uid == null) return;
    final epoch = _formEpoch;
    // As typed: what a later refresh compares with (text typed while this is
    // on its way stays "touched").
    final sent = {
      _bioCtrl: _bioCtrl.text,
      _taglineCtrl: _taglineCtrl.text,
      if (price != null) _priceCtrl: _priceCtrl.text,
      if (years != null) _yearsCtrl: _yearsCtrl.text,
    };
    final bio = _bioCtrl.text.trim();
    final tagline = _taglineCtrl.text.trim();
    final specialties = List<String>.from(_specialties);
    final certifications = List<String>.from(_certifications);
    setState(() => _saving = true);
    try {
      final saved = _changedRow(await _db.from('user_profiles').update({
        'bio': bio,
        if (price != null) 'pricing_monthly': price,
        if (years != null) 'years_experience': years,
        'tagline': tagline,
        'specialties': specialties,
        'certifications': certifications,
      }).eq('id', uid).select('id'));
      // The account changed while this was in flight: what is shown now is
      // another coach's, so nothing here is updated or announced over it.
      if (!saved) {
        if (_loadedFor != uid) return;
        _say(_couldntNothingChanged('save your profile'), error: true);
        return;
      }
      // M27 · D-02: other copies read the saved profile; this one shows it
      // below (or reads it again).
      sayLanded(LandedData.coachBusiness, uid, from: this);
      if (!_writeConfirmed(uid, epoch)) {
        if (_loadedFor == uid) _say('Profile updated!');
        return;
      }
      _confirmedText.addAll(sent);
      _confirmedSpecialties = specialties;
      // What the server now holds, so a later blank field puts back the value
      // that is actually saved (not the one read when the screen opened).
      _profile = {
        ...?_profile,
        'bio': bio,
        if (price != null) 'pricing_monthly': price,
        if (years != null) 'years_experience': years,
        'tagline': tagline,
        'specialties': specialties,
        'certifications': certifications,
      };
      // A blank price/years was left out of the update, so the stored value
      // stands. Show it again instead of a blank field under "updated" — and
      // explain only when a field was actually refilled: with nothing saved
      // the field stays blank and there is nothing to explain.
      var refilled = false;
      if (mounted) {
        setState(() {
          if (price == null && _priceCtrl.text.trim().isEmpty) {
            final kept = _priceText(_profile?['pricing_monthly']);
            if (kept.isNotEmpty) {
              _priceCtrl.text = _confirmedText[_priceCtrl] = kept;
              refilled = true;
            }
          }
          if (years == null && _yearsCtrl.text.trim().isEmpty) {
            final kept = _numText(_profile?['years_experience']);
            if (kept.isNotEmpty) {
              _yearsCtrl.text = _confirmedText[_yearsCtrl] = kept;
              refilled = true;
            }
          }
        });
      }
      _say(refilled ? _blankKept : 'Profile updated!');
    } catch (e, s) {
      reportError('CoachBusinessScreen._save', e, s);
      if (_loadedFor == uid) {
        _say(_couldnt('save your profile', e), error: true);
      }
    } finally {
      if (mounted) setState(() => _saving = false);
      // REVIEW_B2 F2: what landed while the Save was out is read now.
      if (mounted && _loadAfterSave) {
        _loadAfterSave = false;
        _load();
      }
    }
  }

  static const _photoFileLeft =
      'A copy may remain in storage — mention it to support.';
  static const _photoUnconfirmed =
      "Couldn't confirm the photo was added — look for it here before adding "
      'it again.';

  /// [uid] is the coach signed in and the coach shown.
  bool _shows(String uid) => _showsSignedInCoach && _loadedFor == uid;

  /// The picked photo's name and bytes; null when the coach cancelled (nothing
  /// is said) or it could not be picked or read (recorded and said).
  Future<(String, Uint8List)?> _pickPhoto(String uid) async {
    final XFile? img;
    try {
      img = await ImagePicker()
          .pickImage(source: ImageSource.gallery, imageQuality: 80);
    } catch (e, s) {
      reportError('CoachBusinessScreen._pickPhoto', e, s);
      if (_shows(uid)) {
        _say(
            e is PlatformException && e.code.endsWith('_access_denied')
                ? "Couldn't open your photos — allow photo access in Settings, "
                    'then try again.'
                : _couldnt('open your photos', e),
            error: true);
      }
      return null;
    }
    if (img == null) return null;
    try {
      // Use bytes + uploadBinary so this works on web as well as native.
      return (img.name, await img.readAsBytes());
    } catch (e, s) {
      reportError('CoachBusinessScreen._pickPhoto.read', e, s);
      if (_shows(uid)) _say(_couldnt('use that photo', e), error: true);
      return null;
    }
  }

  /// The database answered and refused: nothing was written. Anything else —
  /// no answer, one with no error code of its own (postgrest then gives the
  /// bare HTTP status, e.g. a gateway's 408 or 504), or a code that says the
  /// connection or the server went away or broke (PGRST00x, PGRSTX; SQLSTATE
  /// 08, 57P, 58, XX, 40003) — says nothing about the write.
  /// (M24 · X2b: the rule itself is shared, unchanged, as `writeRefused`.)
  static bool _refused(Object e) => writeRefused(e);

  /// Removes exactly [path], the object this tap uploaded for [uid]. True when
  /// it is gone; a failure is recorded and never makes the photo a success.
  ///
  /// Only as [uid]: with another account (or none) signed in, nothing is sent
  /// under their login — the file is kept and recorded.
  ///
  /// `remove` answers with what it removed and does not throw for an object it
  /// may not delete, so an empty answer is checked in the folder's listing, by
  /// exact name (`exists` would read any 400 as "not there"): gone is fine,
  /// still there is a failure. The listing is believed only while [uid] is
  /// signed in — for anyone else "not found" can also mean "not yours to see".
  Future<bool> _removeUploaded(String path, String uid) async {
    const origin = 'CoachBusinessScreen._removeUploaded';
    final bucket = _db.storage.from('coach-media');
    final slash = path.lastIndexOf('/');
    final name = path.substring(slash + 1);
    bool isOwner() => _db.auth.currentUser?.id == uid;
    try {
      if (isOwner()) {
        if ((await bucket.remove([path])).isNotEmpty) return true;
        if (isOwner()) {
          final found = await bucket.list(
              path: path.substring(0, slash),
              searchOptions: SearchOptions(search: name));
          if (isOwner() && !found.any((f) => f.name == name)) return true;
        }
      }
      reportError(
          origin,
          StateError('coach-media: an uploaded photo that is in no profile '
              'was not removed'));
    } catch (e, s) {
      reportError(origin, e, s);
    }
    return false;
  }

  Future<void> _uploadTransformationPhoto() async {
    // FL-55: one photo at a time — two uploads each copied the same list and
    // the second write dropped the first photo.
    if (_uploadingPhoto) return;
    // P0-FL-54: the list copied below must be the signed-in coach's.
    final uid = _requireShownCoach('add the photo');
    if (uid == null) return;
    setState(() => _uploadingFor.add(uid));
    // Set once the object is in storage: from then on every way out that
    // certainly does not put it in the profile removes it again (P0-FL-57b).
    String? uploaded;
    try {
      final picked = await _pickPhoto(uid);
      // Cancelled (nothing said), or the failure was said. The picker can stay
      // open a long time: still the same coach? If not, nothing is written,
      // and nothing is said to the coach shown now (they did not tap Add
      // Photo).
      if (picked == null || !_shows(uid)) return;
      final (name, bytes) = picked;
      final end = (name.contains('.') ? name.split('.').last : 'jpg').toLowerCase();
      // M26 · FOLLOW3 · M26-W3R-F1: an end that could change which object is
      // named (`\ / % # ?`: another coach's folder, or a cut key) is not put
      // in the key. It goes up as a name with no end does, `.jpg`.
      final ext = changesUploadPath(end) ? 'jpg' : end;
      final path = 'coach-transformations/$uid/${DateTime.now().millisecondsSinceEpoch}.$ext';
      // M25 · W45b · A3 (PS-I4-17, the type only): a known photo type is sent
      // as its real type (`image/jpg` is not one); anything else as before.
      // The key keeps the name's own end (the S5 tests rely on it).
      // M26 · FIXR4 · R4N-2: an end that cannot be written in a type (empty,
      // `jpg (1)`, `15 pm`) made the upload throw before it was sent: image/jpeg.
      final type = const ['jpg', 'jpeg', 'png', 'webp', 'heic'].contains(ext) ||
              !_typeToken.hasMatch(ext)
          ? photoMimeOf(ext)
          : 'image/$ext';
      await _db.storage.from('coach-media').uploadBinary(path, bytes,
          fileOptions: FileOptions(contentType: type, upsert: true));
      uploaded = path;
      final url = _db.storage.from('coach-media').getPublicUrl(path);
      // The list is copied from the profile shown, so it must still be this
      // coach's — otherwise another coach's photos would be written here.
      if (!_shows(uid)) {
        await _removeUploaded(path, uid);
        return;
      }
      final epoch = _formEpoch;
      final current = List<String>.from(_profile?['transformation_photo_urls'] as List? ?? []);
      current.add(url);
      final saved = _changedRow(await _db
          .from('user_profiles')
          .update({'transformation_photo_urls': current})
          .eq('id', uid)
          .select('id'));
      if (!saved) {
        final gone = await _removeUploaded(path, uid);
        if (!_shows(uid)) return; // another coach is shown now
        _say(
            gone
                ? _couldntNothingChanged('add the photo')
                : "Couldn't add the photo — try again in a moment. If it keeps "
                    'happening, contact support. $_photoFileLeft',
            error: true,
            long: !gone);
        return;
      }
      // M27 · D-02: other copies read the photos; this one shows them below.
      sayLanded(LandedData.coachBusiness, uid, from: this);
      if (!_writeConfirmed(uid, epoch)) {
        if (mounted && _shows(uid)) _say('Photo added');
        return;
      }
      // What the server now holds, kept even if the refresh below fails.
      setState(() => _profile = {...?_profile, 'transformation_photo_urls': current});
      _say('Photo added');
      await _load();
    } catch (e, s) {
      const origin = 'CoachBusinessScreen._uploadTransformationPhoto';
      final path = uploaded;
      if (path == null) {
        reportError(origin, e, s);
        if (_shows(uid)) _say(_couldnt('add the photo', e), error: true);
        return;
      }
      // Removed only when the photo is certainly not in the profile. Otherwise
      // the update may have landed, or may still land after any read, and
      // removing the file would leave a broken photo on the coach's public
      // profile: the file is kept (it may be an orphan) and recorded.
      if (!_refused(e)) {
        reportError('$origin.unconfirmed', e, s);
        // M27 · D-02: read again below; so do the other copies.
        sayLanded(LandedData.coachBusiness, uid, from: this);
        if (!_shows(uid)) return;
        _say(_photoUnconfirmed, error: true, long: true);
        await _load(); // the next photo is added to the list read now
        return;
      }
      reportError(origin, e, s);
      final gone = await _removeUploaded(path, uid);
      if (!_shows(uid)) return;
      final said = _couldnt('add the photo', e);
      _say(gone ? said : '$said $_photoFileLeft', error: true, long: !gone);
    } finally {
      // Only this coach's own guard is cleared (another coach may have
      // started a photo of their own meanwhile).
      if (mounted) {
        setState(() => _uploadingFor.remove(uid));
      } else {
        _uploadingFor.remove(uid);
      }
    }
  }

  void _toggleSpecialty(String s) => setState(() =>
    _specialties.contains(s) ? _specialties.remove(s) : _specialties.add(s));

  // Certifications persist immediately (no dependence on the Save button, and
  // safe against a reload re-reading the list from the DB).
  Future<void> _persistCerts(List<String> next,
      {required String what, String? forCoach}) async {
    if (_certWriteInFlight || _saving) return;
    // P0-FL-54: [next] is built from the list shown, so it must be the
    // signed-in coach's — and, from the dialog, the coach it was opened for.
    final uid = _requireShownCoach(what);
    if (uid == null) return;
    if (forCoach != null && forCoach != uid) {
      _say(_otherAccount(what), error: true);
      return;
    }
    final epoch = _formEpoch;
    setState(() {
      _certWriteInFlight = true;
      _certifications = next;
    });
    String? failure;
    try {
      final saved = _changedRow(await _db
          .from('user_profiles')
          .update({'certifications': next})
          .eq('id', uid)
          .select('id'));
      // M27 · D-02: other copies read the saved list; this one shows it.
      if (saved) sayLanded(LandedData.coachBusiness, uid, from: this);
      if (!saved) {
        failure = _couldntNothingChanged(what);
      } else if (_writeConfirmed(uid, epoch)) {
        // What the server now holds (a later refresh or rollback starts here).
        _profile = {...?_profile, 'certifications': next};
      }
    } catch (e, s) {
      reportError('CoachBusinessScreen._persistCerts', e, s);
      failure = _couldnt(what, e);
    } finally {
      if (mounted) {
        setState(() => _certWriteInFlight = false);
      } else {
        _certWriteInFlight = false;
      }
    }
    // Rolled back only onto the same coach's list: after an account change
    // the list shown is another coach's. Back to what was last read or saved.
    if (failure != null && mounted && _loadedFor == uid) {
      setState(() => _certifications =
          List<String>.from(_profile?['certifications'] as List? ?? []));
      _say(failure, error: true);
    }
  }

  Future<void> _addCertification(String cert, {String? forCoach}) {
    final c = cert.trim();
    if (c.isEmpty || _certifications.contains(c)) return Future.value();
    return _persistCerts([..._certifications, c],
        what: 'add the certification', forCoach: forCoach);
  }

  Future<void> _removeCertification(String cert) =>
    _persistCerts(_certifications.where((c) => c != cert).toList(),
        what: 'remove the certification');

  @override
  Widget build(BuildContext context) {
    // P0-FL-54: between a sign-in and its auth event reaching this screen the
    // data may still be the previous coach's — it is not shown meanwhile.
    final loading = _loading ||
        (_loadError == null && _loadedFor != null && !_showsSignedInCoach);
    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _card, elevation: 0,
        leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new_rounded, color: _wht, size: 20),
        tooltip: 'Back',
          onPressed: () => Navigator.pop(context)),
        title: const Text('Business Profile', style: TextStyle(color: _wht, fontSize: 17, fontWeight: FontWeight.w700)),
        actions: [
          if (!loading && _loadError == null) TextButton(
            onPressed: _saving || _certWriteInFlight ? null : _save,
            child: _saving
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(color: _brand, strokeWidth: 2))
                : const Text('Save', style: TextStyle(color: _brand, fontWeight: FontWeight.w700))),
        ],
        bottom: TabBar(
          controller: _tab,
          indicatorColor: _brand, labelColor: _wht,
          unselectedLabelColor: _mut,
          tabs: const [Tab(text: 'Profile'), Tab(text: 'Specialties'), Tab(text: 'Team'), Tab(text: 'Reviews')],
        ),
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator(
              color: _brand, semanticsLabel: 'Loading your business profile'))
          : _loadError != null
          // Signed out is not a failed load, and retrying changes nothing.
          ? _loadError == _signedOutBody
              ? const _LoadFailed(
                  title: "You're signed out", message: _signedOutBody)
              : _LoadFailed(message: _loadError!, onRetry: _load)
          : TabBarView(controller: _tab, children: [
              _ProfileTab(
                bioCtrl: _bioCtrl, priceCtrl: _priceCtrl,
                yearsCtrl: _yearsCtrl, taglineCtrl: _taglineCtrl,
                priceError: _priceErrorText, yearsError: _yearsErrorText,
                priceFocus: _priceFocus, yearsFocus: _yearsFocus,
                onPriceChanged: _clearPriceError,
                onYearsChanged: _clearYearsError,
                certifications: _certifications,
                transformationUrls: List<String>.from(_profile?['transformation_photo_urls'] as List? ?? []),
                onAddCert: () => _showAddCert(),
                onRemoveCert: _removeCertification,
                onAddPhoto: _uploadTransformationPhoto,
                uploadingPhoto: _uploadingPhoto,
              ),
              _SpecialtiesTab(selected: _specialties, all: _specialtyOptions, onToggle: _toggleSpecialty),
              _TeamTab(team: _team, onInvite: _showInviteTeam),
              _ReviewsTab(reviews: _reviews, ratingAvg: (_profile?['rating_avg'] as num?)?.toDouble() ?? 0.0),
            ]),
    );
  }

  Future<void> _showAddCert() async {
    // The dialog owns its controller: disposing it here as soon as the route
    // popped left the closing animation rendering a disposed controller.
    // P0-FL-54: what is typed here is for the coach shown when it opened.
    final forCoach = _loadedFor;
    final text = await _openDialog(
        'add the certification',
        _AddCertDialog(
            existing: List<String>.unmodifiable(_certifications)));
    if (text != null && text.isNotEmpty) {
      await _addCertification(text, forCoach: forCoach);
    }
  }

  Future<void> _showInviteTeam() async {
    final messenger = ScaffoldMessenger.of(context);
    // P0-FL-54: the invite joins the team of the coach shown when it opened.
    final forCoach = _loadedFor;
    final email = await _openDialog('save the invite', const _InviteDialog());
    if (email == null || email.isEmpty) return;
    final uid = _db.auth.currentUser?.id;
    if (uid == null) {
      messenger.showSnackBar(_snack(_signedOutMsg, error: true));
      return;
    }
    if (uid != forCoach || uid != _loadedFor) {
      messenger.showSnackBar(
          _snack(_otherAccount('save the invite'), error: true));
      return;
    }
    try {
      await _db.from('coach_team_invites')
          .insert({'coach_id': uid, 'email': email, 'role': 'assistant_coach'});
    } catch (e, s) {
      // The invite was not saved, so no email goes out claiming one.
      reportError('CoachBusinessScreen._showInviteTeam', e, s);
      if (_stillInvitingAs(uid)) {
        messenger.showSnackBar(
            _snack(_couldnt('save the invite', e), error: true));
      }
      return;
    }
    // P0-FL-54 · the account may have changed while the insert was in
    // flight. The email goes out under the login of whoever is signed
    // in (it names them), so it is sent — and announced — only while
    // the inviting coach is still the one signed in and shown.
    if (!_stillInvitingAs(uid)) return;
    var ok = true;
    try {
      final res = await _db.functions.invoke('send-invite-email',
          body: {'email': email, 'type': 'team'});
      ok = (res.data is Map) && res.data['sent'] == true;
    } catch (e, s) {
      // The invite is saved; only its email failed (said below).
      // A refusal's `details` quote the mail provider (and maybe the address).
      reportError(
          'CoachBusinessScreen._showInviteTeam.email',
          e is FunctionException
              ? StateError('send-invite-email answered ${e.status}')
              : e,
          s);
      ok = false;
    }
    if (!_stillInvitingAs(uid)) return;
    messenger.showSnackBar(ok
        ? SnackBar(content: Text('Invite email sent to $email'))
        : _snack(_inviteEmailNotSent, error: true));
  }
}

/// Answers the typed email (trimmed); null when cancelled.
class _InviteDialog extends StatefulWidget {
  const _InviteDialog();
  @override
  State<_InviteDialog> createState() => _InviteDialogState();
}

class _InviteDialogState extends State<_InviteDialog> {
  final _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  /// Pops this dialog only while it is still open (see [_AddCertDialogState]).
  void _close([String? email]) {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.pop(context, email);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    backgroundColor: _card,
    title: const Text('Invite Team Member', style: TextStyle(color: _wht)),
    content: TextField(controller: _ctrl, style: const TextStyle(color: _wht),
      decoration: const InputDecoration(hintText: 'Email address', hintStyle: TextStyle(color: _mut))),
    actions: [
      TextButton(onPressed: _close, child: const Text('Cancel', style: TextStyle(color: _mut))),
      TextButton(onPressed: () => _close(_ctrl.text.trim()),
        child: const Text('Invite', style: TextStyle(color: _brand))),
    ],
  );
}

class _AddCertDialog extends StatefulWidget {
  /// Certifications already on the profile: adding one again is refused here,
  /// out loud, rather than silently ignored after the dialog closes.
  final List<String> existing;
  const _AddCertDialog({required this.existing});
  @override
  State<_AddCertDialog> createState() => _AddCertDialogState();
}

class _AddCertDialogState extends State<_AddCertDialog> {
  final _ctrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_rebuild);
  }

  void _rebuild() => setState(() {});

  @override
  void dispose() {
    _ctrl.removeListener(_rebuild);
    _ctrl.dispose();
    super.dispose();
  }

  String get _text => _ctrl.text.trim();
  bool get _duplicate => widget.existing.contains(_text);
  bool get _canAdd => _text.isNotEmpty && !_duplicate;

  /// Pops this dialog only while it is still open: a press that arrives after
  /// it was closed (FL-57b) must not pop the screen under it.
  void _close([String? text]) {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) {
      Navigator.pop(context, text);
    }
  }

  void _submit() {
    if (_canAdd) _close(_text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    backgroundColor: _card,
    title: const Text('Add Certification', style: TextStyle(color: _wht)),
    content: TextField(controller: _ctrl, autofocus: true, style: const TextStyle(color: _wht),
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => _submit(),
      decoration: InputDecoration(hintText: 'e.g. NASM-CPT',
        hintStyle: const TextStyle(color: _mut),
        errorText: _duplicate ? 'Already added' : null)),
    actions: [
      TextButton(onPressed: _close,
        child: const Text('Cancel', style: TextStyle(color: _mut))),
      TextButton(onPressed: _canAdd ? _submit : null,
        child: Text('Add', style: TextStyle(color: _canAdd ? _brand : _mut))),
    ],
  );
}

// A failed load is not an empty profile: no form, no Save, a way to retry.
class _LoadFailed extends StatelessWidget {
  final String title;
  final String message;
  /// Null: no Try again (nothing a retry could change, e.g. signed out).
  final VoidCallback? onRetry;
  const _LoadFailed({
    this.title = "Couldn't load your business profile",
    required this.message,
    this.onRetry,
  });

  @override
  // Scrolls so large text on a small phone never overflows; announced as a
  // live region so a screen reader hears that the load failed and why.
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(32),
      child: Semantics(
        liveRegion: true,
        container: true,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Icon(Icons.cloud_off_rounded, color: _mut, size: 40),
        const SizedBox(height: 12),
        Text(title,
          textAlign: TextAlign.center,
          style: const TextStyle(color: _wht, fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        Text(message, textAlign: TextAlign.center,
          style: const TextStyle(color: _mut, fontSize: 13)),
        if (onRetry != null) ...[
        const SizedBox(height: 16),
        OutlinedButton(
          onPressed: onRetry,
          style: OutlinedButton.styleFrom(
            foregroundColor: _brand, side: const BorderSide(color: _brand)),
          child: const Text('Try again', style: TextStyle(fontWeight: FontWeight.w700))),
        ],
        ]),
      ),
    ),
  );
}

class _ProfileTab extends StatelessWidget {
  final TextEditingController bioCtrl, priceCtrl, yearsCtrl, taglineCtrl;
  final String? priceError, yearsError;
  final FocusNode priceFocus, yearsFocus;
  final VoidCallback onPriceChanged, onYearsChanged;
  final List<String> certifications, transformationUrls;
  final VoidCallback onAddCert, onAddPhoto;
  final void Function(String) onRemoveCert;
  final bool uploadingPhoto;
  const _ProfileTab({
    required this.bioCtrl, required this.priceCtrl, required this.yearsCtrl,
    required this.taglineCtrl, required this.certifications,
    required this.transformationUrls, required this.onAddCert,
    required this.onRemoveCert, required this.onAddPhoto,
    required this.uploadingPhoto,
    required this.priceFocus, required this.yearsFocus,
    required this.onPriceChanged, required this.onYearsChanged,
    this.priceError, this.yearsError,
  });

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(20),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _Field('Tagline', taglineCtrl, 'Your one-line pitch to clients'),
      _Field('Bio', bioCtrl, 'Tell clients about your coaching style and background', maxLines: 5),
      _Field('Monthly Price (\$)', priceCtrl, '149', inputType: decimalKeyboard,
        errorText: priceError, focusNode: priceFocus, onChanged: onPriceChanged),
      _Field('Years Experience', yearsCtrl, '5', inputType: TextInputType.number,
        errorText: yearsError, focusNode: yearsFocus, onChanged: onYearsChanged),
      const SizedBox(height: 20),
      _SectionHeader('Certifications', onAdd: onAddCert,
          addLabel: 'Add certification'),
      const SizedBox(height: 8),
      if (certifications.isEmpty)
        const Text('No certifications yet — tap “+ Add”.',
          style: TextStyle(color: _mut, fontSize: 12)),
      Wrap(spacing: 8, runSpacing: 8, children: certifications.map((c) =>
        Chip(label: Text(c, style: const TextStyle(color: _wht, fontSize: 12)),
          backgroundColor: _brand.withValues(alpha: 0.2),
          side: const BorderSide(color: _brand),
          deleteIcon: const Icon(Icons.close, size: 14, color: _mut),
          onDeleted: () => onRemoveCert(c))).toList()),
      const SizedBox(height: 24),
      _SectionHeader('Transformation Photos', onAdd: onAddPhoto,
          addLabel: 'Add transformation photo', busy: uploadingPhoto),
      const SizedBox(height: 8),
      SizedBox(height: _addTile(context, uploadingPhoto).height, child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          ...transformationUrls.map((url) => Container(
            width: 100, height: 120, margin: const EdgeInsets.only(right: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              image: DecorationImage(image: NetworkImage(url), fit: BoxFit.cover)),
          )),
          // FL-55: a labelled button, disabled and announced while a photo is
          // on its way (a second tap used to start a second upload).
          Semantics(
            button: true,
            enabled: !uploadingPhoto,
            liveRegion: uploadingPhoto,
            // The visible words come first, so "tap Add Photo" (Voice
            // Control) finds it.
            label: uploadingPhoto
                ? 'Adding… transformation photo'
                : 'Add Photo, transformation photo',
            excludeSemantics: true,
            onTap: uploadingPhoto ? null : onAddPhoto,
            child: GestureDetector(
              onTap: uploadingPhoto ? null : onAddPhoto,
              child: Container(
                width: _addTile(context, uploadingPhoto).width,
                decoration: BoxDecoration(color: _card, borderRadius: BorderRadius.circular(12), border: Border.all(color: _brd, style: BorderStyle.solid)),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  uploadingPhoto
                      ? const SizedBox(width: 28, height: 28,
                          child: CircularProgressIndicator(color: _brand, strokeWidth: 2))
                      : const Icon(Icons.add_photo_alternate_rounded, color: _mut, size: 28),
                  const SizedBox(height: 4),
                  Text(uploadingPhoto ? 'Adding…' : 'Add Photo',
                      textAlign: TextAlign.center,
                      style: _addTileStyle),
                ]),
              ),
            ),
          ),
        ],
      )),
    ]),
  );
}

const _addTileStyle = TextStyle(color: _mut, fontSize: 11);

/// The "Add Photo" tile: 100 x 120 dp, or wider and taller when its words need
/// it. M17 · UX-22: at large text "Photo" was broken across lines and the
/// words overflowed the tile (from 2x). The photos share the list's height.
Size _addTile(BuildContext context, bool uploading) {
  final label = uploading ? 'Adding…' : 'Add Photo';
  // As the Text renders it: over the theme's style (its line height too).
  final style = DefaultTextStyle.of(context).style.merge(_addTileStyle);
  var width = 100.0;
  for (final word in label.split(' ')) {
    final w = lineWidth(context, word, _addTileStyle) + 2 + 8;
    if (w > width) width = w;
  }
  final text = TextPainter(
    text: TextSpan(text: label, style: style),
    textDirection: TextDirection.ltr,
    textAlign: TextAlign.center,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout(maxWidth: width - 2);
  // The icon (28), the gap (4), the words, the border (2) and room above
  // and below.
  final height = 28 + 4 + text.height + 2 + 24;
  text.dispose();
  return Size(width, height > 120 ? height : 120);
}

class _SpecialtiesTab extends StatelessWidget {
  final List<String> selected, all;
  final void Function(String) onToggle;
  const _SpecialtiesTab({required this.selected, required this.all, required this.onToggle});

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(20),
    child: Wrap(spacing: 10, runSpacing: 10, children: all.map((s) {
      final isOn = selected.contains(s);
      // M18 · VM-7: says whether it is chosen, as a button (it was colour only),
      // as the sign-up role chips do. Nothing drawn changes.
      return MergeSemantics(child: Semantics(
        button: true,
        selected: isOn,
        child: GestureDetector(
        onTap: () => onToggle(s),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          decoration: BoxDecoration(
            color: isOn ? _brand : _card,
            borderRadius: BorderRadius.circular(30),
            border: Border.all(color: isOn ? _brand : _brd)),
          child: Text(s, style: TextStyle(color: isOn ? _wht : _mut, fontWeight: FontWeight.w600, fontSize: 13)),
        ),
      )));
    }).toList()),
  );
}

// ── UC36: Team Coaching tab ───────────────────────────────────────────────────
class _TeamTab extends StatelessWidget {
  final List<Map<String, dynamic>> team;
  final VoidCallback onInvite;
  const _TeamTab({required this.team, required this.onInvite});

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(20),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Your Coaching Team', style: TextStyle(color: _wht, fontSize: 16, fontWeight: FontWeight.w700)),
      const SizedBox(height: 4),
      const Text('Add assistant coaches who can manage your clients.',
        style: TextStyle(color: _mut, fontSize: 13)),
      const SizedBox(height: 16),
      if (team.isEmpty)
        Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(color: _card, borderRadius: BorderRadius.circular(16), border: Border.all(color: _brd)),
          child: const Center(child: Column(children: [
            Text('👥', style: TextStyle(fontSize: 32)),
            SizedBox(height: 8),
            Text('No team members yet', style: TextStyle(color: _wht, fontSize: 15, fontWeight: FontWeight.w700)),
            SizedBox(height: 4),
            Text('Invite assistant coaches to help manage your clients', style: TextStyle(color: _mut, fontSize: 13), textAlign: TextAlign.center),
          ])),
        )
      else
        ...team.map((m) {
          final p = m['user_profiles'] as Map<String, dynamic>? ?? {};
          return Container(
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: _card, borderRadius: BorderRadius.circular(14), border: Border.all(color: _brd)),
            child: Row(children: [
              CircleAvatar(
                radius: 22, backgroundColor: _brand.withValues(alpha: 0.2),
                child: Text('${p['first_name']?[0] ?? '?'}', style: const TextStyle(color: _brand, fontWeight: FontWeight.w700))),
              const SizedBox(width: 12),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${p['first_name'] ?? ''} ${p['last_name'] ?? ''}'.trim(),
                  style: const TextStyle(color: _wht, fontSize: 14, fontWeight: FontWeight.w600)),
                Text(p['email'] as String? ?? '', style: const TextStyle(color: _mut, fontSize: 12)),
              ])),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(color: _brand.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(8)),
                child: Text(m['role'] as String? ?? 'assistant', style: const TextStyle(color: _brand, fontSize: 11, fontWeight: FontWeight.w600))),
            ]),
          );
        }),
      const SizedBox(height: 16),
      SizedBox(width: double.infinity, child: OutlinedButton.icon(
        onPressed: onInvite,
        style: OutlinedButton.styleFrom(
          foregroundColor: _brand, side: const BorderSide(color: _brand),
          padding: const EdgeInsets.symmetric(vertical: 14),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
        icon: const Icon(Icons.person_add_rounded),
        label: const Text('Invite Assistant Coach', style: TextStyle(fontWeight: FontWeight.w700)),
      )),
    ]),
  );
}

// ── Shared widgets ────────────────────────────────────────────────────────────
class _Field extends StatelessWidget {
  final String label, hint;
  final TextEditingController ctrl;
  final int maxLines;
  final TextInputType inputType;
  final String? errorText;
  final FocusNode? focusNode;
  final VoidCallback? onChanged;
  const _Field(this.label, this.ctrl, this.hint, {this.maxLines = 1,
      this.inputType = TextInputType.text, this.errorText, this.focusNode,
      this.onChanged});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(color: _mut, fontSize: 12, fontWeight: FontWeight.w600)),
      const SizedBox(height: 6),
      TextField(
        controller: ctrl, maxLines: maxLines, keyboardType: inputType,
        focusNode: focusNode,
        onChanged: onChanged == null ? null : (_) => onChanged!(),
        style: const TextStyle(color: _wht, fontSize: 14),
        decoration: InputDecoration(
          hintText: hint, hintStyle: const TextStyle(color: _mut),
          errorText: errorText,
          filled: true, fillColor: _card,
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: _brd)),
          enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: _brd)),
          focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: _brand))),
      ),
    ]),
  );
}

class _SectionHeader extends StatelessWidget {
  final String title;
  final VoidCallback onAdd;
  /// What "+ Add" adds, for screen readers and Voice Control ("Add …").
  final String addLabel;
  /// True while what it adds is on its way: disabled (and announced so).
  final bool busy;
  const _SectionHeader(this.title,
      {required this.onAdd, required this.addLabel, this.busy = false});
  @override
  // M17 · UX-22: "+ Add" goes under the title when both do not fit
  // ("Transformation Photos" overflowed from 1x on 320 dp).
  Widget build(BuildContext context) => SpreadWrap(
      crossAxisAlignment: WrapCrossAlignment.center, children: [
    Text(title, style: const TextStyle(color: _wht, fontSize: 14, fontWeight: FontWeight.w700)),
    // A >= 44 px target around the same pill (the pill itself is unchanged).
    Semantics(
      button: true,
      enabled: !busy,
      label: addLabel,
      excludeSemantics: true,
      onTap: busy ? null : onAdd,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: busy ? null : onAdd,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          child: Align(
            alignment: Alignment.centerRight,
            widthFactor: 1,
            heightFactor: 1,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(color: _brand.withValues(alpha: busy ? 0.05 : 0.1), borderRadius: BorderRadius.circular(8)),
              child: Text('+ Add', style: TextStyle(color: busy ? _mut : _brand, fontSize: 12, fontWeight: FontWeight.w600))),
          ),
        ),
      ),
    ),
  ]);
}

// ── Reviews Tab ───────────────────────────────────────────────────────────────
class _ReviewsTab extends StatelessWidget {
  final List<Map<String, dynamic>> reviews;
  final double ratingAvg;
  const _ReviewsTab({required this.reviews, required this.ratingAvg});

  @override
  Widget build(BuildContext context) {
    final reviewCount = reviews.length;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Summary card
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: _card,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: _brd),
            ),
            child: Row(children: [
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(ratingAvg > 0 ? ratingAvg.toStringAsFixed(1) : '--',
                  style: const TextStyle(color: _wht, fontSize: 48,
                    fontWeight: FontWeight.w800, height: 1, letterSpacing: -2)),
                const SizedBox(height: 4),
                Row(children: List.generate(5, (i) => Icon(
                  i < ratingAvg.floor() ? Icons.star_rounded : Icons.star_outline_rounded,
                  color: _brand, size: 18))),
                const SizedBox(height: 4),
                Text('$reviewCount ${reviewCount == 1 ? 'review' : 'reviews'}',
                  style: const TextStyle(color: _mut, fontSize: 12)),
              ]),
              const Spacer(),
              Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                for (final stars in [5, 4, 3, 2, 1])
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text('$stars', style: const TextStyle(color: _mut, fontSize: 11)),
                      const SizedBox(width: 4),
                      Icon(Icons.star_rounded, color: _brand, size: 12),
                      const SizedBox(width: 6),
                      Container(
                        width: 80, height: 5,
                        decoration: BoxDecoration(
                          color: _brd, borderRadius: BorderRadius.circular(3)),
                        child: FractionallySizedBox(
                          widthFactor: reviewCount > 0
                            ? reviews.where((r) => (r['rating'] as int? ?? 0) == stars).length / reviewCount
                            : 0,
                          alignment: Alignment.centerLeft,
                          child: Container(
                            decoration: BoxDecoration(
                              color: _brand, borderRadius: BorderRadius.circular(3)))),
                      ),
                    ]),
                  ),
              ]),
            ]),
          ),
          const SizedBox(height: 20),

          if (reviews.isEmpty)
            Container(
              padding: const EdgeInsets.symmetric(vertical: 40),
              alignment: Alignment.center,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.star_outline_rounded, color: _mut, size: 40),
                const SizedBox(height: 12),
                const Text('No reviews yet', style: TextStyle(color: _mut, fontSize: 14)),
                const SizedBox(height: 4),
                const Text('Reviews from your clients will appear here',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: _mut, fontSize: 12)),
              ]),
            )
          else
            ...reviews.map((r) {
              final profile = r['public_profiles'] as Map<String, dynamic>? ?? {};
              final name = '${profile['first_name'] ?? ''} ${profile['last_name'] ?? ''}'.trim();
              final rating = r['rating'] as int? ?? 0;
              final text = r['review_text'] as String?;
              final raw = r['created_at'] as String?;
              final dt = raw != null ? DateTime.tryParse(raw)?.toLocal() : null;
              final months = ['', 'Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
              final dateStr = dt != null ? '${months[dt.month]} ${dt.year}' : '';
              return Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: _card,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: _brd)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Container(
                      width: 36, height: 36,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _brand.withValues(alpha: 0.15)),
                      alignment: Alignment.center,
                      child: Text(name.isNotEmpty ? name[0].toUpperCase() : 'C',
                        style: const TextStyle(color: _brand, fontSize: 14, fontWeight: FontWeight.w700))),
                    const SizedBox(width: 10),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(name.isEmpty ? 'Client' : name,
                        style: const TextStyle(color: _wht, fontSize: 13, fontWeight: FontWeight.w600)),
                      Text(dateStr, style: const TextStyle(color: _mut, fontSize: 11)),
                    ])),
                    Row(children: List.generate(5, (i) => Icon(
                      i < rating ? Icons.star_rounded : Icons.star_outline_rounded,
                      color: _brand, size: 14))),
                  ]),
                  if (text != null && text.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(text, style: const TextStyle(color: _mut, fontSize: 13, height: 1.4)),
                  ],
                ]),
              );
            }),
        ],
      ),
    );
  }
}
