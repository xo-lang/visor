#!/bin/sh
# Builds lean arm64 macOS dylibs for VirtIO-GPU 3D (VirGL + Venus Vulkan on Metal + Neptune D3D11/D3D12/DXGI on Metal):
#   work/virgl/lib/libEGL.dylib
#   work/virgl/lib/libGLESv2.dylib
#   work/virgl/lib/libvulkan_kosmickrisp.dylib
#   work/virgl/lib/libMoltenVK.dylib
#   work/virgl/lib/libdxmt-native.dylib
#   work/virgl/lib/libvkd3d-proton-d3d12.dylib
#   work/virgl/lib/libvkd3d-proton-d3d12core.dylib
#   work/virgl/lib/libepoxy.0.dylib
#   work/virgl/lib/libvirglrenderer.1.dylib
#
# All outputs stay inside gitignored work/virgl/ and are bundled into
# Visor.app/Contents/Frameworks/ by scripts/package-app.sh.
#
# Prerequisites: Full Xcode (for Metal shader compiler), cmake (for cached LLVM 15 static libs),
# Homebrew llvm/libclc/spirv-llvm-translator (build-only for KosmicKrisp; zero runtime deps),
# meson, ninja, python3, curl, git, lipo.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
deps="$root/work/virgl-deps"
out="$root/work/virgl"
export MACOSX_DEPLOYMENT_TARGET=15.0

ANGLE_TAG="chromium-7151_rev1"
ANGLE_URL="https://github.com/kivy/angle-builder/releases/download/${ANGLE_TAG}/angle-macos-arm64.tar.gz"
MOLTENVK_TAG="v1.4.2"
MOLTENVK_URL="https://github.com/KhronosGroup/MoltenVK/releases/download/${MOLTENVK_TAG}/MoltenVK-macos.tar"
MESA_COMMIT="42359bac12dca0c168bf8f579b3c0ba8dc3413f7"
MESA_REPO="https://gitlab.freedesktop.org/mesa/mesa.git"
EPOXY_TAG="1.5.10"
LLVM15_VER="15.0.7"
LLVM15_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM15_VER}/llvm-project-${LLVM15_VER}.src.tar.xz"
DXMT_REPO="https://github.com/utmapp/dxmt.git"
DXMT_COMMIT="1fe2e752c98207518a99c9322482f63ebb9f0232"
DIRECTX_NATIVE_REPO="https://github.com/osy/directx-native.git"
DIRECTX_NATIVE_COMMIT="942bd55dc51c06ec6b905bbf64ebab8e913aed43"
VKD3D_REPO="https://github.com/osy/vkd3d-proton.git"
VKD3D_COMMIT="a8b7cd423d85ff2759a395fd12aae9f0bf123dcc"
MINGW_WIDL_REPO="https://github.com/mingw-w64/mingw-w64.git"
MINGW_WIDL_COMMIT="6bbf64ca2c67b4571e8bd46024f6cdfe2f9c4875"
VIRGL_REPO="https://github.com/utmapp/virglrenderer.git"
VIRGL_COMMIT="dd0652b13e589c4c124ea79123a3adcd85173f4f"

for tool in clang meson ninja python3 curl git lipo install_name_tool otool; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: required tool '$tool' not found on PATH" >&2
    exit 1
  fi
done

mkdir -p "$deps" "$out/lib" "$out/include"

# 1. Fetch prebuilt arm64 macOS ANGLE (Metal backend, zero third-party deps).
if [ ! -f "$deps/angle/libEGL.dylib" ] || [ ! -f "$deps/angle/libGLESv2.dylib" ]; then
  echo "==> Downloading ANGLE (${ANGLE_TAG}, macos-arm64)..."
  mkdir -p "$deps/angle"
  curl -fL -o "$deps/angle-macos-arm64.tar.gz" "$ANGLE_URL"
  tar -xzf "$deps/angle-macos-arm64.tar.gz" -C "$deps/angle"
fi

# 1b. Fetch prebuilt Khronos MoltenVK (Vulkan-on-Metal ICD, zero third-party deps) and thin to arm64.
if [ ! -f "$deps/moltenvk/libMoltenVK.dylib" ]; then
  echo "==> Downloading MoltenVK (${MOLTENVK_TAG}, macos)..."
  mkdir -p "$deps/moltenvk"
  if [ ! -f "$deps/MoltenVK-macos.tar" ]; then
    curl -fL -o "$deps/MoltenVK-macos.tar" "$MOLTENVK_URL"
  fi
  tar -xf "$deps/MoltenVK-macos.tar" -C "$deps/moltenvk" MoltenVK/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib
  lipo -thin arm64 \
    "$deps/moltenvk/MoltenVK/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib" \
    -output "$deps/moltenvk/libMoltenVK.dylib"
