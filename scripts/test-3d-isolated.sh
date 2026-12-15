#!/bin/bash
# Isolated Tiers 1–3 3D verification harness (no VM boot required, < 10 s):
#   Tier 1a: KosmicKrisp host-direct Vulkan 1.4 / Metal 4 suite (caps, OPTIMAL+host_import pixel
#            readback, RGB32 TBO views, 3000-frame vkcube rerecord+semaphore stress, 4-thread concurrency)
#   Tier 1b: DXMT host-direct D3D11/DXGI suite (FL 11_1, SharedResourceTier 3, 50x 2-device shared SHM
#            texture init+RTV peer readback race test, 200x dxmt_event FD-leak check)
#   Tier 1c: ANGLE Metal host-direct EGL/GLES 3.0 + IOSurface FBO render lifecycle suite
#   Tier 2:  virglrenderer thread-server suite (mixed Neptune+Venus overlap, 16-ctx simultaneous wave,
#            30-round Venus/Neptune blob+fence churn FD-leak check, reset recovery)
#   Tier 3:  VirtIO-GPU async lock-hierarchy torture tests (stalled ctrlq RPC vs ISR/cursorq/Venus
#            fences, mid-flight reset dropping stale completions)
#
# Usage:
#   ./scripts/test-3d-isolated.sh                # runs with MTL_DEBUG_LAYER=1 (default)
#   ./scripts/test-3d-isolated.sh --asan         # also runs Tiers 1–2 under AddressSanitizer
#   ./scripts/test-3d-isolated.sh --no-metal-dbg # disables MTL_DEBUG_LAYER
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

USE_ASAN=0
METAL_DBG=1
while [ $# -gt 0 ]; do
  case "$1" in
    --asan) USE_ASAN=1; shift ;;
    --no-metal-dbg) METAL_DBG=0; shift ;;
    *) echo "usage: $0 [--asan] [--no-metal-dbg]" >&2; exit 2 ;;
  esac
done

VIRGL_LIB="$root/work/virgl/lib"
if [ ! -f "$VIRGL_LIB/libvirglrenderer.1.dylib" ]; then
  echo "error: $VIRGL_LIB/libvirglrenderer.1.dylib not found; run ./scripts/build-virgl-deps.sh first" >&2
  exit 1
fi

TMPDIR_ISO=$(mktemp -d /tmp/visor-3d-isolated.XXXXXX)
trap 'rm -rf "$TMPDIR_ISO"' EXIT

CFLAGS_EXTRA=""
ENV_PREFIX=""
if [ "$USE_ASAN" -eq 1 ]; then
  CFLAGS_EXTRA="-O1 -g -fsanitize=address"
  ENV_PREFIX="ASAN_OPTIONS=detect_leaks=0"
else
  CFLAGS_EXTRA="-O2"
fi
if [ "$METAL_DBG" -eq 1 ]; then
  ENV_PREFIX="${ENV_PREFIX:+$ENV_PREFIX }MTL_DEBUG_LAYER=1"
fi

run_with_env() {
  if [ -n "$ENV_PREFIX" ]; then
    env $ENV_PREFIX "$@"
  else
    "$@"
  fi
}

# Tier 1a: KosmicKrisp host-direct Vulkan 1.4 / Metal 4
if [ -f "$VIRGL_LIB/libvulkan_kosmickrisp.dylib" ] && [ -d "$root/work/virgl-deps/mesa/include/vulkan" ]; then
  clang $CFLAGS_EXTRA -Wall -Wextra \
    -I"$root/work/virgl-deps/mesa/include" \
    "$root/tests/3d/test_kosmickrisp.c" \
    -o "$TMPDIR_ISO/test_kosmickrisp"
  VK_LOADER_LIB=""
  VK_LAYER_DIR=""
  for p in /opt/homebrew/opt/vulkan-loader/lib/libvulkan.1.dylib /usr/local/opt/vulkan-loader/lib/libvulkan.1.dylib; do
    [ -f "$p" ] && VK_LOADER_LIB="$p" && break
  done
  for d in /opt/homebrew/opt/vulkan-validationlayers/share/vulkan/explicit_layer.d /usr/local/opt/vulkan-validationlayers/share/vulkan/explicit_layer.d; do
    [ -d "$d" ] && VK_LAYER_DIR="$d" && break
  done
  if [ -n "$VK_LOADER_LIB" ] && [ -n "$VK_LAYER_DIR" ]; then
    cat > "$TMPDIR_ISO/kk_icd.json" <<EOF
{
  "file_format_version": "1.0.0",
  "ICD": {
    "library_path": "$VIRGL_LIB/libvulkan_kosmickrisp.dylib",
    "api_version": "1.4.0"
  }
}
EOF
    VK_LAYER_LIB="$(dirname "$(dirname "$(dirname "$VK_LAYER_DIR")")")/lib"
    run_with_env env \
      VISOR_VK_VALIDATE=1 \
      VK_ICD_FILENAMES="$TMPDIR_ISO/kk_icd.json" \
      VK_DRIVER_FILES="$TMPDIR_ISO/kk_icd.json" \
      VK_LAYER_PATH="$VK_LAYER_DIR" \
      DYLD_FALLBACK_LIBRARY_PATH="$VK_LAYER_LIB:${DYLD_FALLBACK_LIBRARY_PATH:-}" \
      "$TMPDIR_ISO/test_kosmickrisp" "$VK_LOADER_LIB"
  else
    run_with_env "$TMPDIR_ISO/test_kosmickrisp" "$VIRGL_LIB/libvulkan_kosmickrisp.dylib"
  fi
