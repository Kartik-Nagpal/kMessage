#!/usr/bin/env bash
# The one place that knows how the Go core is built. Every build of it goes
# through here (Gradle, the Linux CMake build, build-windows-dll.sh, CI and
# the test commands), so none of them can forget a flag.
#
#   core/build.sh test [go test args]   run the tests (default: ./...)
#   core/build.sh vet                   go vet
#   core/build.sh lib <output>          the shared library the app loads
#                                       (GOOS/GOARCH/CC/CGO_LDFLAGS from the
#                                       environment pick the target)
#   core/build.sh kcli [output]         the dev CLI (default: bin/kcli)
#   core/build.sh tags                  print the build tags
#
# KCORE_STRIP=1 strips symbols from `lib` (release builds for phones and Windows).
# KCORE_TAGS adds build tags (e.g. kcoretest, the library with a fake phone inside).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
[[ -d $HOME/.local/go/bin ]] && PATH="$HOME/.local/go/bin:$PATH"

# Build tags, one per line in BUILD_TAGS (the Windows CMake build reads the
# same file). sqlite_fts5: full-text search in the bundled SQLite.
tags="$(grep -v '^#' BUILD_TAGS | xargs)"
[[ -n ${KCORE_TAGS:-} ]] && tags="$tags $KCORE_TAGS"
export CGO_ENABLED=1

cmd="${1:-}"
[[ $# -gt 0 ]] && shift
case "$cmd" in
  tags) echo "$tags" ;;
  test)
    [[ $# -eq 0 ]] && set -- ./...
    exec go test -tags "$tags" "$@" ;;
  vet) exec go vet -tags "$tags" ./... ;;
  kcli) exec go build -tags "$tags" -o "${1:-bin/kcli}" ./cmd/kcli ;;
  lib)
    out="${1:?usage: build.sh lib <output>}"
    ldflags=()
    [[ ${KCORE_STRIP:-} == 1 ]] && ldflags=(-ldflags "-s -w")
    go build -tags "$tags" -trimpath "${ldflags[@]}" -buildmode=c-shared -o "$out" ./ffi
    rm -f "${out%.*}.h" # cgo writes a C header beside it; the app doesn't use it
    ;;
  *)
    sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 2 ;;
esac
