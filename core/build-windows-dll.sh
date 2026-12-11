#!/usr/bin/env bash
# Cross-compiles the Go core for Windows into core/bin/kcore.dll (committed, so
# the Windows PC can build the app without Go or MinGW). Re-run after changing
# anything in core/ and commit the new DLL.
#
# Needs Go and MinGW-w64: sudo apt install gcc-mingw-w64-x86-64
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
GOOS=windows GOARCH=amd64 CC=x86_64-w64-mingw32-gcc KCORE_STRIP=1 ./build.sh lib bin/kcore.dll
echo "built core/bin/kcore.dll ($(du -h bin/kcore.dll | cut -f1))"