fi

# 2. Create local Python venv with PyYAML for virglrenderer's code generator.
if [ ! -x "$deps/.venv/bin/python3" ]; then
  echo "==> Creating Python venv for virglrenderer..."
  python3 -m venv "$deps/.venv"
fi
if ! "$deps/.venv/bin/python3" -c "import yaml" >/dev/null 2>&1; then
  echo "==> Installing pyyaml into local venv..."
  "$deps/.venv/bin/pip" install --quiet pyyaml
fi

# 3. Prepare pkg-config metadata for ANGLE's EGL so libepoxy builds with -Degl=yes.
mkdir -p "$deps/pkgconfig"
cat > "$deps/pkgconfig/egl.pc" <<EOF
prefix=$deps/angle
includedir=\${prefix}/include
libdir=\${prefix}

Name: egl
Description: ANGLE EGL (Metal)
Version: 1.5
Cflags: -I\${includedir}
Libs: -L\${libdir} -lEGL
EOF

cat > "$deps/pkgconfig/glesv2.pc" <<EOF
prefix=$deps/angle
includedir=\${prefix}/include
libdir=\${prefix}

Name: glesv2
Description: ANGLE GLESv2 (Metal)
Version: 3.0
Cflags: -I\${includedir}
Libs: -L\${libdir} -lGLESv2
EOF

# 4. Clone & patch libepoxy so macOS loads ANGLE @rpath/libEGL.dylib and @rpath/libGLESv2.dylib.
if [ ! -d "$deps/libepoxy/.git" ]; then
  echo "==> Cloning libepoxy ${EPOXY_TAG}..."
  git clone --depth 1 --branch "$EPOXY_TAG" https://github.com/anholt/libepoxy.git "$deps/libepoxy"
fi
git -C "$deps/libepoxy" checkout -- src/dispatch_common.h src/dispatch_common.c
git -C "$deps/libepoxy" apply "$root/patches/libepoxy-macos-angle.patch"
echo "applied patches/libepoxy-macos-angle.patch"

echo "==> Building libepoxy ${EPOXY_TAG} (EGL + GLES on macOS)..."
rm -rf "$deps/build-epoxy"
PKG_CONFIG_PATH="$deps/pkgconfig" \
  meson setup "$deps/build-epoxy" "$deps/libepoxy" \
    --prefix="$out" \
    --buildtype=release \
    -Degl=yes \
    -Dglx=no \
    -Dx11=false \
    -Dtests=false \
    -Ddocs=false \
    -Dc_args="-mmacosx-version-min=15.0 -I$deps/angle/include" \
    -Dc_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path"
ninja -C "$deps/build-epoxy"
ninja -C "$deps/build-epoxy" install

# 4b. Build cached LLVM 15 static libs + utmapp/dxmt (libdxmt-native.dylib for Neptune D3D11/DXGI on Metal).
if [ ! -f "$deps/llvm15-install/lib/libLLVMCore.a" ]; then
  if ! command -v cmake >/dev/null 2>&1; then
    echo "error: required tool 'cmake' not found on PATH (needed to build cached LLVM ${LLVM15_VER})" >&2
    exit 1
  fi
  if [ ! -f "$deps/llvm-project-${LLVM15_VER}.src.tar.xz" ]; then
    echo "==> Downloading LLVM ${LLVM15_VER} source..."
    curl -fL -o "$deps/llvm-project-${LLVM15_VER}.src.tar.xz" "$LLVM15_URL"
  fi
  if [ ! -d "$deps/llvm-project-${LLVM15_VER}.src/llvm" ]; then
    echo "==> Extracting LLVM ${LLVM15_VER}..."
    tar -xf "$deps/llvm-project-${LLVM15_VER}.src.tar.xz" -C "$deps"
  fi
  echo "==> Building cached LLVM ${LLVM15_VER} static libraries (host-agnostic IR only)..."
  rm -rf "$deps/build-llvm15"
  cmake -S "$deps/llvm-project-${LLVM15_VER}.src/llvm" -B "$deps/build-llvm15" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$deps/llvm15-install" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DLLVM_TARGETS_TO_BUILD= \
    -DLLVM_ENABLE_PROJECTS= \
    -DLLVM_INCLUDE_TOOLS=OFF \
    -DLLVM_BUILD_TOOLS=OFF \
    -DLLVM_ENABLE_TERMINFO=OFF \
    -DLLVM_ENABLE_ZLIB=OFF \
    -DLLVM_ENABLE_ZSTD=OFF \
    -DLLVM_ENABLE_LIBXML2=OFF
  cmake --build "$deps/build-llvm15"
  cmake --install "$deps/build-llvm15"