else
  echo "==> Skipping Tier 1a: KosmicKrisp dylib or mesa Vulkan headers not present"
fi

# Tier 1b: DXMT host-direct D3D11/DXGI on Metal
if [ -f "$VIRGL_LIB/libdxmt-native.dylib" ] && [ -d "$root/work/virgl-deps/dxmt/include/native/directx" ] && [ -d "$root/work/virgl-deps/dxmt-stage/include" ]; then
  clang++ $CFLAGS_EXTRA -std=c++17 -Wall -Wextra -Wno-unused-parameter -Wno-extern-c-compat \
    -I"$root/work/virgl-deps/dxmt/include/native/directx" \
    -I"$root/work/virgl-deps/dxmt/include/native/windows" \
    -I"$root/work/virgl-deps/dxmt-stage/include" \
    "$root/tests/3d/test_dxmt.cpp" \
    -o "$TMPDIR_ISO/test_dxmt"
  run_with_env "$TMPDIR_ISO/test_dxmt" "$VIRGL_LIB/libdxmt-native.dylib"
else
  echo "==> Skipping Tier 1b: DXMT dylib or headers not present"
fi

# Tier 1c: ANGLE Metal host-direct EGL/GLES 3.0 + IOSurface
if [ -f "$VIRGL_LIB/libEGL.dylib" ] && [ -f "$VIRGL_LIB/libGLESv2.dylib" ]; then
  clang $CFLAGS_EXTRA -Wall -Wextra \
    -I"$root/work/virgl/include" \
    -framework CoreFoundation -framework IOSurface \
    "$root/tests/3d/test_angle.c" \
    -o "$TMPDIR_ISO/test_angle"
  run_with_env "$TMPDIR_ISO/test_angle" "$VIRGL_LIB/libEGL.dylib" "$VIRGL_LIB/libGLESv2.dylib"
fi

# Tier 1d: Native ARM64 Direct3D 12 (vkd3d-proton -> KosmicKrisp) + DXMT cross-API zero-copy
if [ -f "$VIRGL_LIB/libvkd3d-proton-d3d12.dylib" ] && [ -d "$root/work/virgl-deps/vkd3d-stage/include/vkd3d-proton" ] && [ -f "$root/work/virgl-deps/build-vkd3d/subprojects/directx-native/libdirectx-native.a" ]; then
  clang $CFLAGS_EXTRA -Wall -Wextra -Wno-unused-parameter -c \
    -I"$root/work/virgl-deps/vkd3d-stage/include/vkd3d-proton" \
    -I"$root/work/virgl-deps/virglrenderer-venus/subprojects/directx-native/include" \
    "$root/tests/3d/test_d3d12.c" \
    -o "$TMPDIR_ISO/test_d3d12.o"
  clang++ $CFLAGS_EXTRA -std=c++17 -Wall -Wextra -Wno-unused-parameter -Wno-extern-c-compat -c \
    -I"$root/work/virgl-deps/dxmt/include/native/directx" \
    -I"$root/work/virgl-deps/dxmt/include/native/windows" \
    -I"$root/work/virgl-deps/dxmt-stage/include" \
    "$root/tests/3d/test_d3d12_dxmt_peer.cpp" \
    -o "$TMPDIR_ISO/test_d3d12_dxmt_peer.o"
  clang++ $CFLAGS_EXTRA \
    "$TMPDIR_ISO/test_d3d12.o" "$TMPDIR_ISO/test_d3d12_dxmt_peer.o" \
    "$root/work/virgl-deps/build-vkd3d/subprojects/directx-native/libdirectx-native.a" \
    -o "$TMPDIR_ISO/test_d3d12"
  run_with_env "$TMPDIR_ISO/test_d3d12" "$VIRGL_LIB"
else
  echo "==> Skipping Tier 1d: vkd3d-proton dylib or headers not present"
fi

# Tier 2: virglrenderer thread-server mixed-backend & leak stress
clang $CFLAGS_EXTRA -Wall -Wextra \
  -Wl,-rpath,"$VIRGL_LIB" \
  -I"$root/work/virgl/include" \
  "$root/tests/3d/test_virgl_server.c" \
  -o "$TMPDIR_ISO/test_virgl_server"
run_with_env "$TMPDIR_ISO/test_virgl_server" "$VIRGL_LIB"

# Tier 3: VirtIO-GPU async lock-hierarchy torture tests
echo "==> Tier 3: VirtIO-GPU async lock-hierarchy torture suite (xo test ./virtio)"
xo test ./virtio

echo "==> All isolated 3D tiers (1-3) passed!"
