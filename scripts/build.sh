#!/bin/sh
# Builds hv/libvisorhv.dylib and compiles bin/visor with the hypervisor entitlement.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)

clang -O2 -Wall -Wextra -fPIC -shared -framework Hypervisor \
  -install_name "$root/hv/libvisorhv.dylib" \
  -o "$root/hv/libvisorhv.dylib" \
  "$root/hv/visor_hv.c"

mkdir -p "$root/bin"
xo build --entitlement=com.apple.security.hypervisor -o "$root/bin/visor" "$root/cmd/visor"
echo "built $root/bin/visor"