fi

if [ ! -d "$deps/dxmt/.git" ]; then
  echo "==> Cloning dxmt (${DXMT_COMMIT})..."
  git clone --filter=blob:none "$DXMT_REPO" "$deps/dxmt"
fi
if [ "$(git -C "$deps/dxmt" rev-parse HEAD)" != "$DXMT_COMMIT" ]; then
  git -C "$deps/dxmt" fetch --depth 1 origin "$DXMT_COMMIT" || true
  git -C "$deps/dxmt" checkout "$DXMT_COMMIT"
fi

if [ ! -f "$deps/dxmt-stage/lib/libdxmt-native.dylib" ] || [ "${VISOR_REBUILD_DXMT:-0}" = "1" ]; then
  git -C "$deps/dxmt" checkout -- \
    src/d3d11/d3d11_inspection.cpp \
    src/d3d11/d3d11_texture_device.cpp \
    src/d3d11/d3d11_texture_shared_native.cpp \
    src/d3d11/d3d11_context_imm.cpp \
    src/d3d11/d3d11_buffer.cpp \
    src/d3d11/d3d11_texture_linear.cpp \
    src/dxmt/dxmt_context.hpp \
    src/dxmt/dxmt_command_queue.hpp \
    src/dxmt/dxmt_command_queue.cpp
  # Avoid deferred GPU zero-clear and async Flush() races across peer contexts on native SHM shared textures
  # (fixes disappearing WinUI 3 / Direct2D text in Windows 11 File Explorer & Start Menu),
  # and advertise D3D11_SHARED_RESOURCE_TIER_3 (matching upstream 3Shain/dxmt 7ef898c2 & faa73e4a).
  git -C "$deps/dxmt" apply "$root/patches/dxmt-macos-shared-tex-init.patch"
  echo "applied patches/dxmt-macos-shared-tex-init.patch"
  # Neptune cannot carry pInitialData, so guests create IMMUTABLE resources empty and fill them
  # with UpdateSubresource; keep hazard tracking on those (fixes blank text/fills in UAC and
  # other DComp UIs when the 1x1 white swatch copy raced its upload).
  git -C "$deps/dxmt" apply "$root/patches/dxmt-macos-immutable-upload-tracking.patch"
  echo "applied patches/dxmt-macos-immutable-upload-tracking.patch"
  DXMT_DEV_DIR="${DEVELOPER_DIR:-}"
  if ! xcrun -sdk macosx -f metal >/dev/null 2>&1; then
    if [ -d "/Applications/Xcode.app/Contents/Developer" ] && \
       DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" xcrun -sdk macosx -f metal >/dev/null 2>&1; then
      DXMT_DEV_DIR="/Applications/Xcode.app/Contents/Developer"
    else
      echo "error: Metal shader compiler ('xcrun -sdk macosx -f metal') requires full Xcode" >&2
      exit 1
    fi
  fi
  echo "==> Building libdxmt-native.dylib (Neptune D3D11/DXGI on Metal)..."
  rm -rf "$deps/build-dxmt" "$deps/dxmt-stage"
  if [ -n "$DXMT_DEV_DIR" ]; then
    export DEVELOPER_DIR="$DXMT_DEV_DIR"
  fi
  PATH="$deps/.venv/bin:$PATH" \
    meson setup "$deps/build-dxmt" "$deps/dxmt" \
      --prefix="$deps/dxmt-stage" \
      --buildtype=release \
      -Dnative_llvm_path="$deps/llvm15-install" \
      -Denable_tests=false \
      -Dc_args="-mmacosx-version-min=15.0" \
      -Dcpp_args="-mmacosx-version-min=15.0" \
      -Dobjc_args="-mmacosx-version-min=15.0" \
      -Dobjcpp_args="-mmacosx-version-min=15.0" \
      -Dc_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names" \
      -Dcpp_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names"
  ninja -C "$deps/build-dxmt"
  ninja -C "$deps/build-dxmt" install
  unset DEVELOPER_DIR DXMT_DEV_DIR
