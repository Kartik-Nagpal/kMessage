#!/usr/bin/env bash
# Builds kMessage and installs it on this Linux machine and on every plugged-in
# Android phone (USB debugging on), then (re)starts it everywhere.
#
#   ./install.sh               desktop + all phones
#   ./install.sh --desktop     desktop only
#   ./install.sh --phones      phones only
#   ./install.sh --release     release APK instead of debug (release key if set up, see docs/development.md)
#   ./install.sh --no-launch   install without (re)starting the app
#   ./install.sh --variant=NAME  which UI to build (default: classic; see docs/adding-a-ui.md)
#
# Finds Flutter and the Android SDK on PATH, or at ~/.local/flutter and
# ~/.local/android (see docs/development.md for the toolchain).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$root/app"

only_desktop=0 only_phones=0 apk_mode=debug launch=1 variant=classic
for arg in "$@"; do
  case "$arg" in
    --desktop) only_desktop=1 ;;
    --phones) only_phones=1 ;;
    --release) apk_mode=release ;;
    --no-launch) launch=0 ;;
    --variant=*) variant="${arg#--variant=}" ;;
    -h | --help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

desktop=$((only_desktop || !only_phones)) phones=$((only_phones || !only_desktop))

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }

# --- tools -------------------------------------------------------------------
for d in "$HOME/.local/flutter/bin" "$HOME/.local/go/bin"; do
  [[ -d $d && ":$PATH:" != *":$d:"* ]] && PATH="$d:$PATH"
done
command -v flutter >/dev/null || { echo "flutter not found (PATH or ~/.local/flutter)" >&2; exit 1; }

adb=""
if ((phones)); then
  for c in "$(command -v adb || true)" "${ANDROID_HOME:-}/platform-tools/adb" \
    "${ANDROID_SDK_ROOT:-}/platform-tools/adb" "$HOME/.local/android/platform-tools/adb" \
    "$HOME/Android/Sdk/platform-tools/adb"; do
    [[ -n $c && -x $c ]] && { adb="$c"; break; }
  done
  [[ -n $adb ]] || { warn "adb not found: skipping phones"; phones=0; }
fi

# --- phones: who's plugged in ------------------------------------------------
serials=()
if ((phones)); then
  "$adb" start-server >/dev/null 2>&1 || true
  while read -r serial state _; do
    case "$state" in
      device) serials+=("$serial") ;;
      unauthorized) warn "phone $serial: unlock it and tap Allow on the USB debugging prompt, then re-run" ;;
      offline) warn "phone $serial is offline: replug it" ;;
    esac
  done < <("$adb" devices | tail -n +2)
  ((${#serials[@]})) || { warn "no authorized phones plugged in"; phones=0; }
fi

cd "$app"
# Each UI variant has its own entry point; the rest of the app is shared.
[[ -f lib/main_$variant.dart ]] || { echo "no such UI variant: $variant (expected app/lib/main_$variant.dart)" >&2; exit 2; }
# The version and build number from pubspec.yaml go into the app: the
# updater compares them with what a release offers.
version_line="$(grep -m1 '^version:' pubspec.yaml | awk '{print $2}')"
target=(-t "lib/main_$variant.dart" "--dart-define=KM_VARIANT=$variant"
  "--dart-define=KM_VERSION=${version_line%%+*}" "--dart-define=KM_BUILD=${version_line#*+}")

# --- desktop -------------------------------------------------------------------
if ((desktop)); then
  say "Building the Linux app"
  flutter build linux --release "${target[@]}"
  exe="$app/build/linux/x64/release/bundle/kmessage"
  # The committed Windows core should track the Go code (Windows builds use it as-is).
  dll_t=$(git -C "$root" log -1 --format=%ct -- core/bin/kcore.dll 2>/dev/null || true)
  src_t=$(git -C "$root" log -1 --format=%ct -- core ':(exclude)core/bin' 2>/dev/null || true)
  if [[ -n $(git -C "$root" status --porcelain -- core/bin/kcore.dll 2>/dev/null) ]] || ((${src_t:-0} > ${dll_t:-0})); then
    warn "core/bin/kcore.dll is behind core/ or uncommitted: run core/build-windows-dll.sh and commit it"
  fi
  if ((launch)); then
    # rebuild-only (.next): the installed daily app has the same process name,
    # so this branch never stops a running kMessage. Restore the restart
    # (pkill -x kmessage, wait, start) at cutover.
    if pgrep -x kmessage >/dev/null; then
      warn "a kMessage is already running (the daily app?): not starting the rebuild beside it. Run $exe yourself."
      launch=0
    else
      say "Starting kMessage"
    fi
  fi
  if ((launch)); then
    # Run from a terminal without the desktop's display (ssh, an agent): borrow it.
    if [[ -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]] && command -v systemctl >/dev/null; then
      while IFS='=' read -r k v; do
        case "$k" in DISPLAY | WAYLAND_DISPLAY | XAUTHORITY | DBUS_SESSION_BUS_ADDRESS) export "$k=$v" ;; esac
      done < <(systemctl --user show-environment 2>/dev/null)
    fi
    setsid -f "$exe" >/dev/null 2>&1 </dev/null
  fi
fi

# --- phones --------------------------------------------------------------------
if ((phones)); then
  say "Building the Android app ($apk_mode)"
  # 64-bit ARM only (see abiFilters in android/app/build.gradle.kts).
  flutter build apk "--$apk_mode" --target-platform android-arm64 "${target[@]}"
  apk="$app/build/app/outputs/flutter-apk/app-$apk_mode.apk"
  pkg=$(grep -m1 'applicationId = ' android/app/build.gradle.kts | sed -E 's/.*"(.*)".*/\1/')
  pkg+=$(grep -m1 'applicationIdSuffix = ' android/app/build.gradle.kts | sed -E 's/.*"(.*)".*/\1/' || true)
  for s in "${serials[@]}"; do
    model=$("$adb" -s "$s" shell getprop ro.product.model 2>/dev/null | tr -d '\r')
    say "Installing on $model ($s)"
    # --user 0: Samsung's Secure Folder is a second Android user adb can't install into.
    if "$adb" -s "$s" install -r --user 0 "$apk"; then
      ((launch)) && "$adb" -s "$s" shell monkey -p "$pkg" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1 || true
    else
      warn "install failed on $s (a differently-signed copy installed? uninstall it first. Or not a 64-bit ARM phone)"
    fi
  done
fi

say "Done"
