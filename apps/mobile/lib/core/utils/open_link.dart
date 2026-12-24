import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:url_launcher/url_launcher.dart';

import '../observability/app_failure.dart';

/// Opens [url] outside the app for a tap on [what] ("the class link",
/// "YouTube"), and says so when it did not open (M17 · LNK-1).
///
/// Five links (a class's online link and "Join Live Class", an exercise's
/// video and "Find a form video", the guide sheet's "Watch form video") did
/// nothing and said nothing when they did not open: `launchUrl`'s answer was
/// dropped or swallowed, a malformed link threw from `Uri.parse` inside the
/// tap, and the exercise links asked `canLaunchUrl` first — which on Android
/// 11+ says no for every https link unless the manifest declares a VIEW query
/// (this app's does not), so they never opened there. `launchUrl` itself needs
/// no query: it is called directly.
///
/// When the link did not open: "Couldn't open [what]. [next]" in a SnackBar,
/// and a failure recorded under [origin] with the error's type (and platform
/// code) only — url_launcher and `Uri.parse` put the link in their message,
/// and a class link can carry its meeting's password (the N-5 rule).
/// Returns whether it opened.
Future<bool> openExternalLink(
  BuildContext context,
  String url, {
  required String what,
  required String origin,
  String next = 'Try again in a moment.',
  LaunchMode mode = LaunchMode.externalApplication,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  Object? error;
  StackTrace? stack;
  var opened = false;
  try {
    opened = await launchUrl(Uri.parse(url), mode: mode);
  } catch (e, s) {
    error = e;
    stack = s;
  }
  if (opened) return true;
  final code = error is PlatformException ? ' ${error.code}' : '';
  reportError(
      origin,
      StateError(error == null
          ? '$what did not open'
          : '$what did not open (${error.runtimeType}$code)'),
      stack);
  messenger
      ?.showSnackBar(SnackBar(content: Text("Couldn't open $what. $next")));
  return false;
}