fi

# 4c. Build Mesa KosmicKrisp (native Vulkan 1.4 on Metal 4 ICD, macOS 26+, supports nullDescriptor + GS + XFB for Zink OpenGL 4.x).
if [ ! -d "$deps/mesa/.git" ]; then
  echo "==> Cloning Mesa (${MESA_COMMIT}) for KosmicKrisp..."
  git clone --filter=blob:none "$MESA_REPO" "$deps/mesa"
fi
if [ "$(git -C "$deps/mesa" rev-parse HEAD)" != "$MESA_COMMIT" ]; then
  git -C "$deps/mesa" fetch --depth 1 origin "$MESA_COMMIT" || true
  git -C "$deps/mesa" checkout "$MESA_COMMIT"
fi
if [ ! -f "$deps/build-kosmickrisp/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib" ] || [ "${VISOR_REBUILD_KOSMICKRISP:-0}" = "1" ]; then
  if [ ! -x "/opt/homebrew/opt/llvm/bin/llvm-config" ]; then
    echo "error: Homebrew llvm/libclc/spirv-llvm-translator required to build KosmicKrisp (brew install llvm libclc spirv-llvm-translator)" >&2
    exit 1
  fi
  "$deps/.venv/bin/pip" install --quiet mako packaging pyyaml
  git -C "$deps/mesa" checkout -- .
  # Omit optional SPIRV-Tools debug disassembler from libvtn so libvulkan_kosmickrisp.dylib has zero Homebrew runtime deps,
  # and keep linear/DRM_FORMAT_MODIFIER textures as MTLTextureType2D even when VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT is set
  # (Metal strictly forbids MTLTextureType2DArray for linear buffer-backed textures; 2DArray views of linear 2D textures still work).
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-macos.patch"
  echo "applied patches/mesa-kosmickrisp-macos.patch"
  # Apply upstream Mesa MR !44928 (kk: Implement VK_EXT_transform_feedback) on top of Mesa main's geometryShader support
  # so guest Zink over Venus reaches full desktop OpenGL 4.x (instead of stopping at OpenGL 2.1).
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-xfb-mr44928.patch"
  echo "applied patches/mesa-kosmickrisp-xfb-mr44928.patch"
  # Implement VK_EXT_primitives_generated_query on top of libpoly/libkk so Zink OpenGL 4.6
  # GL_PRIMITIVES_GENERATED queries (VS, tessellation, GS, indirect, restart, discard) work.
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-primgen-query.patch"
  echo "applied patches/mesa-kosmickrisp-primgen-query.patch"
  # Implement storageTexelBufferOffsetSingleTexelAlignment + uniformTexelBufferOffsetSingleTexelAlignment
  # on Metal's 16-byte texture buffer alignment via view offset rounding + NIR coord shift (required by vkd3d-proton D3D12).
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-single-texel-align.patch"
  echo "applied patches/mesa-kosmickrisp-single-texel-align.patch"
  # Implement VK_EXT_fragment_shader_interlock (ROVs via Metal Raster Order Groups)
  # and 256-byte linear 2D texture row pitch alignment (for D3D12 ROW_MAJOR textures).
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-interlock-and-linear-pitch.patch"
  echo "applied patches/mesa-kosmickrisp-interlock-and-linear-pitch.patch"
  # Drain in-flight Metal commits in vkGetQueryPoolResults(..., VK_QUERY_RESULT_WAIT_BIT) for occlusion queries
  # so Apple Silicon MTL4RenderCommandEncoder visibility results are CPU-coherent before readback.
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-oq-cpu-coherency.patch"
  echo "applied patches/mesa-kosmickrisp-oq-cpu-coherency.patch"
  # Use Apple Silicon hardware SFU fast::pow/rsqrt/sqrt and isfinite-guarded fast::sin/cos even under
  # OpExecutionMode SignedZeroInfNanPreserve (emitted on every vkd3d-proton DXBC/D3D12 shader), avoiding
  # Metal's slow software precise:: implementations (~7.4x faster transcendentals, 0 Vulkan CTS regressions).
  git -C "$deps/mesa" apply "$root/patches/mesa-kosmickrisp-fast-transcendentals.patch"
  echo "applied patches/mesa-kosmickrisp-fast-transcendentals.patch"
  echo "==> Building libvulkan_kosmickrisp.dylib (Mesa ${MESA_COMMIT} Vulkan 1.4 on Metal 4)..."
  rm -rf "$deps/build-kosmickrisp"
  PATH="/opt/homebrew/opt/llvm/bin:$deps/.venv/bin:$PATH" \
  PKG_CONFIG_PATH="/opt/homebrew/opt/spirv-llvm-translator/lib/pkgconfig:/opt/homebrew/opt/libclc/share/pkgconfig:/opt/homebrew/lib/pkgconfig:${PKG_CONFIG_PATH:-}" \
  CMAKE_PREFIX_PATH="/opt/homebrew/opt/llvm" \
    meson setup "$deps/build-kosmickrisp" "$deps/mesa" \
      --buildtype=release \
      -Dplatforms=macos \
      -Dvulkan-drivers=kosmickrisp \
      -Dgallium-drivers= \
      -Dopengl=false \
      -Dglx=disabled \
      -Degl=disabled \
      -Dgles1=disabled \
      -Dgles2=disabled \
      -Dllvm=enabled \
      -Dshared-llvm=enabled \
      -Dzstd=disabled \
      -Dxmlconfig=disabled \
      -Dc_args="-mmacosx-version-min=15.0" \
      -Dcpp_args="-mmacosx-version-min=15.0" \
      -Dobjc_args="-mmacosx-version-min=15.0" \
      -Dobjcpp_args="-mmacosx-version-min=15.0" \
      -Dc_link_args="-mmacosx-version-min=15.0 -L/opt/homebrew/lib -Wl,-headerpad_max_install_names" \
      -Dcpp_link_args="-mmacosx-version-min=15.0 -L/opt/homebrew/lib -Wl,-headerpad_max_install_names"
  PATH="/opt/homebrew/opt/llvm/bin:$deps/.venv/bin:$PATH" \
    ninja -C "$deps/build-kosmickrisp" src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib
