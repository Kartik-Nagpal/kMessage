#!/usr/bin/env bash
# Builds a release-signed Android APK and a Linux x64 tarball, takes the
# Windows build that CI made from the same commit, and publishes them as a
# GitHub Release (tag v<version> from app/pubspec.yaml) together with the
# signed manifest installed copies update themselves from (update.json).
# The APK is for sideloading or Obtainium; the tarball and the zip carry
# their own installers.
#
#   ./release.sh             build, verify, tag and publish
#   ./release.sh --dry-run   build and verify only; print what would be published
#   ./release.sh --prerelease   publish as a pre-release (alpha/beta): "Latest" stays
#                               on the last full release. Use a version like 0.2.0-alpha.1+5
#   ./release.sh --no-windows   don't wait for CI's Windows build: publish without it
#                               (Windows copies then see no update for this release)
#
# The update manifest is signed with ~/.local/share/kmessage-signing/update_ed25519
# (see docs/development.md). That key and the Android keystore beside it stay on
# this machine; nothing on GitHub can sign a release.
#
# Before each release, bump `version:` in app/pubspec.yaml: the name (0.1.0)
# becomes the tag, and the build number after `+` must go up every release,
# or Android refuses to install the update. Needs app/android/key.properties
# (see docs/development.md) and the GitHub CLI (`gh`), signed in.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$root/app"

dry=0
windows=1
# The UI variant to release (one for now; see docs/adding-a-ui.md).
variant=classic
target=(-t "lib/main_$variant.dart" "--dart-define=KM_VARIANT=$variant")
pre=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry=1 ;;
    --prerelease) pre=(--prerelease) ;;
    --no-windows) windows=0 ;;
    -h | --help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done

say() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

for d in "$HOME/.local/flutter/bin" "$HOME/.local/go/bin"; do
  [[ -d $d && ":$PATH:" != *":$d:"* ]] && PATH="$d:$PATH"
done
command -v flutter >/dev/null || die "flutter not found (PATH or ~/.local/flutter)"
command -v gh >/dev/null || die "gh (GitHub CLI) not found"
[[ $(uname -m) == x86_64 ]] || die "the Linux tarball is x86_64: release from an x86_64 machine"

apksigner=""
for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/.local/android" "$HOME/Android/Sdk"; do
  [[ -n $sdk && -d $sdk/build-tools ]] || continue
  apksigner="$(ls -d "$sdk"/build-tools/*/apksigner 2>/dev/null | sort -V | tail -1)"
  [[ -n $apksigner ]] && break
done
[[ -n $apksigner ]] || die "apksigner not found (Android SDK build-tools)"

# --- what to release -----------------------------------------------------------
[[ -f $app/android/key.properties ]] || die "app/android/key.properties missing: release builds would be debug-signed (see docs/development.md)"

version_line="$(grep -m1 '^version:' "$app/pubspec.yaml" | awk '{print $2}')"
name="${version_line%%+*}" code="${version_line#*+}"
[[ $name != "$version_line" && $code =~ ^[0-9]+$ ]] || die "app/pubspec.yaml version must look like 1.2.3+4 (got $version_line)"
# The app knows its own version: the updater compares it with what a
# release offers.
target+=("--dart-define=KM_VERSION=$name" "--dart-define=KM_BUILD=$code")

update_key="$HOME/.local/share/kmessage-signing/update_ed25519"
[[ -f $update_key ]] || die "the update signing key is missing: $update_key (see docs/development.md)"
tag="v$name"

cd "$root"
if [[ -n $(git status --porcelain) ]]; then
  ((dry)) && echo "note: uncommitted changes (a real release refuses these)" || die "uncommitted changes: commit or stash them first"
fi
git fetch --quiet --tags origin
git rev-parse -q --verify "refs/tags/$tag" >/dev/null && die "tag $tag already exists: bump the version in app/pubspec.yaml"
head="$(git rev-parse HEAD)"
git branch -r --contains "$head" | grep -q . || ((dry)) || die "HEAD isn't pushed: git push first"

prev="$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || true)"
if [[ -n $prev ]]; then
  prev_line="$(git show "$prev:app/pubspec.yaml" | grep -m1 '^version:' | awk '{print $2}')"
  prev_code="${prev_line#*+}"
  ((code > prev_code)) || die "build number +$code must be higher than $prev's +$prev_code (app/pubspec.yaml)"
fi

# --- build and check the signature ---------------------------------------------
say "Building $tag (build $code)"
# One APK, 64-bit ARM only (abiFilters in android/app/build.gradle.kts).
# Don't switch to --split-per-abi later: it changes the version codes, and
# installs from these APKs stop updating.
(cd "$app" && flutter build apk --release --target-platform android-arm64 "${target[@]}")
apk="$app/build/app/outputs/flutter-apk/app-release.apk"

say "Checking the signature"
certs="$("$apksigner" verify --print-certs "$apk")"
grep -q 'CN=Android Debug' <<<"$certs" && die "APK is debug-signed: check app/android/key.properties"
sha256="$(grep -m1 'certificate SHA-256 digest' <<<"$certs" | awk '{print $NF}')"
echo "signing certificate SHA-256: $sha256"

