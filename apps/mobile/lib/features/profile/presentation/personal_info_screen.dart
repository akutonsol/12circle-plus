import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/identity/account_scope.dart' show refreshForAccount;
import '../../../core/observability/app_failure.dart';
import '../../../core/observability/network_failure.dart';
import '../../../core/utils/decimal_input.dart';
import '../../../core/utils/finite_number.dart';
import '../../../core/utils/photo_file_type.dart';
import '../../auth/domain/auth_provider.dart';
import '../../coach/presentation/coach_business_screen.dart';
import 'widgets/profile_load_failed_notice.dart';
import '../../../core/widgets/spread_wrap.dart';
import '../../../core/utils/count_label.dart';

const _bg    = Color(0xFF0E0E0F);
const _surf  = Color(0xFF201F20);
const _pri   = Color(0xFFDDB7FF);
const _priC  = Color(0xFFB76DFF);
const _tert  = Color(0xFF6FFBBE);
const _onS   = Color(0xFFE5E2E3);
const _onSV  = Color(0xFFCDC3D0);
const _out   = Color(0xFF968E99);
const _outV  = Color(0xFF4B444F);
const _err   = Color(0xFFFFB4AB);

/// The `user_profiles` update the Personal Info screen sends (extracted so the
/// correction contract is testable without a backend — QAX-COR-01).
@visibleForTesting
Map<String, dynamic> buildPersonalInfoPayload({
  required String firstName,
  required String lastName,
  required String? gender,
  required DateTime? dateOfBirth,
  required String phone,
  required bool isCoach,
  required String height,
  required String weight,
  required String goalWeight,
  required String? fitnessGoal,
  required String? activityLevel,
  required int trainingDays,
  required String? trainingLocation,
  required String? nutritionGoal,
}) {
  // A cleared field is sent as null so the stored value is actually removed;
  // omitting it would keep the old value while the screen reports success.
  String? orNull(String v) => v.trim().isEmpty ? null : v.trim();
  double? number(String v, String label) {
    final t = v.trim();
    if (t.isEmpty) return null;
    // Mission 17 (RM-1): read as every other measured value is
    // (decimal_input.dart). A comma decimal ("72,5") is 72.5; "6a2", "1,200"
    // and "-72" are refused, never guessed. The field no longer rewrites what
    // is typed, so "72,5" is not turned into 725 on the way here.
    final n = parseDecimalInput(t);
    // Never coerce unreadable input to 0 — that writes a false measurement.
    if (n == null) throw FormatException('Enter a valid number for $label.');
    return n;
  }

  final payload = <String, dynamic>{
    'first_name': firstName.trim(),
    'last_name':  lastName.trim(),
    'gender':     gender,
    'phone':      orNull(phone),
  };
  // The date picker cannot produce "no date", so an unset DOB stays untouched.
  if (dateOfBirth != null) payload['date_of_birth'] = dateOfBirth.toIso8601String().split('T')[0];
  // Client-only fitness fields — not written for coaches.
  if (!isCoach) {
    payload['height_cm']      = number(height, 'height');
    payload['weight_kg']      = number(weight, 'weight');
    payload['weight_goal_kg'] = number(goalWeight, 'goal weight');
    if (fitnessGoal != null)      payload['fitness_goal']            = fitnessGoal;
    if (activityLevel != null)    payload['activity_level']          = activityLevel;
    payload['training_days_per_week'] = trainingDays;
    if (trainingLocation != null) payload['training_location']       = trainingLocation;
    if (nutritionGoal != null)    payload['nutrition_goal']          = nutritionGoal;
  }
  return payload;
}

class PersonalInfoScreen extends ConsumerStatefulWidget {
  const PersonalInfoScreen({super.key});
  @override
  ConsumerState<PersonalInfoScreen> createState() => _PersonalInfoScreenState();
}

class _PersonalInfoScreenState extends ConsumerState<PersonalInfoScreen> {
  final _fnCtrl     = TextEditingController();
  final _lnCtrl     = TextEditingController();
  final _phoneCtrl  = TextEditingController();
  final _heightCtrl = TextEditingController();
  final _weightCtrl = TextEditingController();
  final _goalCtrl   = TextEditingController();

  String? _gender;
  DateTime? _dob;
  String? _fitnessGoal;
  String? _activityLevel;
  int _trainingDays = 3;
  String? _trainingLocation;
  String? _nutritionGoal;
  String? _avatarUrl;
  bool _loadingAvatar = false;
  /// The photo picker is open: a second tap opens no second one (P0-FL-56a).
  bool _pickingAvatar = false;
  bool _saving = false;
  bool _loaded = false;
  bool _isCoach = false;

  /// P0-FL-45b · the member whose stored profile fills this form.
  ///
  /// The form is State, so it outlives a sign-out/sign-in: member A's name,
  /// date of birth, weights and role stayed in it, `_loaded` stayed true, and
  /// Save wrote them with `.eq('id', <B's id>)` — A's data into B's row. Now
  /// the form belongs to [_loadedFor]: when another member is signed in it is
  /// cleared and locked until THEIR read lands, and every write refuses unless
  /// the signed-in id is [_loadedFor].
  String? _loadedFor;