fi

# 4d. Build standalone widl + native arm64 vkd3d-proton (D3D12 -> KosmicKrisp Vulkan 1.4 on Metal 4).
if [ ! -x "$deps/widl-bin/bin/widl" ] && ! command -v widl >/dev/null 2>&1; then
  if [ ! -d "$deps/mingw-w64-widl/.git" ]; then
    echo "==> Sparse-cloning mingw-w64 widl (${MINGW_WIDL_COMMIT})..."
    git clone --depth 1 --filter=blob:none --sparse "$MINGW_WIDL_REPO" "$deps/mingw-w64-widl"
    git -C "$deps/mingw-w64-widl" sparse-checkout set mingw-w64-tools/widl
  fi
  echo "==> Building standalone widl..."
  rm -rf "$deps/build-widl" "$deps/widl-bin"
  mkdir -p "$deps/build-widl" "$deps/widl-bin"
  (
    cd "$deps/build-widl"
    "$deps/mingw-w64-widl/mingw-w64-tools/widl/configure" \
      --target=x86_64-w64-mingw32 --program-prefix="" --prefix="$deps/widl-bin" >/dev/null
    make -j"$(sysctl -n hw.ncpu)" >/dev/null
    make install >/dev/null
  )
fi

if [ ! -d "$deps/vkd3d-proton/.git" ]; then
  echo "==> Cloning vkd3d-proton (${VKD3D_COMMIT})..."
  git clone --branch neptune "$VKD3D_REPO" "$deps/vkd3d-proton"
  git -C "$deps/vkd3d-proton" checkout "$VKD3D_COMMIT"
  git -C "$deps/vkd3d-proton" submodule update --init --recursive --depth 1
fi
if [ ! -d "$deps/vkd3d-proton/subprojects/directx-native/include" ]; then
  if [ -d "$deps/virglrenderer-venus/subprojects/directx-native/include" ]; then
    cp -R "$deps/virglrenderer-venus/subprojects/directx-native" "$deps/vkd3d-proton/subprojects/directx-native"
  else
    git clone --filter=blob:none "$DIRECTX_NATIVE_REPO" "$deps/vkd3d-proton/subprojects/directx-native"
    git -C "$deps/vkd3d-proton/subprojects/directx-native" checkout "$DIRECTX_NATIVE_COMMIT"
  fi
