#!/bin/sh
# Checks that guest memory given back to macOS is really free (tests/hv/reclaim.c). Needs
# hv/libvisorhv.dylib from scripts/build.sh; skips itself where no VM can be created.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$root/work"
clang -mmacosx-version-min=15.0 -O1 -Wall -Wextra -framework Hypervisor \
  -o "$root/work/reclaim-test" "$root/tests/hv/reclaim.c" "$root/hv/libvisorhv.dylib"
codesign --force --sign - --entitlements "$root/entitlements.plist" "$root/work/reclaim-test" 2>/dev/null
"$root/work/reclaim-test"