  static const _goalOptions = [
    ('lose_fat',           'Lose Fat'),
    ('build_muscle',       'Build Muscle'),
    ('maintain_weight',    'Maintain Weight'),
    ('improve_health',     'Improve Health'),
    ('performance',        'Athletic Performance'),
    // legacy values — kept so old data displays correctly
    ('lose_weight',        'Lose Weight'),
    ('improve_fitness',    'Improve Fitness'),
    ('sport_performance',  'Sport Performance'),
  ];
  static const _activityOptions = [
    ('sedentary',          'Sedentary',          'Little or no exercise'),
    ('lightly_active',     'Lightly Active',     '1–3 days / week'),
    ('moderately_active',  'Moderately Active',  '3–5 days / week'),
    ('very_active',        'Very Active',        '6–7 days / week'),
    ('extremely_active',   'Extremely Active',   'Physical job or 2× / day'),
  ];
  static const _locationOptions = [
    ('gym',     'Gym'),
    ('home',    'Home'),
    ('outdoor', 'Outdoor'),
    ('mixed',   'Mixed'),
  ];
  static const _nutritionOptions = [
    ('cut',      'Cutting (calorie deficit)'),
    ('bulk',     'Bulking (calorie surplus)'),
    ('maintain', 'Maintenance'),
    ('flexible', 'Flexible / Intuitive'),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadData());
  }

  void _loadData() {
    // P0-FL-16: only a SUCCESSFUL read fills the form. A failed one is an
    // AsyncError now (it used to arrive as `null`), and an AsyncError that
    // still carries an older profile is not used either — the form is filled
    // from what the server just said, or not at all.
    final state = ref.read(currentUserProfileProvider);
    if (state is! AsyncData<Map<String, dynamic>?>) return;
    final p = state.value;
    if (p == null) return;
    // P0-FL-45b: only the row of the member signed in now fills the form.
    final uid = ref.read(currentUserProvider)?.id;
    if (uid == null || p['id'] != uid) return;
    _loadedFor = uid;
    _fnCtrl.text     = p['first_name'] as String? ?? '';
    _lnCtrl.text     = p['last_name']  as String? ?? '';
    _phoneCtrl.text  = p['phone']      as String? ?? '';
    // M23 · M22-N1: NaN/±Infinity (sent as strings) threw here and the form
    // never loaded. Read as missing: the field stays empty. Opening writes
    // nothing; a later Save writes what the form shows, as for a null.
    final h = finiteNumberOrNull(p['height_cm'], 'user_profiles.height_cm');
    final w = finiteNumberOrNull(p['weight_kg'], 'user_profiles.weight_kg');
    final g =
        finiteNumberOrNull(p['weight_goal_kg'], 'user_profiles.weight_goal_kg');
    // M17 · RM-4: as stored, to the two decimals the fields read. Rounded to
    // whole cm and one decimal of kg, the next Save wrote the rounded values.
    if (h != null) _heightCtrl.text = decimalFieldText(h);
    if (w != null) _weightCtrl.text = decimalFieldText(w, minDecimals: 1);
    if (g != null) _goalCtrl.text   = decimalFieldText(g, minDecimals: 1);
    _fitnessGoal      = p['fitness_goal']          as String?;
    _activityLevel    = p['activity_level']         as String?;
    _trainingDays     = (p['training_days_per_week'] as num?)?.toInt() ?? 3;
    _trainingLocation = p['training_location']       as String?;
    _nutritionGoal    = p['nutrition_goal']          as String?;
    _avatarUrl        = p['avatar_url']              as String?;
    _gender           = p['gender']                  as String?;
    _isCoach          = (p['role'] as String?) == 'coach';
    final dobStr      = p['date_of_birth']            as String?;
    if (dobStr != null) _dob = DateTime.tryParse(dobStr);
    setState(() => _loaded = true);
  }

  /// P0-FL-45b · another member is signed in: nothing of the previous
  /// member's stays in the form, and it locks until this member's read lands.
  void _forgetForm() {
    for (final c in [_fnCtrl, _lnCtrl, _phoneCtrl, _heightCtrl, _weightCtrl, _goalCtrl]) {
      c.clear();
    }
    _gender = null;
    _dob = null;
    _fitnessGoal = null;
    _activityLevel = null;
    _trainingDays = 3;
    _trainingLocation = null;
    _nutritionGoal = null;
    _avatarUrl = null;
    _isCoach = false;
    _loaded = false;
    _loadedFor = null;
  }

  /// True when the form holds a member's profile who is no longer the one
  /// signed in (Supabase's session is what every write is filtered by).
  bool _formIsAnotherMembers() =>
      _loaded &&
      _loadedFor != Supabase.instance.client.auth.currentUser?.id;

  @override
  void dispose() {
    _fnCtrl.dispose(); _lnCtrl.dispose(); _phoneCtrl.dispose();
    _heightCtrl.dispose(); _weightCtrl.dispose(); _goalCtrl.dispose();
    super.dispose();
  }

  /// The same lock as `locked` in [build], read fresh for the write handlers.
  ///
  /// The build-time lock hides the form from touch AND from a screen reader,
  /// but a handler must not rely on its caller having been blocked: every
  /// write path checks this first (P0-FL-16 review, UX-F2).
  bool _isLocked() =>
      (!_loaded && !_readIsThisMembers(ref.read(currentUserProfileProvider))) ||
      _formIsAnotherMembers();

  /// A completed read for the member signed in now: their row, or "no row".
  bool _readIsThisMembers(AsyncValue<Map<String, dynamic>?> s) {
    if (s is! AsyncData<Map<String, dynamic>?>) return false;
    final uid = ref.read(currentUserProvider)?.id;
    final p = s.value;
    return uid != null && (p == null || p['id'] == uid);
  }

  Future<void> _pickAndUploadAvatar() async {
    if (_isLocked() || _loadingAvatar || _pickingAvatar) return;
    final auth = Supabase.instance.client.auth;
    final uid = auth.currentUser?.id;
    bool sameMember() => auth.currentUser?.id == uid;
    // M19 · SA-7 (b): taken now; `ref` is refused once the member has left
    // the screen, and the photo may be stored after that.
    final container = ProviderScope.containerOf(context, listen: false);
    _pickingAvatar = true;
    final XFile? file;
    try {
      file = await ImagePicker()
          .pickImage(source: ImageSource.gallery, imageQuality: 80);
    } catch (e, st) {
      // P0-FL-56a · was unguarded: a denied permission was an uncaught error
      // and the photo button did nothing. A denial (image_picker's codes end
      // `_access_denied`) says where to allow access.
      reportError('profile.avatar.pick.gallery', e, st);
      if (mounted && sameMember()) {
        if (e is PlatformException && e.code.endsWith('_access_denied')) {
          _say("Couldn't open your photos — allow photo access in Settings, "
              'then try again.');
        } else {
          _sayFailure("Couldn't open your photos", e);
        }
      }
      return;
    } finally {
      _pickingAvatar = false;
    }
    // Null is the person cancelling: nothing changes and nothing is said.
    if (file == null || !mounted) return;
    setState(() => _loadingAvatar = true);
    String? uploaded; // SA-7: a new photo object not linked (yet)
    try {
      if (uid == null) throw Exception('Not logged in');
      final Uint8List bytes;
      try {
        bytes = await file.readAsBytes();
      } catch (e, st) {
        reportError('profile.avatar.read', e, st);
        if (mounted && sameMember()) _sayFailure("Couldn't use that photo", e);
        return;
      }
      // Another member signed in meanwhile: never this photo on their profile.
      if (!sameMember()) throw StateError('the member changed during a pick');
      // M25 · PS-I4-17: the raw end of the name went into the key (`a.jpg#2`
      // cut the stored URL at the #), and a .jpg went up as `image/jpg`,
      // which is not a type. Now a name whose end is not a plain extension
      // takes the shared photo rule (M17 · CN-7, M24 · PS-I4-02), and a known
      // kind its real type. FIX6 · M25-FIN-01 (and W45b, REVIEW_W4 F1): any
      // other plain extension (.bmp, .avif, .heif, .gif, …) keeps its own
      // name and `image/<ext>`, as before, until PS-X2-F3 is decided.
      final ext   = pickedPhotoExtKeepingPlain(file);
      // M18 · SA-7: a new object for each photo. Uploaded over the one fixed
      // object (`avatar.<ext>`, upsert), a photo whose link below then failed
      // had already replaced the one the profile points at: "Couldn't update
      // your photo", and the new photo shown everywhere, the old one gone.
      // One not linked is removed again (below), as the chat photo send does.
      final path  = '$uid/avatar-${DateTime.now().millisecondsSinceEpoch}.$ext';
      await Supabase.instance.client.storage
          .from('avatars')
          .uploadBinary(path, bytes,
              fileOptions: FileOptions(contentType: photoMimeKeepingPlain(ext)));
      uploaded = path;
      // And again after the upload: the link below is written as whoever is
      // signed in NOW, who may not be this member any more.
      if (!sameMember()) throw StateError('the member changed during an upload');
      // A cache-buster, as before (the path is new each time since SA-7).
      final base = Supabase.instance.client.storage.from('avatars').getPublicUrl(path);
      final url = '$base?t=${DateTime.now().millisecondsSinceEpoch}';
      // P0-FL-39: the photo is changed only when the profile now points at
      // it. A 0-row update (RLS filters silently, and answers exactly like a
      // saved one unless the row is asked back) leaves the old photo stored,
      // so the old photo stays on screen and the failure is said.
      final List rows;
      try {
        rows = await Supabase.instance.client
            .from('user_profiles')
            .update({'avatar_url': url})
            .eq('id', uid)
            .select('id');
      } catch (_) {
        // SA-7 (review F1): a link whose answer never came may still have
        // been stored, so the profile may point at this photo now. Only a
        // link known not to be stored (0 rows, below) removes it.
        uploaded = null;
        rethrow;
      }
      if (rows.isEmpty) {
        throw StateError('user_profiles avatar update matched no row');
      }
      uploaded = null; // linked: it is the profile's photo now
      // M25 · FIX5: read again for [uid] only, in their generation's
      // container now (A -> B -> A: not this one, disposed).
      refreshForAccount(
          container, uid, (c) => c.invalidate(currentUserProfileProvider));
      if (mounted && sameMember()) setState(() => _avatarUrl = url);
    } catch (e, st) {
      reportError('PersonalInfoScreen._pickAndUploadAvatar', e, st);
      if (mounted && sameMember()) _sayFailure("Couldn't update your photo", e);
      // SA-7: the photo nobody points at goes again — by its own member only
      // (Storage lets nobody else into that folder).
      final orphan = uploaded;
      if (orphan != null && sameMember()) {
        try {
          await Supabase.instance.client.storage.from('avatars').remove([orphan]);
        } catch (e, st) {
          reportError('PersonalInfoScreen._pickAndUploadAvatar.cleanup', e, st);
        }
      }
    } finally {
      if (mounted) setState(() => _loadingAvatar = false);
    }
  }

  Future<void> _save() async {
    // Locked (the profile is still loading, or the read failed): the Save
    // controls are disabled, and this refuses even if something reaches it.
    if (_isLocked() || _saving) return;
    // Never save a form that was not filled from the stored profile. Since
    // P0-FL-16 a failed read is an AsyncError and the screen stays locked (the
    // return above); what still reaches here unfilled is a read that SUCCEEDED
    // with no profile row. Saving that empty form would send null height,
    // weight, goal weight, phone and gender and say "Profile updated
    // successfully", so it is refused.
    if (!_loaded) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text("Your details didn't load, so nothing was saved. Go back and try again."),
        backgroundColor: _err, behavior: SnackBarBehavior.floating));
      return;
    }
    if (_fnCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('First name is required'),
        backgroundColor: _err, behavior: SnackBarBehavior.floating));
      return;
    }
    // UX-8 · the form is checked BEFORE the write, and only this check's
    // FormatException speaks: its messages are authored here ("Enter a valid
    // number for weight."). A FormatException thrown by the write itself
    // (postgrest parses the response) carries parser text, so it falls to the
    // generic catch below and is never shown.
    final Map<String, dynamic> payload;
    try {
      payload = buildPersonalInfoPayload(
        firstName: _fnCtrl.text, lastName: _lnCtrl.text,
        gender: _gender, dateOfBirth: _dob, phone: _phoneCtrl.text,
        isCoach: _isCoach,
        height: _heightCtrl.text, weight: _weightCtrl.text, goalWeight: _goalCtrl.text,
        fitnessGoal: _fitnessGoal, activityLevel: _activityLevel,
        trainingDays: _trainingDays, trainingLocation: _trainingLocation,
        nutritionGoal: _nutritionGoal,
      );
    } on FormatException catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(e.message),
        backgroundColor: _err, behavior: SnackBarBehavior.floating));
      return;
    }
    setState(() => _saving = true);
    try {
      final uid = Supabase.instance.client.auth.currentUser?.id;
      if (uid == null) throw Exception('Not logged in');
      // P0-FL-45b: the form must be THIS member's (checked again here, after
      // every early return, against the id the write is filtered by).
      if (_loadedFor != uid) {
        throw StateError('personal info form was filled for another member');
      }

      // P0-FL-39: "updated successfully" only when the server says the row
      // changed; a 0-row update answers like a saved one unless asked back.
      // M19 · SA-7 (b): taken before the wait, as for the photo.
      final container = ProviderScope.containerOf(context, listen: false);
      final rows = await Supabase.instance.client
          .from('user_profiles')
          .update(payload)
          .eq('id', uid)
          .select('id');
      if ((rows as List).isEmpty) {
        throw StateError('user_profiles update matched no row');
      }
      // M25 · FIX5: as for the photo.
      refreshForAccount(
          container, uid, (c) => c.invalidate(currentUserProfileProvider));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Profile updated successfully'),
          backgroundColor: _tert, behavior: SnackBarBehavior.floating));
        Navigator.of(context).canPop() ? Navigator.of(context).pop() : context.go('/settings');
      }
    } catch (e, st) {
      reportError('PersonalInfoScreen._save', e, st);
      // ERR-2: this screen edits name, gender and DATE OF BIRTH. A raw
      // database error rendered here is the SEC-PHI-2 shape on a screen
      // holding personal data — the exception text is never shown.
      if (mounted) _sayFailure("Couldn't save your details", e);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// One voice for a failed write: `Couldn't [do X] — [next step]`, the
  /// connection hint only when it IS the connection; never the exception.
  void _sayFailure(String what, Object e) {
    final next = isNetworkFailure(e)
        ? 'check your connection and try again.'
        : 'try again in a moment. If it keeps happening, contact support.';
    _say('$what — $next');
  }

  void _say(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Semantics(liveRegion: true, child: Text(message)),
      backgroundColor: _err, behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 6)));
  }

  @override
  Widget build(BuildContext context) {
    // Populate fields as soon as profile data arrives (handles async load,
    // and a successful Try again after a failed read).
    ref.listen<AsyncValue<Map<String, dynamic>?>>(
      currentUserProfileProvider,
      (_, next) { if (next is AsyncData && !_loaded) _loadData(); },
    );
    // P0-FL-45b: a different member signed in → drop the previous member's
    // form; this member's read fills it when it lands (the listener above).
    final user = ref.watch(currentUserProvider);
    if (_loaded && _loadedFor != user?.id) {
      _forgetForm();
      if (ref.read(currentUserProfileProvider) is AsyncData) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_loaded) _loadData();
        });
      }
    }

    // P0-FL-16: until the profile has been READ the form holds nothing of the
    // member's, so it is locked — inputs, photo and both Saves. Typing into it
    // and then having a successful Try again overwrite (or mix with) those
    // edits is the FL-12 trap. A read that answered "no profile row" is not a
    // failure and keeps its existing behaviour (unlocked; Save refuses).
    final profileAsync = ref.watch(currentUserProfileProvider);
    final locked = _isLocked();
    final loadError =
        !_loaded && profileAsync.hasError ? profileAsync.error : null;
    final canSave = !_saving && !locked;

    final top    = MediaQuery.of(context).padding.top;
    final bottom = MediaQuery.of(context).padding.bottom;

    return Scaffold(
      backgroundColor: _bg,
      body: Column(children: [
        // Header
        Container(
          padding: EdgeInsets.only(left: 8, right: 20, top: top),
          decoration: const BoxDecoration(
            color: Color(0x99201F20),
            border: Border(bottom: BorderSide(color: Color(0x1A4B444F)))),
          // M17 · UX-51: at least 56 high, and taller when the title wraps at
          // large text (a fixed 56 cut a wrapped title off).
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Row(children: [
            IconButton(
              icon: const Icon(Icons.arrow_back_ios_new, color: _pri, size: 20),
              tooltip: 'Back',
              onPressed: () => Navigator.of(context).canPop() ? Navigator.of(context).pop() : context.go('/settings')),
            const Expanded(child: Center(child: Text('PERSONAL INFO',
              style: TextStyle(color: _pri, fontSize: 16,
                fontWeight: FontWeight.w800, letterSpacing: 2)))),
            // M18 · SA-4: a button with its enabled state, as the bottom Save
            // (it read as plain text, never dimmed while locked).
            Semantics(
              button: true,
              enabled: canSave,
              child: GestureDetector(
              onTap: canSave ? _save : null,
              child: _saving
                // M18 · review S12-10: named while saving (it read as an
                // unnamed "button, dimmed").
                ? const SizedBox(width: 20, height: 20,
                    child: CircularProgressIndicator(color: _pri, strokeWidth: 2,
                      semanticsLabel: 'Saving'))
                : Text('Save',
                    style: TextStyle(color: locked ? _outV : _pri, fontSize: 15,
                      fontWeight: FontWeight.w700)))),
          ])),
        ),

        Expanded(child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 24, 20, bottom + 40),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [

            if (loadError != null) ...[
              ProfileLoadFailedNotice(
                error: loadError,
                busy: profileAsync.isLoading,
                detail: "You can't save until your details load, so nothing "
                    "you've saved before is overwritten.",
                onRetry: () => ref.invalidate(currentUserProfileProvider),
              ),
              const SizedBox(height: 24),
            ] else if (locked) ...[
              Semantics(
                liveRegion: true,
                child: const Row(children: [
                  SizedBox(width: 14, height: 14,
                    child: CircularProgressIndicator(color: _pri, strokeWidth: 2)),
                  SizedBox(width: 10),
                  // M17 · UX-19: wraps (unbounded, it overflowed).
                  Flexible(
                    child: Text('Loading your details…',
                      style: TextStyle(color: _out, fontSize: 12))),
                ])),
              const SizedBox(height: 24),
            ],

            // Locked (inputs, photo, pickers) until the profile is read —
            // for touch (IgnorePointer) AND for a screen reader
            // (ExcludeSemantics): blocking the pointer alone left every
            // control activatable by TalkBack/VoiceOver (UX-F2).
            IgnorePointer(ignoring: locked, child: ExcludeSemantics(
              excluding: locked,
              child: Opacity(
              opacity: locked ? 0.45 : 1,
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [

            // ── Avatar ──
            // M18 · CH-7: a button named with the screen's own caption (a bare
            // GestureDetector was read as an image, or not at all); the caption
            // below is then not read a second time.
            Center(child: Semantics(
              button: true,
              label: 'Tap to change photo',
              onTap: _pickAndUploadAvatar,
              excludeSemantics: true,
              child: GestureDetector(
              onTap: _pickAndUploadAvatar,
              child: Stack(clipBehavior: Clip.none, children: [
                Container(
                  width: 96, height: 96,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: const LinearGradient(
                      colors: [_pri, _priC], begin: Alignment.topLeft, end: Alignment.bottomRight),
                    boxShadow: const [BoxShadow(color: Color(0x4DDDB7FF), blurRadius: 16)]),
                  padding: const EdgeInsets.all(2.5),
                  child: ClipOval(child: _loadingAvatar
                    ? Container(color: _surf,
                        child: const Center(child: CircularProgressIndicator(color: _pri, strokeWidth: 2)))
                    : _avatarUrl != null
                      ? Image.network(_avatarUrl!, fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => _avatarPlaceholder())
                      : _avatarPlaceholder())),
                Positioned(
                  bottom: 0, right: 0,
                  child: Container(
                    width: 28, height: 28,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle, color: _priC,
                      border: Border.all(color: _bg, width: 2)),
                    child: const Icon(Icons.camera_alt, color: Colors.white, size: 14))),
              ]),
            ))),
            const SizedBox(height: 8),
            const Center(child: ExcludeSemantics(child: Text('Tap to change photo',
              style: TextStyle(color: _out, fontSize: 12)))),
            const SizedBox(height: 32),

            // ── Personal Details ──
            _sectionLabel('PERSONAL DETAILS'),
            const SizedBox(height: 12),
            _card(Column(children: [
              _field('First Name', _fnCtrl, required: true),
              _divider(),
              _field('Last Name', _lnCtrl),
              _divider(),
              _field('Phone', _phoneCtrl, keyboard: TextInputType.phone),
              _divider(),
              _genderRow(),
              _divider(),
              _dobRow(),
            ])),
            const SizedBox(height: 24),

            // ── Coach: professional profile shortcut ──
            if (_isCoach) ...[
              _sectionLabel('COACHING PROFILE'),
              const SizedBox(height: 12),
              _card(GestureDetector(
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const CoachBusinessScreen())),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                  child: Row(children: [
                    const Icon(Icons.work_outline_rounded, color: _pri, size: 20),
                    const SizedBox(width: 12),
                    const Expanded(child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('Business Profile',
                        style: TextStyle(color: _onS, fontSize: 14, fontWeight: FontWeight.w600)),
                      SizedBox(height: 2),
                      Text('Title, bio, rates, specialties & certifications',
                        style: TextStyle(color: _out, fontSize: 12)),
                    ])),
                    const Icon(Icons.chevron_right, color: _outV, size: 18),
                  ]))),
              ),
              const SizedBox(height: 32),
            ],

            // ── Client-only: body metrics, training & nutrition ──
            if (!_isCoach) ...[
              // ── Body Metrics ──
              _sectionLabel('BODY METRICS'),
              const SizedBox(height: 12),
              _card(Column(children: [
                _field('Height (cm)', _heightCtrl, keyboard: decimalKeyboard,
                  hint: 'e.g. 175'),
                _divider(),
                _field('Current Weight (kg)', _weightCtrl, keyboard: decimalKeyboard,
                  hint: 'e.g. 80.5'),
                _divider(),
                _field('Goal Weight (kg)', _goalCtrl, keyboard: decimalKeyboard,
                  hint: 'e.g. 75.0'),
              ])),
              const SizedBox(height: 24),

              // ── Training Goals ──
              _sectionLabel('TRAINING GOALS'),
              const SizedBox(height: 12),
              _card(Column(children: [
                _dropRow('Fitness Goal', _goalOptions.map((o) => o.$1).toList(),
                  _goalOptions.map((o) => o.$2).toList(), _fitnessGoal,
                  (v) => setState(() => _fitnessGoal = v)),
                _divider(),
                _activityRow(),
                _divider(),
                _trainingDaysRow(),
                _divider(),
                _dropRow('Training Location', _locationOptions.map((o) => o.$1).toList(),
                  _locationOptions.map((o) => o.$2).toList(), _trainingLocation,
                  (v) => setState(() => _trainingLocation = v)),
              ])),
              const SizedBox(height: 24),

              // ── Nutrition ──
              _sectionLabel('NUTRITION'),
              const SizedBox(height: 12),
              _card(_dropRow('Nutrition Goal', _nutritionOptions.map((o) => o.$1).toList(),
                _nutritionOptions.map((o) => o.$2).toList(), _nutritionGoal,
                (v) => setState(() => _nutritionGoal = v))),
              const SizedBox(height: 32),
            ],

            ])))),

            // Save button — the whole button is dimmed while locked, not just
            // its label, so it does not look live (UX-F1).
            Semantics(
              button: true,
              enabled: canSave,
              child: GestureDetector(
              onTap: canSave ? _save : null,
              child: Opacity(
                opacity: locked ? 0.4 : 1,
                child: Container(
                // M17 · UX-51: at least 54 high, and taller when the label
                // wraps at large text (a fixed 54 cut it off from 2x).
                constraints: const BoxConstraints(minHeight: 54),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  gradient: const LinearGradient(
                    colors: [Color(0xFFB76DFF), Color(0xFF7C3AED)],
                    begin: Alignment.centerLeft, end: Alignment.centerRight),
                  // Flat (no glow) while locked: a lit button reads as live.
                  boxShadow: locked
                    ? null
                    : const [BoxShadow(color: Color(0x557C3AED), blurRadius: 16)]),
                alignment: Alignment.center,
                child: _saving
                  ? const SizedBox(width: 20, height: 20,
                      child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                  : const Text('Save Changes',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white, fontSize: 16,
                        fontWeight: FontWeight.w700, letterSpacing: 0.3)))))),
          ]),
        )),
      ]),
    );
  }

  Widget _avatarPlaceholder() => Container(
    color: _surf,
    child: const Icon(Icons.person, color: _pri, size: 48));

  Widget _sectionLabel(String label) => Padding(
    padding: const EdgeInsets.only(left: 4),
    child: Text(label, style: const TextStyle(
      color: _onSV, fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 2)));

  Widget _card(Widget child) => Container(
    decoration: BoxDecoration(
      color: const Color(0x99201F20),
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: const Color(0x0DFFFFFF))),
    clipBehavior: Clip.antiAlias,
    child: child);

  Widget _divider() => const Divider(height: 1, color: Color(0x1A4B444F));

  Widget _field(String label, TextEditingController ctrl,
      {bool required = false, TextInputType? keyboard, String? hint}) =>
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(children: [
        SizedBox(width: 140,
          child: Text(label, style: const TextStyle(color: _onSV, fontSize: 14))),
        // M17 · UX-55: named by the label beside it — by its hint alone,
        // a typed value was announced with no name.
        Expanded(child: MergeSemantics(child: Semantics(label: label, child: TextField(
          controller: ctrl,
          // Locked until the profile is read (P0-FL-16) — disabled, not only
          // behind the pointer absorber, so focus/keyboard cannot reach it.
          enabled: !_isLocked(),
          keyboardType: keyboard,
          style: const TextStyle(color: _onS, fontSize: 14),
          textAlign: TextAlign.right,
          decoration: InputDecoration(
            border: InputBorder.none,
            hintText: hint ?? (required ? 'Required' : 'Optional'),
            hintStyle: const TextStyle(color: _outV, fontSize: 13)),
        )))),
      ]));

  /// A label and its value: beside it while the label keeps room for its
  /// longest word, else under it, at the right (M17 · UX-19: beside it,
  /// unbounded, a value overflowed from 1.3x — and at 1x on 320 dp — or
  /// broke its label mid-word).
  Widget _valueRow(Widget label, String labelText, String value,
      TextStyle valueStyle, {bool chevron = true}) =>
    LayoutBuilder(builder: (context, box) {
      final scaler = MediaQuery.textScalerOf(context);
      final valueWidth = _lineWidth(value, valueStyle, scaler) + (chevron ? 6 + 18 : 0);
      final longestWord = labelText.split(' ')
          .map((w) => _lineWidth(w, _labelStyle, scaler))
          .fold<double>(0, (a, b) => a > b ? a : b);
      final chevronIcon = [
        if (chevron) ...[
          const SizedBox(width: 6),
          const Icon(Icons.chevron_right, color: _outV, size: 18),
        ],
      ];
      if (longestWord + valueWidth > box.maxWidth) {
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          label,
          const SizedBox(height: 4),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: [
            Flexible(child: Text(value, textAlign: TextAlign.end, style: valueStyle)),
            ...chevronIcon,
          ]),
        ]);
      }
      // As before: the value at the right, the label taking the rest.
      return Row(children: [
        Expanded(child: label),
        Text(value, style: valueStyle),
        ...chevronIcon,
      ]);
    });

  Widget _dropRow(String label, List<String> values, List<String> labels,
      String? current, ValueChanged<String?> onChanged) =>
    // M19 · SA-3: the row opens a picker; it is a button.
    MergeSemantics(child: Semantics(button: true, child: GestureDetector(
      onTap: () => _showPicker(label, values, labels, current, onChanged),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        child: _valueRow(
          Text(label, style: _labelStyle),
          label,
          current != null
            ? (values.contains(current)
                ? labels[values.indexOf(current)]
                : current)
            : 'Not set',
          TextStyle(color: current != null ? _onS : _outV, fontSize: 14))))));

  Widget _activityRow() =>
    MergeSemantics(child: Semantics(button: true, child: GestureDetector(
      onTap: () => _showActivityPicker(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        child: _valueRow(
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Activity Level',
              style: TextStyle(color: _onSV, fontSize: 14)),
            if (_activityLevel != null) ...[
              const SizedBox(height: 2),
              Text(_activityOptions
                .firstWhere((o) => o.$1 == _activityLevel,
                    orElse: () => (_activityLevel!, _activityLevel!, '')).$3,
                style: const TextStyle(color: _out, fontSize: 11)),
            ],
          ]),
          'Activity Level',
          _activityLevel != null
            ? _activityOptions
                .firstWhere((o) => o.$1 == _activityLevel,
                    orElse: () => (_activityLevel!, _activityLevel!, '')).$2
            : 'Not set',
          TextStyle(color: _activityLevel != null ? _onS : _outV, fontSize: 14))))));

  Widget _trainingDaysRow() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _valueRow(
        const Text('Training Days / Week',
          style: TextStyle(color: _onSV, fontSize: 14)),
        'Training Days / Week',
        countLabel(_trainingDays, 'day'),
        const TextStyle(color: _onS, fontSize: 14, fontWeight: FontWeight.w600),
        chevron: false),
      const SizedBox(height: 8),
      SliderTheme(
        data: SliderThemeData(
          activeTrackColor: _priC,
          inactiveTrackColor: _outV,
          thumbColor: _pri,
          overlayColor: _priC.withValues(alpha: 0.2),
          trackHeight: 3,
          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 8)),
        child: Slider(
          value: _trainingDays.toDouble(),
          min: 1, max: 7, divisions: 6,
          // M26 · W4 · EA-I4-09: says the count the row above draws
          // (`countLabel`, "4 days"), not a percentage of the track.
          semanticFormatterCallback: (v) => countLabel(v.round(), 'day'),
          onChanged: (v) => setState(() => _trainingDays = v.round()))),
      // M17 · UX-19: seven equal cells, each number centred (spaced to the
      // row's ends, unbounded, they overflowed from 2x).
      Row(
        children: List.generate(7, (i) => Expanded(child: Text('${i + 1}',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: i + 1 == _trainingDays ? _pri : _outV,
            fontSize: 10, fontWeight: FontWeight.w600))))),
    ]));

  Widget _genderRow() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
    // M17 · UX-19: the chips go under "Gender", and each other, when they
    // do not fit (a Row: they overflowed from 1.3x).
    child: SpreadWrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 8,
      children: [
      const Text('Gender',
        style: TextStyle(color: _onSV, fontSize: 14)),
      Wrap(spacing: 8, runSpacing: 8, children: [
      // M18 · SA-3: a button that says whether it is chosen (shown by
      // colour only).
      MergeSemantics(child: Semantics(button: true, selected: _gender == 'Male',
        child: GestureDetector(
        onTap: () => setState(() => _gender = _gender == 'Male' ? null : 'Male'),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
            color: _gender == 'Male' ? _priC.withValues(alpha: 0.2) : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: _gender == 'Male' ? _priC : _outV, width: 1)),
          child: Text('Male',
            style: TextStyle(
              color: _gender == 'Male' ? _pri : _outV, fontSize: 13,
              fontWeight: FontWeight.w600)))))),
      // M18 · SA-3: a button that says whether it is chosen (shown by
      // colour only).
      MergeSemantics(child: Semantics(button: true, selected: _gender == 'Female',
        child: GestureDetector(
        onTap: () => setState(() => _gender = _gender == 'Female' ? null : 'Female'),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
            color: _gender == 'Female' ? _priC.withValues(alpha: 0.2) : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: _gender == 'Female' ? _priC : _outV, width: 1)),
          child: Text('Female',
            style: TextStyle(
              color: _gender == 'Female' ? _pri : _outV, fontSize: 13,
              fontWeight: FontWeight.w600)))))),
      ]),
    ]));

  Widget _dobRow() {
    final label = _dob == null
        ? 'Not set'
        : '${_dob!.day.toString().padLeft(2,'0')}/${_dob!.month.toString().padLeft(2,'0')}/${_dob!.year}';
    return MergeSemantics(child: Semantics(button: true, child: GestureDetector(
      onTap: () async {
        final picked = await showDatePicker(
          context: context,
          initialDate: _dob ?? DateTime(1990, 1, 1),
          firstDate: DateTime(1920),
          lastDate: DateTime.now().subtract(const Duration(days: 365 * 13)),
          builder: (ctx, child) => Theme(
            data: Theme.of(ctx).copyWith(
              colorScheme: ColorScheme.dark(
                primary: _priC, onPrimary: Colors.black,
                surface: _surf, onSurface: _onS),
              dialogTheme: const DialogThemeData(backgroundColor: _surf)),
            child: child!),
        );
        if (picked != null && mounted) setState(() => _dob = picked);
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        child: _valueRow(
          const Text('Date of Birth',
            style: TextStyle(color: _onSV, fontSize: 14)),
          'Date of Birth',
          label,
          TextStyle(color: _dob != null ? _onS : _outV, fontSize: 14))))));
  }

  void _showPicker(String title, List<String> values, List<String> labels,
      String? current, ValueChanged<String?> onChanged) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => Container(
        padding: EdgeInsets.fromLTRB(20, 0, 20,
          MediaQuery.of(context).padding.bottom + 20),
        decoration: const BoxDecoration(
          color: Color(0xFF1C1B1C),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(margin: const EdgeInsets.symmetric(vertical: 14),
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: _outV, borderRadius: BorderRadius.circular(2))),
          Text(title, style: const TextStyle(
            color: _onS, fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 16),
          // M20 · F-1: the options scroll inside the sheet. In a plain
          // Column the last ones fell below the sheet's height (9/16 of
          // the screen) on a phone and could not be chosen.
          Flexible(child: SingleChildScrollView(child: Column(children: [
          // M19 · SA-3: each option is a button; the chosen one says so
          // (it was shown by colour and a check icon only).
          ...List.generate(values.length, (i) => MergeSemantics(
            child: Semantics(button: true, selected: current == values[i],
            child: GestureDetector(
            onTap: () { onChanged(values[i]); Navigator.pop(context); },
            child: Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: current == values[i]
                  ? _priC.withValues(alpha: 0.12) : _surf,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: current == values[i]
                    ? _priC.withValues(alpha: 0.4) : Colors.transparent)),
              child: Row(children: [
                Expanded(child: Text(labels[i],
                  style: TextStyle(
                    color: current == values[i] ? _pri : _onS,
                    fontSize: 15, fontWeight: FontWeight.w500))),
                if (current == values[i])
                  const Icon(Icons.check_circle, color: _pri, size: 18),
              ])))))),
          ]))),
        ])));
  }

  void _showActivityPicker() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => Container(
        padding: EdgeInsets.fromLTRB(20, 0, 20,
          MediaQuery.of(context).padding.bottom + 20),
        decoration: const BoxDecoration(
          color: Color(0xFF1C1B1C),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(margin: const EdgeInsets.symmetric(vertical: 14),
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: _outV, borderRadius: BorderRadius.circular(2))),
          const Text('Activity Level', style: TextStyle(
            color: _onS, fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 16),
          // M20 · F-1: the options scroll inside the sheet, as in
          // [_showPicker].
          Flexible(child: SingleChildScrollView(child: Column(children: [
          // M19 · SA-3: as in [_showPicker]; the option and its description
          // are one announcement.
          ..._activityOptions.map((o) => MergeSemantics(
            child: Semantics(button: true, selected: _activityLevel == o.$1,
            child: GestureDetector(
            onTap: () {
              setState(() => _activityLevel = o.$1);
              Navigator.pop(context);
            },
            child: Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              decoration: BoxDecoration(
                color: _activityLevel == o.$1
                  ? _priC.withValues(alpha: 0.12) : _surf,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _activityLevel == o.$1
                    ? _priC.withValues(alpha: 0.4) : Colors.transparent)),
              child: Row(children: [
                Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(o.$2, style: TextStyle(
                    color: _activityLevel == o.$1 ? _pri : _onS,
                    fontSize: 15, fontWeight: FontWeight.w500)),
                  Text(o.$3, style: const TextStyle(
                    color: _out, fontSize: 12, height: 1.3)),
                ])),
                if (_activityLevel == o.$1)
                  const Icon(Icons.check_circle, color: _pri, size: 18),
              ])))))),
          ]))),
        ])));
  }
}

const _labelStyle = TextStyle(color: _onSV, fontSize: 14);

/// One line of [text], as laid out at the screen's text size.
double _lineWidth(String text, TextStyle style, TextScaler scaler) {
  final p = TextPainter(
    text: TextSpan(text: text, style: style),
    textDirection: TextDirection.ltr,
    textScaler: scaler,
    maxLines: 1)
    ..layout();
  final w = p.width;
  p.dispose();
  return w;
}