fi
if [ ! -f "$deps/build-vkd3d/libs/d3d12/libvkd3d-proton-d3d12.dylib" ] || [ ! -f "$deps/build-vkd3d/libs/d3d12core/libvkd3d-proton-d3d12core.dylib" ] || [ "${VISOR_REBUILD_VKD3D:-0}" = "1" ]; then
  git -C "$deps/vkd3d-proton" checkout -- .
  git -C "$deps/vkd3d-proton" apply "$root/patches/vkd3d-proton-macos-neptune.patch"
  echo "applied patches/vkd3d-proton-macos-neptune.patch"
  echo "==> Building libvkd3d-proton-d3d12.dylib + libvkd3d-proton-d3d12core.dylib (native arm64 D3D12)..."
  rm -rf "$deps/build-vkd3d"
  PATH="$deps/widl-bin/bin:$PATH" \
    meson setup "$deps/build-vkd3d" "$deps/vkd3d-proton" \
      --prefix="$deps/vkd3d-stage" \
      --buildtype=release \
      -Denable_tests=false \
      -Denable_extras=false \
      -Dc_args="-mmacosx-version-min=15.0" \
      -Dcpp_args="-mmacosx-version-min=15.0" \
      -Dc_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path" \
      -Dcpp_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path"
  PATH="$deps/widl-bin/bin:$PATH" ninja -C "$deps/build-vkd3d"
  PATH="$deps/widl-bin/bin:$PATH" ninja -C "$deps/build-vkd3d" install
fi

# 5. Clone & build macOS-enabled virglrenderer (VirGL on ANGLE Metal + in-process Venus on KosmicKrisp/MoltenVK + Neptune on DXMT).
VIRGL_DIR="$deps/virglrenderer-venus"
if [ ! -d "$VIRGL_DIR/.git" ]; then
  echo "==> Cloning virglrenderer (${VIRGL_COMMIT})..."
  git clone --filter=blob:none "$VIRGL_REPO" "$VIRGL_DIR"
  git -C "$VIRGL_DIR" checkout "$VIRGL_COMMIT"
fi
if [ ! -d "$VIRGL_DIR/subprojects/directx-native/.git" ] && [ ! -d "$VIRGL_DIR/subprojects/directx-native/include" ]; then
  echo "==> Cloning directx-native (${DIRECTX_NATIVE_COMMIT})..."
  git clone --filter=blob:none "$DIRECTX_NATIVE_REPO" "$VIRGL_DIR/subprojects/directx-native"
  git -C "$VIRGL_DIR/subprojects/directx-native" checkout "$DIRECTX_NATIVE_COMMIT"
fi

# Reset any previously patched files so rerunning this script is always clean and idempotent.
git -C "$VIRGL_DIR" checkout -- server/render_state.c src/vrend/vrend_renderer.c src/vrend/vrend_renderer.h src/vrend/vrend_shader.c src/vrend/vrend_shader.h src/vrend/vrend_formats.c src/venus/vkr_library.c src/venus/vkr_device_memory.c src/venus/vkr_device.c src/neptune/npt_library_names.h src/neptune/npt_library.h src/neptune/npt_library.c src/neptune/npt_event.h src/neptune/npt_event.c

