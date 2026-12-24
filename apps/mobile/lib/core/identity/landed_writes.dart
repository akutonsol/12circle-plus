import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../features/dashboard/domain/still_reading.dart'
    show signedInUid, stillSignedIn;

/// What a screen reads for itself and a write can change (M27 · D-02).
///
/// One value per set of rows that a screen holds in its own State rather
/// than in a provider, so [refreshForAccount] cannot reach it.
enum LandedData {
  /// Admin review queue of global exercise submissions.
  exerciseReview,

  /// AI coach persona and style.
  aiCoachPersona,

  /// AI coach memory notes.
  aiCoachMemory,

  /// A member's bookings and a coach's open slots on the booking screen; the
  /// check-in screen's upcoming calls read the member's bookings (M27 · B9,
  /// XC-F1).
  booking,

  /// An event's ticket and registration.
  eventTicket,

  /// A coach's availability slots and sessions.
  coachAvailability,

  /// A coach's business profile, photos, certifications and team.
  coachBusiness,

  /// A coach's weekly reviews.
  weeklyReview,

  /// Community pods.
  pods,

  /// The content review queue.
  contentReviewQueue,

  /// The exercise content center's sections.
  contentCenter,

  /// The intelligence review queue.
  intelligenceReview,

  /// One intelligence profile's per-attribute review state.
  intelligenceAttributes,

  /// A coach's focus section and packs.
  coachFocus,

  /// A coach's voice notes.
  coachVoice,

  /// A coach's cue packs, as an open coaching editor lists them.
  coachPacks,

  /// Progress: weight, measurements, photos.
  progress,
}

/// One landed write: what it changed, whose it was, and which screen made it.
typedef _Landed = ({LandedData data, String owner, Object? from});

final _landed = StreamController<_Landed>.broadcast();

int _listeners = 0;

/// How many [onLanded] subscriptions are live (for tests: one per mounted
/// screen, none after it is disposed).
@visibleForTesting
int get landedListenerCount => _listeners;

/// Says that a write [owner] made to [data] has landed, for [owner]'s screens
/// that read [data] themselves (M27 · D-02).
///
/// A write's own screen re-reads what it changed. Another copy of a screen
/// that shows [data] does not: one opened by the same account after the
/// first was closed, or after an account switch (A -> B -> A), or one still
/// lower in the stack. It holds what it read before the write landed. Call
/// this once the write has landed, under the same condition on which the
/// screen that made it re-reads itself (usually: it succeeded), whether or
/// not that screen is still mounted; pass that screen's State as [from] so
/// it does not read twice ([onLanded]'s `self`).
///
/// Nothing is said when [owner] is null or is no longer the account signed
/// in: a read caused here is [owner]'s, made as [owner], and the next account
/// to sign in reads its own data when its screens open.
void sayLanded(LandedData data, String? owner, {Object? from}) {
  if (owner == null || !stillSignedIn(owner)) return;
  _landed.add((data: data, owner: owner, from: from));
}

/// Calls [reread] when a write to [data] lands ([sayLanded]) that was made by
/// the account signed in when this was called, while that account is still
/// signed in, and by a screen other than [self]. Take it in `initState`
/// (passing the State as [self]) and cancel it in `dispose`.
///
/// Each open copy of a screen re-reads once per landed write; the screen that
/// made the write re-reads by itself. A listener taken while signed out, or
/// in a tree that belongs to another account, hears nothing of this one's.
/// The caller checks `mounted` itself.
StreamSubscription<void> onLanded(LandedData data, void Function() reread,
    {Object? self}) {
  final subscribedAs = signedInUid();
  _listeners++;
  var cancelled = false;
  final sub = _landed.stream
      .where((e) =>
          e.data == data &&
          !identical(e.from, self ?? _nobody) &&
          e.owner == subscribedAs &&
          stillSignedIn(e.owner))
      .listen((_) => reread());
  return _CountedSubscription(sub, () {
    if (cancelled) return;
    cancelled = true;
    _listeners--;
  });
}

/// Never a screen: what a listener with no `self` compares against.
final Object _nobody = Object();

/// A subscription that tells [onLanded]'s count when it is cancelled.
class _CountedSubscription implements StreamSubscription<void> {
  _CountedSubscription(this._inner, this._onCancel);

  final StreamSubscription<_Landed> _inner;
  final void Function() _onCancel;

  @override
  Future<void> cancel() {
    _onCancel();
    return _inner.cancel();
  }

  @override
  void onData(void Function(void data)? handleData) =>
      _inner.onData(handleData == null ? null : (_) => handleData(null));

  @override
  void onError(Function? handleError) => _inner.onError(handleError);

  @override
  void onDone(void Function()? handleDone) => _inner.onDone(handleDone);

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();

  @override
  bool get isPaused => _inner.isPaused;

  @override
  Future<E> asFuture<E>([E? futureValue]) => _inner.asFuture(futureValue);
}
