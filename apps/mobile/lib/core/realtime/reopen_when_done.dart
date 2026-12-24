import 'dart:async';

import '../observability/app_failure.dart';

/// How soon a live stream that ended is opened again, doubling while it keeps
/// ending (the same back-off as the client's NotificationService).
const reopenFirstRetry = Duration(seconds: 2);
const reopenMaxRetry = Duration(minutes: 1);

/// [open]'s stream, opened again each time it ends: after [first], doubling
/// while it keeps ending without data, capped at [max], and back to [first]
/// once data arrives. Every error is reported under [origin] and passed on —
/// never swallowed into an empty value. Cancelling stops the retries.
///
/// Why: supabase's `.stream()` CLOSES when the re-read after a reconnect fails
/// (supabase 2.12.2 `supabase_stream_builder.dart`, `_streamController
/// ?.close()`), so a live reader that does not open it again goes quiet for
/// good. Moved here from the coach dashboard (Mission 18 · MC-1) so the chat
/// can use it too; the dashboard re-exports it.
Stream<T> reopenWhenDone<T>(
  Stream<T> Function() open, {
  required String origin,
  Duration first = reopenFirstRetry,
  Duration max = reopenMaxRetry,
}) {
  late final StreamController<T> out;
  StreamSubscription<T>? sub;
  Timer? retry;
  var delay = first;
  void fail(Object e, StackTrace st) {
    reportError(origin, e, st);
    if (!out.isClosed) out.addError(e, st);
  }

  void subscribe() {
    try {
      sub = open().listen(
        (value) {
          delay = first;
          if (!out.isClosed) out.add(value);
        },
        onError: fail,
        onDone: () {
          if (out.isClosed) return;
          retry = Timer(delay, subscribe);
          delay = delay * 2 > max ? max : delay * 2;
        },
      );
    } catch (e, st) {
      fail(e, st);
    }
  }

  out = StreamController<T>(
    onListen: subscribe,
    onCancel: () {
      retry?.cancel();
      out.close();
      return sub?.cancel();
    },
  );
  return out.stream;
}