# Patch virglrenderer so:
#  (a) ANGLE Metal GLES 3.0 does not hit desktop-GL-only assumptions from utmapp/virglrenderer commit 83e9c58:
#      - keep texture_multisample gated on ES 3.1 (ES 3.0 lacks sampler2DMS / #version 310 es; Mesa uses
#        fake_sw_msaa via max_samples=1 to expose OpenGL 3.0 / ES 3.0 cleanly)
#      - only rewrite GL_EXT_shader_texture_lod -> GL_ARB_shader_texture_lod on desktop GL, never GLES
#      - keep host_feature_check_version=23 on ANGLE (downgrading to 4 caused Mesa to assume 64 KiB UBOs
#        on ANGLE's 16 KiB limit, ignore supported_multisample_formats, and black out KDE Plasma 6 / Qt6)
#      - report max_uniform_blocks = max + 1 (13 on ANGLE) so Mesa unlocks OpenGL ES 3.0 / OpenGL 3.x
#        (Mesa subtracts 1 for its default uniform block and needs >= 12 user UBOs)
#      - disable caps->v1.bset.timer_query on ANGLE Metal: ANGLE advertises GL_EXT_disjoint_timer_query
#        but GL_QUERY_RESULT_AVAILABLE never signals on offscreen pbuffer contexts, deadlocking KWin 6
#      - call glFlush() before re-checking pending queries in vrend_get_one_query_result so ANGLE Metal
#        commits the command buffer for occlusion and other queries
#  (b) Venus vkr_device_memory.c handles MoltenVK / Apple Silicon unified memory for WSI swapchain
#      exports (promote DEVICE_LOCAL-only memType 0 -> host-importable memType 1 for SHM import, and
#      support SHM-backed resource import/query under emulated dma_buf)
#  (c) Venus vkr_library.c prefers bundled @rpath/libvulkan_kosmickrisp.dylib on macOS 26+ (Metal 4,
#      supports nullDescriptor for Zink OpenGL 4.6), falling back to @rpath/libMoltenVK.dylib, and
#      resolves vk_icdGetInstanceProcAddr when vkGetInstanceProcAddr is absent.
#  (d) server/render_state.c lazily initializes Venus and Neptune independently in thread-worker mode
#      so opening a Venus context while Neptune is active (or vice versa, e.g. Vulkan apps on Windows 11
#      with Neptune DWM) does not walk an uninitialized NULL contexts list (SIGSEGV at -0x1068).
git -C "$VIRGL_DIR" apply "$root/patches/virglrenderer-macos-venus-angle.patch"
echo "applied patches/virglrenderer-macos-venus-angle.patch"

echo "==> Building virglrenderer (VirGL + Venus + Neptune in-process thread server + external EGL/Metal)..."
rm -rf "$deps/build-virgl"
PATH="$deps/.venv/bin:$PATH" \
PKG_CONFIG_PATH="$out/lib/pkgconfig:$deps/pkgconfig" \
  meson setup "$deps/build-virgl" "$VIRGL_DIR" \
    --prefix="$out" \
    --buildtype=release \
    -Dplatforms=egl \
    -Dvenus=true \
    -Dneptune=true \
    -Dvulkan-dload=true \
    -Drender-server-mode=thread \
    -Drender-server-worker=thread \
    -Dtests=false \
    -Dvalgrind=false \
    -Dcheck-gl-errors=false \
    -Dc_args="-mmacosx-version-min=15.0 -I$deps/angle/include" \
    -Dcpp_args="-mmacosx-version-min=15.0" \
    -Dc_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path"
ninja -C "$deps/build-virgl"
ninja -C "$deps/build-virgl" install

# 6. Copy ANGLE + KosmicKrisp + MoltenVK + DXMT + vkd3d-proton dylibs and headers into work/virgl/.
cp -f "$deps/angle/libEGL.dylib" "$out/lib/libEGL.dylib"
cp -f "$deps/angle/libGLESv2.dylib" "$out/lib/libGLESv2.dylib"
cp -f "$deps/build-kosmickrisp/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib" "$out/lib/libvulkan_kosmickrisp.dylib"
cp -f "$deps/moltenvk/libMoltenVK.dylib" "$out/lib/libMoltenVK.dylib"
cp -f "$deps/dxmt-stage/lib/libdxmt-native.dylib" "$out/lib/libdxmt-native.dylib"
cp -f "$deps/build-vkd3d/libs/d3d12/libvkd3d-proton-d3d12.dylib" "$out/lib/libvkd3d-proton-d3d12.dylib"
cp -f "$deps/build-vkd3d/libs/d3d12core/libvkd3d-proton-d3d12core.dylib" "$out/lib/libvkd3d-proton-d3d12core.dylib"
cp -R "$deps/angle/include/EGL" "$out/include/"
cp -R "$deps/angle/include/GLES2" "$out/include/"
cp -R "$deps/angle/include/GLES3" "$out/include/"
cp -R "$deps/angle/include/KHR" "$out/include/"

# 7. Normalize install names & rpaths so all 9 dylibs are relocatable (@rpath + @loader_path).
echo "==> Normalizing Mach-O install names..."
chmod u+w "$out/lib/libEGL.dylib" "$out/lib/libGLESv2.dylib" \
          "$out/lib/libvulkan_kosmickrisp.dylib" "$out/lib/libMoltenVK.dylib" \
          "$out/lib/libdxmt-native.dylib" \
          "$out/lib/libvkd3d-proton-d3d12.dylib" "$out/lib/libvkd3d-proton-d3d12core.dylib" \
          "$out/lib/libepoxy.0.dylib" "$out/lib/libvirglrenderer.1.dylib"

