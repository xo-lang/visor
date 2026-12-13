#!/bin/sh
# Builds hv/libvisorhv.dylib and compiles bin/visor with the hypervisor entitlement.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)

clang -O2 -Wall -Wextra -fPIC -shared -framework Hypervisor \
  -install_name "$root/hv/libvisorhv.dylib" \
  -o "$root/hv/libvisorhv.dylib" \
  "$root/hv/visor_hv.c"

clang -O2 -Wall -Wextra -fobjc-arc -fPIC -shared \
  -framework Cocoa -framework Metal -framework QuartzCore -framework AudioToolbox \
  -install_name "$root/ui/libvisorui.dylib" \
  -o "$root/ui/libvisorui.dylib" \
  "$root/ui/visor_ui.m"

mkdir -p "$root/bin"
clang -O2 -Wall -Wextra -fobjc-arc \
  -framework Cocoa -framework Metal -framework QuartzCore -framework UniformTypeIdentifiers \
  -o "$root/bin/visor-ui" \
  "$root/ui/visor_ui_app.m"

xo build --entitlement=com.apple.security.hypervisor -o "$root/bin/visor" "$root/cmd/visor"
xo build --targets=windows/arm64 -o "$root/bin/visor-agent" "$root/guest/agent"
echo "built $root/bin/visor, $root/bin/visor-ui, and $root/bin/visor-agent.exe"
