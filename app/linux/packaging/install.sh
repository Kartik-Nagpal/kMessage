#!/usr/bin/env bash
# Installs kMessage from this release tarball for the current user (no root).
#
#   ./install.sh              install or update
#   ./install.sh --uninstall  remove the app (keeps your pairing and messages)
#
# The app goes to ~/.local/lib/kmessage, the `kmessage` command to
# ~/.local/bin, and a launcher to the app grid. Data stays in
# ~/.local/share/kmessage, untouched by both install and uninstall.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
dest="$HOME/.local/lib/kmessage"
bin="$HOME/.local/bin/kmessage"
apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
entry="$apps/com.knagpal.kmessage.desktop"
autostart="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/kmessage.desktop"

case "${1:-}" in
  "") ;;
  --uninstall)
    pkill -x kmessage 2>/dev/null || true
    rm -rf "$dest"
    [[ -L $bin ]] && rm -f "$bin"
    rm -f "$entry" "$autostart"
    echo "kMessage removed. Your pairing and messages are still in ~/.local/share/kmessage (delete it to forget them)."
    exit 0 ;;
  -h | --help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
esac

[[ -x $here/kmessage ]] || { echo "run this from the extracted kMessage folder" >&2; exit 1; }
[[ $(uname -m) == x86_64 ]] || { echo "this build is for x86_64 (64-bit Intel/AMD) only" >&2; exit 1; }

# System libraries the bundle doesn't carry (GTK, WebKitGTK, libmpv, ...).
# libdartjni.so is skipped: it links a Java VM but is only loaded on Android.
missing="$(for f in "$here/kmessage" "$here"/lib/*.so; do
  [[ $f == */libdartjni.so ]] || LD_LIBRARY_PATH="$here/lib" ldd "$f" 2>/dev/null
done | awk '/not found/ {print $1}' | sort -u)"
if [[ -n $missing ]]; then
  echo "Missing system libraries:" >&2
  sed 's/^/  /' <<<"$missing" >&2
  cat >&2 <<'EOF'
Install them first. On Ubuntu 24.04+ / Debian 13+:
  sudo apt install libgtk-3-0t64 libwebkit2gtk-4.1-0 libmpv2
Fedora:  sudo dnf install gtk3 webkit2gtk4.1 mpv-libs
Arch:    sudo pacman -S gtk3 webkit2gtk-4.1 mpv
EOF
  exit 1
fi

# Optional: recording voice messages shells out to these. Everything else
# works without them, so this only warns.
no_tools="$(for t in parecord pactl ffmpeg; do command -v "$t" >/dev/null || echo "$t"; done | xargs)"
if [[ -n $no_tools ]]; then
  cat >&2 <<EOF
Note: recording voice messages needs $no_tools (playing them doesn't).
  Ubuntu/Debian:  sudo apt install pulseaudio-utils ffmpeg
EOF
fi

# Copy beside the old install, then swap, so a failed copy leaves it intact.
mkdir -p "$(dirname "$dest")"
rm -rf "$dest.new"
cp -a "$here/." "$dest.new"
rm -f "$dest.new/install.sh"
rm -rf "$dest.old"
[[ -e $dest ]] && mv "$dest" "$dest.old"
mv "$dest.new" "$dest"
rm -rf "$dest.old"

mkdir -p "$(dirname "$bin")"
ln -sfn "$dest/kmessage" "$bin"

# Same entry the app writes on launch (lib/services/desktop_shell.dart), so
# it's in the app grid before the first run.
mkdir -p "$apps"
cat >"$entry" <<EOF
[Desktop Entry]
Type=Application
Name=kMessage
Comment=Google Messages on the desktop
Exec="$dest/kmessage"
Icon=$dest/data/flutter_assets/assets/tray.png
StartupWMClass=com.knagpal.kmessage
Categories=Network;Chat;InstantMessaging;
Terminal=false
EOF
command -v update-desktop-database >/dev/null && update-desktop-database -q "$apps" 2>/dev/null || true

echo "kMessage installed to $dest."
echo "Open it from the app grid, or run: kmessage"
pgrep -x kmessage >/dev/null && echo "kMessage is running: quit it from the tray and reopen it to use this version." || true
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo "(~/.local/bin isn't on your PATH, so the 'kmessage' command needs the full path.)" ;; esac
