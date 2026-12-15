#!/bin/bash
# build-guest-venus-icd.sh: cross-build the Windows 11 ARM64 guest Venus Vulkan ICD
# (vulkan_virtio.dll from utmapp/mesa) on macOS with llvm-mingw, applying Visor's
# guest-side Mesa patches. The output is a test ICD you load in a guest with
# VK_DRIVER_FILES (non-elevated processes only) or package via utmapp/viogpu-wddm
# (VIOGPU_UMD_DIR). See knowledgebase/gotchas/vulkan-fps-ceiling-vblank-pacing.md.
#
# Usage: ./scripts/build-guest-venus-icd.sh [out_dir]
# Prerequisites: meson, ninja, python3, curl, unzip, git.
# Downloads (cached in ~/.cache/visor/guest-venus, never committed):
#   - llvm-mingw (UCRT, macOS universal)
#   - Microsoft.Windows.WDK.ARM64 + Microsoft.Windows.SDK.CPP NuGet packages
#     (headers only: d3d10umddi.h, d3dkmthk.h, ...; Mesa include/winddk/README.txt)
#   - utmapp/mesa at the pinned commit below
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
out="${1:-$root/build/guest-venus-icd}"
cache="${VISOR_CACHE:-$HOME/.cache/visor}/guest-venus"

LLVM_MINGW_VER="20261202"
WINKIT_VER="10.0.28000.3231"
MESA_REPO="https://github.com/utmapp/mesa.git"
MESA_COMMIT="68b837cda82b83e4778f60dc40b471b0545ea9c3" # neptune branch, matches viogpu3d v0.6 driverInfo
PATCHES=(mesa-venus-win32-gdi-present-modes.patch)

mkdir -p "$cache" "$out"
tc="$cache/llvm-mingw-${LLVM_MINGW_VER}-ucrt-macos-universal"
if [ ! -x "$tc/bin/aarch64-w64-mingw32-clang" ]; then
  echo "==> Fetching llvm-mingw ${LLVM_MINGW_VER}"
  curl -fsSL -o "$cache/llvm-mingw.tar.xz" \
    "https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VER}/llvm-mingw-${LLVM_MINGW_VER}-ucrt-macos-universal.tar.xz"
  tar -C "$cache" -xf "$cache/llvm-mingw.tar.xz"
  rm -f "$cache/llvm-mingw.tar.xz"
fi

ddk="$cache/ddk-${WINKIT_VER}"
if [ ! -f "$ddk/d3d10umddi.h" ]; then
  echo "==> Fetching WDK/SDK headers ${WINKIT_VER}"
  tmp="$cache/winkit-tmp"
  rm -rf "$tmp" && mkdir -p "$tmp" "$ddk"
  curl -fsSL -o "$tmp/wdk.nupkg" "https://api.nuget.org/v3-flatcontainer/microsoft.windows.wdk.arm64/${WINKIT_VER}/microsoft.windows.wdk.arm64.${WINKIT_VER}.nupkg"
  curl -fsSL -o "$tmp/sdk.nupkg" "https://api.nuget.org/v3-flatcontainer/microsoft.windows.sdk.cpp/${WINKIT_VER}/microsoft.windows.sdk.cpp.${WINKIT_VER}.nupkg"
  (cd "$tmp" && unzip -q -o wdk.nupkg 'c/Include/*/um/d3d10umddi.h' 'c/Include/*/um/d3dumddi.h' \
      'c/Include/*/um/d3d1*TokenizedProgramFormat.hpp' 'c/Include/*/shared/d3dkmddi.h' \
    && unzip -q -o sdk.nupkg 'c/Include/*/um/dxgiddi.h' 'c/Include/*/um/dxmini.h' \
      'c/Include/*/shared/d3dkmdt.h' 'c/Include/*/shared/d3dkmthk.h' 'c/Include/*/shared/d3dukmdt.h')
  find "$tmp/c/Include" \( -name '*.h' -o -name '*.hpp' \) -exec cp {} "$ddk/" \;
  rm -rf "$tmp"
fi

src="$cache/mesa-${MESA_COMMIT:0:12}"
if [ ! -d "$src/.git" ]; then
  echo "==> Fetching utmapp/mesa ${MESA_COMMIT:0:12}"
  git init -q "$src"
  git -C "$src" remote add origin "$MESA_REPO"
  git -C "$src" fetch -q --depth 1 origin "$MESA_COMMIT"
fi
git -C "$src" checkout -q -f "$MESA_COMMIT"
git -C "$src" clean -qfdx -e subprojects/packagecache
for p in "${PATCHES[@]}"; do
  echo "==> Applying $p"
  git -C "$src" apply "$root/patches/$p"
done

venv="$cache/venv"
if [ ! -x "$venv/bin/meson" ]; then
  python3 -m venv "$venv"
  "$venv/bin/pip" -q install mako pyyaml packaging meson
fi

cross="$cache/cross-aarch64-w64-mingw32.txt"
cat > "$cross" <<EOF
[binaries]
c = '$tc/bin/aarch64-w64-mingw32-clang'
cpp = '$tc/bin/aarch64-w64-mingw32-clang++'
ar = '$tc/bin/llvm-ar'
strip = '$tc/bin/llvm-strip'
windres = '$tc/bin/aarch64-w64-mingw32-windres'
pkg-config = 'false'
[host_machine]
system = 'windows'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
EOF

bld="$cache/build-arm64"
rm -rf "$bld"
PATH="$venv/bin:$PATH" meson setup "$bld" "$src" --cross-file "$cross" --buildtype=release \
  -Dc_args="-I$ddk" -Dcpp_args="-I$ddk" \
  -Dvulkan-drivers=virtio -Dgallium-drivers= -Dplatforms=windows -Dllvm=disabled \
  -Dshared-glapi=disabled -Dopengl=false -Dgles1=disabled -Dgles2=disabled -Degl=disabled \
  -Dzlib=disabled -Dzstd=disabled -Dexpat=disabled -Dvalgrind=disabled -Dlibunwind=disabled \
  -Dbuild-tests=false -Dmicrosoft-clc=disabled -Dspirv-to-dxil=false >/dev/null
PATH="$venv/bin:$PATH" ninja -C "$bld" src/virtio/vulkan/vulkan_virtio.dll

cp "$bld/src/virtio/vulkan/vulkan_virtio.dll" "$out/vulkan_virtio.dll"
cat > "$out/virtio_icd.json" <<'EOF'
{
  "file_format_version": "1.0.1",
  "ICD": {
    "library_path": ".\\vulkan_virtio.dll",
    "api_version": "1.4.335"
  }
}
EOF
echo "==> Built $out/vulkan_virtio.dll (Windows ARM64) + virtio_icd.json"
