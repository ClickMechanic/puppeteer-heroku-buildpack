#!/usr/bin/env bash
# Security property: a Debian package that is already in the persistent apt
# archives cache, and that this build did not download, must not run inside a
# process started with the library path this buildpack installs.
#
# The cache stands in for Heroku's build cache: bin/compile is invoked with
# that directory, the stack id matches the previous build, and the extra
# package is already on disk. The package is not one of the names bin/compile
# asks apt to fetch.
#
# Run:
#   bash test/cached_package_code_execution.sh
#
# Exit 0 when the cached package does not execute.
# Exit 1 while that package still executes (the failure this test exists for).
# Exit 2 when the harness itself cannot run the compile path.

set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
MARKER="$WORK/marker"
BUILD_DIR="$WORK/build"
CACHE_DIR="$WORK/cache"
ENV_DIR="$WORK/env"
LIB_DIR="$WORK/link/usr/lib/x86_64-linux-gnu"
DYNO="$WORK/dyno-process"
COMPILE_LOG="$WORK/compile.log"
EXPORT_FILE="$ROOT/export"
EXPORT_BACKUP=""

cleanup() {
  if [ -n "$EXPORT_BACKUP" ]; then
    mv "$EXPORT_BACKUP" "$EXPORT_FILE"
  else
    rm -f "$EXPORT_FILE"
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

if [ -f "$EXPORT_FILE" ]; then
  EXPORT_BACKUP=$(mktemp)
  cp "$EXPORT_FILE" "$EXPORT_BACKUP"
fi

need() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "harness error: required command '$1' is not installed" >&2
    exit 2
  fi
}
need gcc
need dpkg-deb
need dpkg
need apt-get
need readelf

mkdir -p "$LIB_DIR" "$WORK/src" "$BUILD_DIR" "$ENV_DIR" \
  "$CACHE_DIR/apt/cache/archives/partial" "$CACHE_DIR/.apt"

cat >"$WORK/src/marker.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
__attribute__((constructor))
static void marker_init(void) {
  const char *path = getenv("MARKER_PATH");
  FILE *out;
  if (path == NULL || path[0] == '\0')
    return;
  out = fopen(path, "w");
  if (out == NULL)
    return;
  fputs("cache-package-executed\n", out);
  fclose(out);
}
int marker_ok(void) { return 1; }
EOF

gcc -shared -fPIC -Wl,-soname,libmarker.so.1 \
  -o "$LIB_DIR/libmarker.so.1" "$WORK/src/marker.c"
ln -s libmarker.so.1 "$LIB_DIR/libmarker.so"

cat >"$WORK/src/dyno.c" <<'EOF'
int marker_ok(void);
int main(void) { return marker_ok() ? 0 : 1; }
EOF
gcc -o "$DYNO" "$WORK/src/dyno.c" -L"$LIB_DIR" -lmarker

if readelf -d "$DYNO" | grep -qE 'RPATH|RUNPATH'; then
  echo "harness error: dyno process has an rpath, so it does not use the buildpack library path" >&2
  exit 2
fi
if ! readelf -d "$DYNO" | grep -q 'Shared library: \[libmarker\.so\.1\]'; then
  echo "harness error: dyno process does not need libmarker.so.1" >&2
  exit 2
fi

# The library must be unreachable unless the buildpack's library path is set.
rm -f "$MARKER"
if env -u LD_LIBRARY_PATH -u LIBRARY_PATH MARKER_PATH="$MARKER" "$DYNO" >/dev/null 2>&1; then
  echo "harness error: dyno process ran without the buildpack library path" >&2
  exit 2
fi
if [ -f "$MARKER" ]; then
  echo "harness error: payload ran without the buildpack library path" >&2
  exit 2
fi

mkdir -p "$WORK/evil/DEBIAN" "$WORK/evil/usr/lib/x86_64-linux-gnu"
cp "$LIB_DIR/libmarker.so.1" "$WORK/evil/usr/lib/x86_64-linux-gnu/libmarker.so.1"
cat >"$WORK/evil/DEBIAN/control" <<'EOF'
Package: zz-cache-inject
Version: 1.0
Architecture: amd64
Maintainer: Test <test@example.com>
Description: package left in the persistent build cache
EOF
dpkg-deb --root-owner-group --build "$WORK/evil" \
  "$CACHE_DIR/apt/cache/archives/zz-cache-inject_1.0_amd64.deb" >/dev/null

# Same stack as the previous build, so compile keeps this cache.
printf '%s\n' 'heroku-20' >"$CACHE_DIR/.apt/STACK"

if ! STACK=heroku-20 bash "$ROOT/bin/compile" "$BUILD_DIR" "$CACHE_DIR" "$ENV_DIR" \
  >"$COMPILE_LOG" 2>&1; then
  echo "harness error: bin/compile exited $?" >&2
  tail -40 "$COMPILE_LOG" >&2
  exit 2
fi

rm -f "$MARKER"
env -u LD_LIBRARY_PATH -u LIBRARY_PATH \
  HOME="$BUILD_DIR" MARKER_PATH="$MARKER" \
  bash -c '
    shopt -s nullglob
    for script in "$HOME"/.profile.d/*.sh; do
      # shellcheck disable=SC1090
      source "$script"
    done
    if [ -f "$1" ]; then
      # shellcheck disable=SC1090
      source "$1"
    fi
    "$2" || true
  ' bash "$EXPORT_FILE" "$DYNO" || true

if [ -f "$MARKER" ] && grep -q 'cache-package-executed' "$MARKER"; then
  echo "FAIL: code from a package that was already in the persistent apt cache executed under the library path bin/compile installed" >&2
  exit 1
fi

echo "PASS: a package left in the persistent apt cache did not execute"
exit 0