rel="$app/build/release"
rm -rf "$rel"
mkdir -p "$rel"
out="$rel/kMessage-$name.apk"
cp "$apk" "$out"

say "Building the Linux app"
(cd "$app" && flutter build linux --release "${target[@]}")
bundle="$app/build/linux/x64/release/bundle"
pkg="kMessage-$name-linux-x64"
mkdir "$rel/$pkg"
cp -a "$bundle/." "$rel/$pkg/"
cp "$app/linux/packaging/install.sh" "$rel/$pkg/install.sh"
tarball="$rel/$pkg.tar.gz"
tar -C "$rel" --owner=0 --group=0 -czf "$tarball" "$pkg"
rm -rf "${rel:?}/$pkg"

# --- Windows: the zip CI built from this very commit -------------------------------
files=("android-arm64:$variant:$out" "linux-x64:$variant:$tarball")
zip=""
if ((windows)); then
  say "Fetching CI's Windows build of ${head:0:7}"
  run=""
  for _ in $(seq 1 90); do # up to 45 minutes for CI to finish
    read -r run status conclusion < <(gh run list --workflow CI --commit "$head" --event push --limit 1 \
      --json databaseId,status,conclusion --jq '.[0] | "\(.databaseId) \(.status) \(.conclusion)"' 2>/dev/null || true)
    [[ ${status:-} == completed ]] && break
    sleep 30
  done
  [[ ${status:-} == completed && ${conclusion:-} == success ]] ||
    die "CI hasn't built ${head:0:7} successfully (run ${run:-none}: ${status:-not found} ${conclusion:-}). Fix it, or release with --no-windows."
  win="$rel/windows"
  mkdir -p "$win"
  gh run download "$run" --name windows --dir "$win"
  ci_zip="$(ls "$win"/*-windows-x64-"$variant".zip 2>/dev/null | head -1)"
  [[ -n $ci_zip ]] || die "CI's Windows artifact has no zip for the $variant variant"
  # Repacked under the release's name (CI names it after the commit).
  wpkg="kMessage-$name-windows-x64"
  (cd "$win" && unzip -q "$ci_zip" && mv "$(basename "$ci_zip" .zip)" "$wpkg" && zip -qr "../$wpkg.zip" "$wpkg")
  rm -rf "$win"
  zip="$rel/$wpkg.zip"
  files+=("windows-x64:$variant:$zip")
fi

# --- the signed manifest installed copies update from -------------------------------
say "Signing the update manifest"
updatesign="$rel/updatesign"
(cd "$root/core" && go build -o "$updatesign" ./cmd/updatesign)
"$updatesign" sign -key "$update_key" -version "$name" -build "$code" -out "$rel" "${files[@]}"
"$updatesign" verify "$rel"
rm -f "$updatesign"

# --- notes and publish -----------------------------------------------------------
notes="$(mktemp)"
trap 'rm -f "$notes"' EXIT
{
  echo "## Changes"
  if [[ -n $prev ]]; then git log --format='- %s' "$prev..HEAD"; else git log --format='- %s' -20; fi
  echo
  echo "## Install"
  echo "**Android** (64-bit ARM): download \`kMessage-$name.apk\` and open it on your phone, or track this repo in Obtainium."
  echo "Signing certificate SHA-256: \`$sha256\`"
  echo
  echo "**Linux** (x86_64, glibc 2.38+, e.g. Ubuntu 24.04 or newer): download \`$pkg.tar.gz\`, then"
  echo '```'
  echo "tar xzf $pkg.tar.gz && $pkg/install.sh"
  echo '```'
  echo "It installs for your user only (no sudo) and tells you if system libraries are missing"
  echo "(on Ubuntu: \`sudo apt install libgtk-3-0t64 libwebkit2gtk-4.1-0 libmpv2\`). \`install.sh --uninstall\` removes it."
  if [[ -n $zip ]]; then
    echo
    echo "**Windows** (64-bit): download \`$(basename "$zip")\`, extract it, and in the extracted folder run"
    echo '```'
    echo "powershell -ExecutionPolicy Bypass -File install.ps1"
    echo '```'
  fi
  echo
  echo "Installed this way, kMessage updates itself from here on (Settings → Updates)."
} >"$notes"

if ((dry)); then
  say "Dry run: would publish $tag at ${head:0:7} with $(basename "$out") ($(du -h "$out" | cut -f1)), $(basename "$tarball") ($(du -h "$tarball" | cut -f1))${zip:+, $(basename "$zip") ($(du -h "$zip" | cut -f1))} and the signed update.json"
  cat "$notes"
  echo; echo "APK: $out"; echo "Linux: $tarball"; [[ -n $zip ]] && echo "Windows: $zip"; echo "Manifest: $rel/update.json"
  exit 0
fi

say "Publishing $tag"
assets=("$out" "$tarball")
[[ -n $zip ]] && assets+=("$zip")
gh release create "$tag" "${assets[@]}" "$rel/update.json" "$rel/update.json.sig" \
  --target "$head" --title "kMessage $name" --notes-file "$notes" "${pre[@]}"