# Prebuilt ANGLE dylibs have tight Mach-O header pads; keep their short IDs (they are dlopen'd).
install_name_tool -id "libEGL.dylib" "$out/lib/libEGL.dylib"
install_name_tool -id "libGLESv2.dylib" "$out/lib/libGLESv2.dylib"
install_name_tool -id "@rpath/libvulkan_kosmickrisp.dylib" "$out/lib/libvulkan_kosmickrisp.dylib"
install_name_tool -id "@rpath/libMoltenVK.dylib" "$out/lib/libMoltenVK.dylib"
install_name_tool -id "@rpath/libdxmt-native.dylib" "$out/lib/libdxmt-native.dylib"
install_name_tool -id "@rpath/libvkd3d-proton-d3d12.dylib" "$out/lib/libvkd3d-proton-d3d12.dylib"
install_name_tool -id "@rpath/libvkd3d-proton-d3d12core.dylib" "$out/lib/libvkd3d-proton-d3d12core.dylib"
install_name_tool -id "@rpath/libepoxy.0.dylib" "$out/lib/libepoxy.0.dylib"
install_name_tool -id "@rpath/libvirglrenderer.1.dylib" "$out/lib/libvirglrenderer.1.dylib"

# Rewrite any non-@rpath references between our built libraries.
for lib in libvulkan_kosmickrisp.dylib libdxmt-native.dylib libvkd3d-proton-d3d12.dylib libvkd3d-proton-d3d12core.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  path="$out/lib/$lib"
  for dep in $(otool -L "$path" | tail -n +2 | awk '{print $1}'); do
    case "$dep" in
      *libEGL.dylib)
        [ "$dep" != "@rpath/libEGL.dylib" ] && install_name_tool -change "$dep" "@rpath/libEGL.dylib" "$path"
        ;;
      *libGLESv2.dylib)
        [ "$dep" != "@rpath/libGLESv2.dylib" ] && install_name_tool -change "$dep" "@rpath/libGLESv2.dylib" "$path"
        ;;
      *libepoxy*.dylib)
        [ "$dep" != "@rpath/libepoxy.0.dylib" ] && install_name_tool -change "$dep" "@rpath/libepoxy.0.dylib" "$path"
        ;;
      *libvirglrenderer*.dylib)
        [ "$dep" != "@rpath/libvirglrenderer.1.dylib" ] && install_name_tool -change "$dep" "@rpath/libvirglrenderer.1.dylib" "$path"
        ;;
      *libvkd3d-proton-d3d12core*.dylib)
        [ "$dep" != "@rpath/libvkd3d-proton-d3d12core.dylib" ] && install_name_tool -change "$dep" "@rpath/libvkd3d-proton-d3d12core.dylib" "$path"
        ;;
    esac
  done
  if ! otool -l "$path" | grep -q "@loader_path"; then
    install_name_tool -add_rpath "@loader_path" "$path"
  fi
done

for lib in libEGL.dylib libGLESv2.dylib libvulkan_kosmickrisp.dylib libMoltenVK.dylib libdxmt-native.dylib libvkd3d-proton-d3d12.dylib libvkd3d-proton-d3d12core.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  codesign --force --sign - "$out/lib/$lib" >/dev/null 2>&1
done

# 8. Verify zero Homebrew or absolute workspace dependencies remain.
echo "==> Verifying dependencies:"
bad=0
for lib in libEGL.dylib libGLESv2.dylib libvulkan_kosmickrisp.dylib libMoltenVK.dylib libdxmt-native.dylib libvkd3d-proton-d3d12.dylib libvkd3d-proton-d3d12core.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  echo "  $lib ($(du -h "$out/lib/$lib" | awk '{print $1}')):"
  otool -L "$out/lib/$lib" | tail -n +2 | sed 's/^/    /'
  if otool -L "$out/lib/$lib" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|work/virgl' >/dev/null; then
    echo "error: forbidden absolute dependency in $lib" >&2
    bad=1
  fi
done
[ "$bad" -eq 0 ]

echo "OK: VirGL + Venus + Neptune (ANGLE + KosmicKrisp + MoltenVK + DXMT + vkd3d-proton) dylibs ready in $out/lib/"
