#!/usr/bin/env bash
# CN-4 · build the app so its x-app-build header equals its real build number.
#
# kAppBuild (lib/core/config/app_build.dart) is a compile-time define. Giving
# flutter only a build number changes the binary's build number but not the
# define, so the header would report the wrong build to the minimum-build gate
# (migration 236). This wrapper passes BOTH --build-number=N and
# --dart-define=APP_BUILD=N with one value. It does not choose N.
#
# usage: scripts/flutter_build.sh <target> [--build-number=N | --build-number N] [other args...]
#   target   any `flutter build` target: web, apk, appbundle, ipa, ios, ...
#   N        a whole number; default: pubspec.yaml's +N
#   FLUTTER_BUILD_SH_DRY_RUN=1  print the command (one argument per line after
#            "DRY_RUN:") instead of running it. Deliberately not a generic DRY_RUN:
#            a CI job that sets DRY_RUN for something else must still build.
#
# Refuses a caller-supplied APP_BUILD: the build number is the only input.
# Flutter takes a define as --dart-define=K=V, --dart-define K=V, -DK=V, -D K=V
# and the alias --DartDefines (flutter_tools flutter_command.dart,
# usesDartDefineOption: abbr 'D', aliases ['DartDefines']). Rather than chase
# spellings, ANY argument that mentions APP_BUILD is refused, as is a
# --dart-define-from-file file that mentions it.
set -euo pipefail

die() { echo "flutter_build.sh: $*" >&2; exit 2; }

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$(cd "$here/.." && pwd)"

[ "$#" -ge 1 ] || die "missing target (usage: scripts/flutter_build.sh <target> [--build-number=N] [args...])"
target="$1"; shift
case "$target" in ''|-*) die "first argument must be the build target, got '$target'";; esac

n=""; n_set=0; rest=()
set_n() {
  [ "$n_set" -eq 0 ] || die "--build-number given more than once"
  n="$1"; n_set=1
}
check_define_file() {
  local f="$1"
  case "$f" in /*) ;; *) f="$app/$f";; esac
  [ -f "$f" ] || die "define file not found: $1"
  if grep -q 'APP_BUILD' "$f"; then die "$1 sets APP_BUILD; remove it (the build number sets it)"; fi
}
for a in "$@"; do
  case "$a" in
    *APP_BUILD*) die "do not pass APP_BUILD (got '$a'); pass --build-number and it is set to match" ;;
  esac
done
while [ "$#" -gt 0 ]; do
  a="$1"; shift
  case "$a" in
    --build-number=*) set_n "${a#--build-number=}" ;;
    --build-number)   [ "$#" -ge 1 ] || die "--build-number needs a value"; set_n "$1"; shift ;;
    --dart-define|--DartDefines|-D)
      # The next argument is the define's value, never one of our options.
      [ "$#" -ge 1 ] || die "$a needs a value"
      rest+=("$a" "$1"); shift ;;
    --dart-define-from-file=*) check_define_file "${a#--dart-define-from-file=}"; rest+=("$a") ;;
    --dart-define-from-file)
      [ "$#" -ge 1 ] || die "--dart-define-from-file needs a value"
      check_define_file "$1"; rest+=("$a" "$1"); shift ;;
    *) rest+=("$a") ;;
  esac
done

if [ "$n_set" -eq 0 ]; then
  n="$(sed -nE 's/^version:[[:space:]]*[^+[:space:]]+\+([0-9]+)[[:space:]]*$/\1/p' "$app/pubspec.yaml" | head -n 1)"
  [ -n "$n" ] || die "pubspec.yaml has no version +N; pass --build-number"
fi

# kAppBuild is an int and Android's versionCode tops out at 2100000000.
[[ "$n" =~ ^[0-9]+$ ]] || die "build number must be a whole number, got '$n'"
[ "${#n}" -le 10 ] && [ "$((10#$n))" -le 2100000000 ] || die "build number $n is above 2100000000"
n="$((10#$n))"

cmd=(flutter build "$target" --build-number="$n" --dart-define=APP_BUILD="$n")
if [ "${#rest[@]}" -gt 0 ]; then cmd+=("${rest[@]}"); fi

if [ "${FLUTTER_BUILD_SH_DRY_RUN:-0}" = "1" ]; then
  echo "DRY_RUN:"
  printf '%s\n' "${cmd[@]}"
  exit 0
fi
cd "$app"
exec "${cmd[@]}"
