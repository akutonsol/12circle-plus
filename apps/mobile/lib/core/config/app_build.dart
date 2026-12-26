import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// OD-24 · the minimum-app-build gate (migration 236), app side.
///
/// The build number this binary reports to the server in the `x-app-build`
/// header on every request. Unset, it is the literal default below, which
/// app_build_gate_test.dart holds equal to pubspec.yaml's `+N`.
/// `flutter build --build-number` does NOT change it, so a build with its own
/// number must pass the same value as `--dart-define=APP_BUILD`: build with
/// `scripts/flutter_build.sh`, which passes both (dart_defines/README.md;
/// test/unit/app_build_number_guard_test.dart guards the build commands).
///
/// The server only ACTS on it when the owner turns enforcement on and sets a
/// minimum (app_release_policy, OFF by default): a scoring RPC then answers an
/// older build with SQLSTATE PT426 (HTTP 426), and [app_version_policy] reports
/// `supported = false`. The header is not a credential: it retires old builds.
const int kAppBuild = int.fromEnvironment('APP_BUILD', defaultValue: 1);

const String appBuildHeader = 'x-app-build';

/// Sent with every Supabase request (Supabase.initialize(headers: ...)).
const Map<String, String> appBuildHeaders = {appBuildHeader: '$kAppBuild'};

/// SQLSTATE the server raises for an unsupported build (236).
const String appUpdateRequiredCode = 'PT426';

/// True once the server has said this build is no longer supported. The app
/// shows [AppUpdateGate]'s screen over everything while it is true.
final ValueNotifier<bool> appUpdateRequired = ValueNotifier<bool>(false);

/// Whether [error] is the server refusing this build.
bool isAppUpdateRequired(Object? error) =>
    error is PostgrestException && error.code == appUpdateRequiredCode;

/// Records a refusal seen on any request: returns true (and raises the gate)
/// when [error] is the server's "update required".
bool noteAppUpdateRequired(Object? error) {
  if (!isAppUpdateRequired(error)) return false;
  appUpdateRequired.value = true;
  return true;
}

/// Asks the server whether this build is still supported (after sign-in: the
/// function is not granted to anon, 122). A database without migration 236,
/// a failed read, or a signed-out client changes nothing.
Future<void> refreshAppVersionPolicy([SupabaseClient? client]) async {
  try {
    final db = client ?? Supabase.instance.client;
    if (db.auth.currentUser == null) return;
    final rows = await db.rpc('app_version_policy');
    applyAppVersionPolicy(rows);
  } catch (_) {
    // Not an outage: an older server has no policy, and a failed read must not
    // lock anybody out. Enforcement still happens server-side on each call.
  }
}

/// The policy row as the RPC returns it (a list of one map).
void applyAppVersionPolicy(Object? rows) {
  final row = rows is List && rows.isNotEmpty ? rows.first : rows;
  if (row is Map && row['supported'] == false) appUpdateRequired.value = true;
}

/// Shows [child], or -- once the server has refused this build -- a screen
/// over everything that says the app must be updated. Wording is a neutral
/// placeholder (owner copy, OD-24).
class AppUpdateGate extends StatelessWidget {
  const AppUpdateGate({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: appUpdateRequired,
        child: child,
        builder: (context, refused, child) => Stack(
          fit: StackFit.expand,
          children: [
            child!,
            if (refused) const AppUpdateRequiredScreen(),
          ],
        ),
      );
}

class AppUpdateRequiredScreen extends StatelessWidget {
  const AppUpdateRequiredScreen({super.key});

  @override
  Widget build(BuildContext context) => Material(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Semantics(
                container: true,
                liveRegion: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.system_update, size: 56),
                    const SizedBox(height: 16),
                    Text('Update required',
                        style: Theme.of(context).textTheme.headlineSmall,
                        textAlign: TextAlign.center),
                    const SizedBox(height: 8),
                    const Text(
                      'This version of the app is no longer supported. '
                      'Please install the latest version from your app store.',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}
