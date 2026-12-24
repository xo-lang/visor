#!/bin/sh
# Builds hv/libvisorhv.dylib and compiles bin/visor with the hypervisor entitlement.
# Targets macOS 15.0+ (Sequoia, Tahoe, Golden Gate, etc.) regardless of the build host OS.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
export MACOSX_DEPLOYMENT_TARGET=15.0

# Xo 0.64.1 to 0.65.2 cannot build cmd/visor with the native backend (an undefined block
# label), before 0.63.0 the Linux agent's vsock dial fails at run time, before 0.66.0
# clearing an empty list can crash a program (SIGBUS), and before 0.66.2 the Windows agent
# keeps a CPU busy while a command runs.
min_xo=0.66.2
have_xo=$(xo version 2>/dev/null | awk '{print $2}')
if [ -z "$have_xo" ] || [ "$(printf '%s\n%s\n' "$min_xo" "$have_xo" | sort -t. -k1,1n -k2,2n -k3,3n | head -n1)" != "$min_xo" ]; then
  echo "build.sh: need xo $min_xo or newer on PATH (found: ${have_xo:-none})" >&2
  exit 1
fi

clang -mmacosx-version-min=15.0 -O2 -Wall -Wextra -Winfinite-recursion -fPIC -shared \
  -framework Hypervisor -framework IOSurface -framework CoreFoundation \
  -install_name "$root/hv/libvisorhv.dylib" \
  -o "$root/hv/libvisorhv.dylib.tmp" \
  "$root/hv/visor_hv.c" "$root/hv/visor_virgl.c" "$root/hv/visor_cfs.c"
mv -f "$root/hv/libvisorhv.dylib.tmp" "$root/hv/libvisorhv.dylib"

clang -mmacosx-version-min=15.0 -O2 -Wall -Wextra -fobjc-arc -fPIC -shared \
  -framework Cocoa -framework Metal -framework QuartzCore -framework AudioToolbox \
  -install_name "$root/ui/libvisorui.dylib" \
  -o "$root/ui/libvisorui.dylib.tmp" \
  "$root/ui/visor_ui.m"
mv -f "$root/ui/libvisorui.dylib.tmp" "$root/ui/libvisorui.dylib"

mkdir -p "$root/bin"
clang -mmacosx-version-min=15.0 -O2 -Wall -Wextra -fobjc-arc \
  -framework Cocoa -framework Metal -framework QuartzCore -framework UniformTypeIdentifiers -framework IOSurface \
  -o "$root/bin/visor-ui.tmp" \
  "$root/ui/visor_ui_app.m" "$root/ui/visor_manager.m"
mv -f "$root/bin/visor-ui.tmp" "$root/bin/visor-ui"

xo build --entitlement=com.apple.security.hypervisor -o "$root/bin/visor.tmp" "$root/cmd/visor"
mv -f "$root/bin/visor.tmp" "$root/bin/visor"
xo build --targets=windows/arm64 -o "$root/bin/visor-agent" "$root/guest/agent"
xo build --targets=linux/arm64 -o "$root/bin/visor-agent-linux" "$root/guest/agent-linux"
xo build --targets=linux/arm64 -o "$root/bin/visor-sandboxd" "$root/guest/sandboxd"
echo "built $root/bin/visor, $root/bin/visor-ui, $root/bin/visor-agent.exe, $root/bin/visor-agent-linux, and $root/bin/visor-sandboxd"
