#!/bin/sh
# Builds lean arm64 macOS dylibs for VirtIO-GPU 3D (VirGL + Venus Vulkan on Metal + Neptune D3D11/DXGI on Metal):
#   work/virgl/lib/libEGL.dylib
#   work/virgl/lib/libGLESv2.dylib
#   work/virgl/lib/libvulkan_kosmickrisp.dylib
#   work/virgl/lib/libMoltenVK.dylib
#   work/virgl/lib/libdxmt-native.dylib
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
MESA_TAG="mesa-26.3.2"
MESA_REPO="https://gitlab.freedesktop.org/mesa/mesa.git"
EPOXY_TAG="1.5.10"
LLVM15_VER="15.0.7"
LLVM15_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM15_VER}/llvm-project-${LLVM15_VER}.src.tar.xz"
DXMT_REPO="https://github.com/utmapp/dxmt.git"
DXMT_COMMIT="1fe2e752c98207518a99c9322482f63ebb9f0232"
DIRECTX_NATIVE_REPO="https://github.com/osy/directx-native.git"
DIRECTX_NATIVE_COMMIT="942bd55dc51c06ec6b905bbf64ebab8e913aed43"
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

python3 - "$deps/libepoxy/src/dispatch_common.h" "$deps/libepoxy/src/dispatch_common.c" <<'PY'
import sys

# Patch dispatch_common.h so __APPLE__ honors ENABLE_EGL
h_path = sys.argv[1]
with open(h_path, "r") as f:
    h_src = f.read()
h_old = "#elif defined(__APPLE__)\n#define PLATFORM_HAS_EGL 0"
h_new = "#elif defined(__APPLE__)\n#define PLATFORM_HAS_EGL ENABLE_EGL"
if h_new in h_src:
    print("libepoxy dispatch_common.h already patched")
elif h_old in h_src:
    h_src = h_src.replace(h_old, h_new, 1)
    with open(h_path, "w") as f:
        f.write(h_src)
    print("patched libepoxy dispatch_common.h for macOS EGL")
else:
    sys.stderr.write("error: unexpected __APPLE__ block in libepoxy dispatch_common.h\n")
    sys.exit(1)

# Patch dispatch_common.c so __APPLE__ uses ANGLE @rpath dylibs
path = sys.argv[2]
with open(path, "r") as f:
    src = f.read()

old = '''#if defined(__APPLE__)
#define GLX_LIB "/opt/X11/lib/libGL.1.dylib"
#define OPENGL_LIB "/System/Library/Frameworks/OpenGL.framework/Versions/Current/OpenGL"
#define GLES1_LIB "libGLESv1_CM.so"
#define GLES2_LIB "libGLESv2.so"'''

new = '''#if defined(__APPLE__)
#define GLX_LIB "/opt/X11/lib/libGL.1.dylib"
#define OPENGL_LIB "/System/Library/Frameworks/OpenGL.framework/Versions/Current/OpenGL"
#define EGL_LIB "@rpath/libEGL.dylib"
#define GLES1_LIB "@rpath/libGLESv1_CM.dylib"
#define GLES2_LIB "@rpath/libGLESv2.dylib"'''

if new in src:
    print("libepoxy dispatch_common.c already patched for macOS ANGLE")
elif old in src:
    src = src.replace(old, new, 1)
    with open(path, "w") as f:
        f.write(src)
    print("patched libepoxy dispatch_common.c for macOS ANGLE")
else:
    sys.stderr.write("error: unexpected __APPLE__ block in libepoxy dispatch_common.c\n")
    sys.exit(1)
PY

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

# 4c. Build Mesa KosmicKrisp (native Vulkan 1.4 on Metal 4 ICD, macOS 26+, supports nullDescriptor for Zink).
if [ ! -d "$deps/mesa/.git" ]; then
  echo "==> Cloning Mesa (${MESA_TAG}) for KosmicKrisp..."
  git clone --depth 1 --branch "$MESA_TAG" "$MESA_REPO" "$deps/mesa"
fi
if [ ! -f "$deps/build-kosmickrisp/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib" ] || [ "${VISOR_REBUILD_KOSMICKRISP:-0}" = "1" ]; then
  if [ ! -x "/opt/homebrew/opt/llvm/bin/llvm-config" ]; then
    echo "error: Homebrew llvm/libclc/spirv-llvm-translator required to build KosmicKrisp (brew install llvm libclc spirv-llvm-translator)" >&2
    exit 1
  fi
  "$deps/.venv/bin/pip" install --quiet mako packaging pyyaml
  git -C "$deps/mesa" checkout -- src/compiler/spirv/meson.build src/kosmickrisp/vulkan/kk_image_layout.c
  # Omit optional SPIRV-Tools debug disassembler from libvtn so libvulkan_kosmickrisp.dylib has zero Homebrew runtime deps,
  # and keep linear/DRM_FORMAT_MODIFIER textures as MTLTextureType2D even when VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT is set
  # (Metal strictly forbids MTLTextureType2DArray for linear buffer-backed textures; 2DArray views of linear 2D textures still work).
  python3 - "$deps/mesa/src/compiler/spirv/meson.build" "$deps/mesa/src/kosmickrisp/vulkan/kk_image_layout.c" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace(
    "c_args : [c_msvc_compat_args, soong_compat_c_args, no_override_init_args],",
    "c_args : [c_msvc_compat_args, soong_compat_c_args, no_override_init_args, '-UHAVE_SPIRV_TOOLS'],",
    1,
)
s = s.replace("dependencies : [dep_spirv_tools, idep_nir, dep_valgrind],", "dependencies : [idep_nir, dep_valgrind],", 1)
s = s.replace("dependencies : [dep_spirv_tools, idep_nir, idep_mesautil],", "dependencies : [idep_nir, idep_mesautil],", 1)
open(p, "w").write(s)

lp = sys.argv[2]
ls = open(lp).read()
old_l = '''      /* We require input attachments to be arrays */
      if (array_layers > 1 ||
          (image->usage & VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT))'''
new_l = '''      /* We require input attachments to be arrays, except for linear images
       * where Metal strictly requires MTLTextureType2D. */
      if (image->tiling == VK_IMAGE_TILING_OPTIMAL &&
          (array_layers > 1 ||
           (image->usage & VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT)))'''
if old_l not in ls:
    sys.stderr.write("error: expected pattern not found in kk_image_layout.c\\n")
    sys.exit(1)
open(lp, "w").write(ls.replace(old_l, new_l, 1))
PY
  echo "==> Building libvulkan_kosmickrisp.dylib (Mesa ${MESA_TAG} Vulkan 1.4 on Metal 4)..."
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
git -C "$VIRGL_DIR" checkout -- src/vrend/vrend_renderer.c src/vrend/vrend_formats.c src/venus/vkr_library.c src/venus/vkr_device_memory.c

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
python3 - "$VIRGL_DIR/src/vrend/vrend_renderer.c" "$VIRGL_DIR/src/venus/vkr_library.c" "$VIRGL_DIR/src/venus/vkr_device_memory.c" <<'PY'
import sys

# Patch vrend_renderer.c for ANGLE Metal GLES 3.0 compatibility
r_path = sys.argv[1]
with open(r_path, "r") as f:
    r = f.read()

replacements = [
    (
        'FEAT(texture_multisample, 32, 30,  "GL_ARB_texture_multisample" ),',
        'FEAT(texture_multisample, 32, 31,  "GL_ARB_texture_multisample" ),',
        "texture_multisample ES 3.1 gate",
    ),
    (
        'const char *ext_check = strstr(src, "GL_EXT_shader_texture_lod");',
        'const char *ext_check = vrend_state.use_gles ? NULL : strstr(src, "GL_EXT_shader_texture_lod");',
        "GL_EXT_shader_texture_lod GLES guard",
    ),
    (
        '   if (gles_ver > 0 && angle_in_renderer)\n      caps->v2.host_feature_check_version = 4;',
        '   (void)angle_in_renderer;',
        "host_feature_check_version=23 on ANGLE",
    ),
    (
        '''      if (is_angle_local && max <= 12) {
         caps->v1.max_uniform_blocks = 14;  // ANGLE Metal internal limit
         virgl_debug("[VREND CAPS] ANGLE backend with UBO limit %d (ES spec minimum), "
                     "overriding to 14 for Mesa compatibility\\n", max);
      } else {
         caps->v1.max_uniform_blocks = max + 1;''',
        '''      if (is_angle_local) {
         caps->v1.max_uniform_blocks = max + 1;
      } else {
         caps->v1.max_uniform_blocks = max + 1;''',
        "ANGLE max_uniform_blocks=max+1 for ES 3.0",
    ),
    (
        '''   if (has_feature(feat_timer_query)) {
      caps->v1.bset.timer_query = 1;
   }''',
        '''   if (has_feature(feat_timer_query) && !is_angle) {
      caps->v1.bset.timer_query = 1;
   }''',
        "disable broken ANGLE Metal timer_query",
    ),
    (
        '''   glGetQueryObjectuiv(query_id, GL_QUERY_RESULT_AVAILABLE_ARB, &ready);

   if (!ready)
      return false;''',
        '''   ready = 0;
   glGetQueryObjectuiv(query_id, GL_QUERY_RESULT_AVAILABLE_ARB, &ready);
   if (!ready) {
      glFlush();
      glGetQueryObjectuiv(query_id, GL_QUERY_RESULT_AVAILABLE_ARB, &ready);
   }

   if (!ready)
      return false;''',
        "glFlush pending GLES queries on ANGLE Metal",
    ),
]

for old, new, label in replacements:
    if old not in r:
        sys.stderr.write(f"error: expected pattern not found in vrend_renderer.c ({label})\n")
        sys.exit(1)
    r = r.replace(old, new, 1)

with open(r_path, "w") as f:
    f.write(r)
print("patched virglrenderer vrend_renderer.c for ANGLE Metal GLES 3.0")

# Patch vkr_library.c so macOS prefers KosmicKrisp (macOS 26+ Metal 4) with MoltenVK fallback
# and resolves vk_icdGetInstanceProcAddr for direct Vulkan ICD dylibs.
v_path = sys.argv[2]
with open(v_path, "r") as f:
    vc = f.read()

v_old = '''#ifdef __APPLE__
   lib->handle = dlopen("libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);'''

v_new = '''#ifdef __APPLE__
   const char *visor_icd = getenv("VISOR_VENUS_ICD");
   bool try_kk = (!visor_icd || strcmp(visor_icd, "moltenvk") != 0);
   if (try_kk) {
      (void)dlopen("/System/Library/Frameworks/Metal.framework/Metal", RTLD_LAZY | RTLD_LOCAL);
      typedef void *(*pfn_objc_getClass)(const char *);
      pfn_objc_getClass get_cls = (pfn_objc_getClass)dlsym(RTLD_DEFAULT, "objc_getClass");
      if (get_cls && get_cls("MTL4CompilerDescriptor") != NULL) {
         lib->handle = dlopen("@rpath/libvulkan_kosmickrisp.dylib", RTLD_NOW | RTLD_LOCAL);
         if (lib->handle == NULL)
            lib->handle = dlopen("libvulkan_kosmickrisp.dylib", RTLD_NOW | RTLD_LOCAL);
      }
   }
   if (lib->handle == NULL)
      lib->handle = dlopen("@rpath/libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);'''

v_sym_old = '''   lib->GetInstanceProcAddr =
      (PFN_vkGetInstanceProcAddr)dlsym(lib->handle, "vkGetInstanceProcAddr");
#pragma GCC diagnostic pop

   char *error = dlerror();
   if (error != NULL) {
      vkr_log("dlerror: %s", error);
      goto fail;
   }'''

v_sym_new = '''   lib->GetInstanceProcAddr =
      (PFN_vkGetInstanceProcAddr)dlsym(lib->handle, "vkGetInstanceProcAddr");
   if (lib->GetInstanceProcAddr == NULL) {
      (void)dlerror();
      lib->GetInstanceProcAddr =
         (PFN_vkGetInstanceProcAddr)dlsym(lib->handle, "vk_icdGetInstanceProcAddr");
   }
#pragma GCC diagnostic pop

   char *error = dlerror();
   if (error != NULL && lib->GetInstanceProcAddr == NULL) {
      vkr_log("dlerror: %s", error);
      goto fail;
   }'''

if v_old not in vc or v_sym_old not in vc:
    sys.stderr.write("error: unexpected block in vkr_library.c\n")
    sys.exit(1)
vc = vc.replace(v_old, v_new, 1).replace(v_sym_old, v_sym_new, 1)
with open(v_path, "w") as f:
    f.write(vc)
print("patched virglrenderer vkr_library.c for KosmicKrisp + MoltenVK ICD loading")

# Patch vkr_device_memory.c for MoltenVK / Apple Silicon SHM-backed WSI swapchain export & import
m_path = sys.argv[3]
with open(m_path, "r") as f:
    mc = f.read()

m_old_promote = '''      args->ret = dev->GetMemoryHostPointerPropertiesEXT(
         dev->base.handle.device, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
         shm->ptr, &host_props);
      if (args->ret == VK_SUCCESS && !(host_props.memoryTypeBits & (1u << mem_type_index))) {
         vkr_log("host memory import is unsupported for memory type %u", mem_type_index);
         args->ret = VK_ERROR_INVALID_EXTERNAL_HANDLE;
      }'''

m_new_promote = '''      args->ret = dev->GetMemoryHostPointerPropertiesEXT(
         dev->base.handle.device, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
         shm->ptr, &host_props);
      if (args->ret == VK_SUCCESS && !(host_props.memoryTypeBits & (1u << alloc_info->memoryTypeIndex))) {
         uint32_t promoted = UINT32_MAX;
         for (uint32_t i = 0; i < physical_dev->memory_properties.memoryTypeCount; i++) {
            if (!(host_props.memoryTypeBits & (1u << i)))
               continue;
            const uint32_t cand_flags = physical_dev->memory_properties.memoryTypes[i].propertyFlags;
            if ((cand_flags & property_flags) == property_flags) {
               promoted = i;
               break;
            }
         }
         if (promoted != UINT32_MAX) {
            alloc_info->memoryTypeIndex = promoted;
         } else {
            vkr_log("host memory import is unsupported for memory type %u", mem_type_index);
            args->ret = VK_ERROR_INVALID_EXTERNAL_HANDLE;
         }
      }'''

m_old_store = '''   mem->property_flags = property_flags;
   mem->valid_fd_types = valid_fd_types;
   mem->udmabuf_fd = udmabuf_fd;
   mem->gbm_bo = gbm_bo;
   mem->shm = shm;
   mem->allocation_size = alloc_info->allocationSize;
   mem->memory_type_index = mem_type_index;'''

m_new_store = '''   mem->property_flags = physical_dev->memory_properties.memoryTypes[alloc_info->memoryTypeIndex].propertyFlags;
   mem->valid_fd_types = valid_fd_types;
   mem->udmabuf_fd = udmabuf_fd;
   mem->gbm_bo = gbm_bo;
   mem->shm = shm;
   mem->allocation_size = alloc_info->allocationSize;
   mem->memory_type_index = alloc_info->memoryTypeIndex;'''

m_old_import = '''   if (prev_of_res_info) {
      res_info = (VkImportMemoryResourceInfoMESA *)prev_of_res_info->pNext;
      if (!vkr_get_fd_info_from_resource_info(ctx, res_info, &local_import_info)) {
         args->ret = VK_ERROR_INVALID_EXTERNAL_HANDLE;
         return;
      }

      prev_of_res_info->pNext = (const struct VkBaseInStructure *)&local_import_info;
   }'''

m_new_import = '''   VkImportMemoryHostPointerInfoEXT res_host_import = { 0 };
   if (prev_of_res_info) {
      res_info = (VkImportMemoryResourceInfoMESA *)prev_of_res_info->pNext;
      struct vkr_resource *import_res = vkr_context_get_resource(ctx, res_info->resourceId);
      if (physical_dev->is_dma_buf_emulated && import_res &&
          import_res->fd_type == VIRGL_RESOURCE_FD_SHM && import_res->u.data) {
         VkMemoryHostPointerPropertiesEXT hp = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
         };
         if (dev->GetMemoryHostPointerPropertiesEXT(
                dev->base.handle.device, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
                import_res->u.data, &hp) == VK_SUCCESS &&
             !(hp.memoryTypeBits & (1u << alloc_info->memoryTypeIndex))) {
            for (uint32_t i = 0; i < physical_dev->memory_properties.memoryTypeCount; i++) {
               if (hp.memoryTypeBits & (1u << i)) {
                  alloc_info->memoryTypeIndex = i;
                  break;
               }
            }
         }
         res_host_import = (VkImportMemoryHostPointerInfoEXT){
            .sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
            .pNext = res_info->pNext,
            .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
            .pHostPointer = import_res->u.data,
         };
         prev_of_res_info->pNext = (const struct VkBaseInStructure *)&res_host_import;
         alloc_info->allocationSize = import_res->size;
      } else if (!vkr_get_fd_info_from_resource_info(ctx, res_info, &local_import_info)) {
         args->ret = VK_ERROR_INVALID_EXTERNAL_HANDLE;
         return;
      } else {
         prev_of_res_info->pNext = (const struct VkBaseInStructure *)&local_import_info;
      }
   }'''

m_old_props = '''   if (res->fd_type != VIRGL_RESOURCE_FD_DMABUF) {
      args->ret = VK_ERROR_INVALID_EXTERNAL_HANDLE;
      return;
   }'''

m_new_props = '''   if (dev->physical_device->is_dma_buf_emulated &&
       res->fd_type == VIRGL_RESOURCE_FD_SHM && res->u.data) {
      VkMemoryHostPointerPropertiesEXT host_props = {
         .sType = VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
      };
      args->ret = dev->GetMemoryHostPointerPropertiesEXT(
         dev->base.handle.device, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
         res->u.data, &host_props);
      if (args->ret != VK_SUCCESS)
         return;
      args->pMemoryResourceProperties->memoryTypeBits = host_props.memoryTypeBits;
      VkMemoryResourceAllocationSizePropertiesMESA *alloc_size_props =
         vkr_find_struct(args->pMemoryResourceProperties->pNext,
                         VK_STRUCTURE_TYPE_MEMORY_RESOURCE_ALLOCATION_SIZE_PROPERTIES_MESA);
      if (alloc_size_props)
         alloc_size_props->allocationSize = res->size;
      return;
   }
   if (res->fd_type != VIRGL_RESOURCE_FD_DMABUF) {
      args->ret = VK_ERROR_INVALID_EXTERNAL_HANDLE;
      return;
   }'''

for old, new, label in [
    (m_old_promote, m_new_promote, "host pointer memType promotion"),
    (m_old_store, m_new_store, "promoted mem property_flags"),
    (m_old_import, m_new_import, "SHM resource import"),
    (m_old_props, m_new_props, "SHM resource properties"),
]:
    if old not in mc:
        sys.stderr.write(f"error: expected pattern not found in vkr_device_memory.c ({label})\n")
        sys.exit(1)
    mc = mc.replace(old, new, 1)

with open(m_path, "w") as f:
    f.write(mc)
print("patched virglrenderer vkr_device_memory.c for MoltenVK SHM WSI blobs")
PY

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

# 6. Copy ANGLE + KosmicKrisp + MoltenVK + DXMT dylibs and headers into work/virgl/.
cp -f "$deps/angle/libEGL.dylib" "$out/lib/libEGL.dylib"
cp -f "$deps/angle/libGLESv2.dylib" "$out/lib/libGLESv2.dylib"
cp -f "$deps/build-kosmickrisp/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib" "$out/lib/libvulkan_kosmickrisp.dylib"
cp -f "$deps/moltenvk/libMoltenVK.dylib" "$out/lib/libMoltenVK.dylib"
cp -f "$deps/dxmt-stage/lib/libdxmt-native.dylib" "$out/lib/libdxmt-native.dylib"
cp -R "$deps/angle/include/EGL" "$out/include/"
cp -R "$deps/angle/include/GLES2" "$out/include/"
cp -R "$deps/angle/include/GLES3" "$out/include/"
cp -R "$deps/angle/include/KHR" "$out/include/"

# 7. Normalize install names & rpaths so all 7 dylibs are relocatable (@rpath + @loader_path).
echo "==> Normalizing Mach-O install names..."
chmod u+w "$out/lib/libEGL.dylib" "$out/lib/libGLESv2.dylib" \
          "$out/lib/libvulkan_kosmickrisp.dylib" "$out/lib/libMoltenVK.dylib" \
          "$out/lib/libdxmt-native.dylib" \
          "$out/lib/libepoxy.0.dylib" "$out/lib/libvirglrenderer.1.dylib"

# Prebuilt ANGLE dylibs have tight Mach-O header pads; keep their short IDs (they are dlopen'd).
install_name_tool -id "libEGL.dylib" "$out/lib/libEGL.dylib"
install_name_tool -id "libGLESv2.dylib" "$out/lib/libGLESv2.dylib"
install_name_tool -id "@rpath/libvulkan_kosmickrisp.dylib" "$out/lib/libvulkan_kosmickrisp.dylib"
install_name_tool -id "@rpath/libMoltenVK.dylib" "$out/lib/libMoltenVK.dylib"
install_name_tool -id "@rpath/libdxmt-native.dylib" "$out/lib/libdxmt-native.dylib"
install_name_tool -id "@rpath/libepoxy.0.dylib" "$out/lib/libepoxy.0.dylib"
install_name_tool -id "@rpath/libvirglrenderer.1.dylib" "$out/lib/libvirglrenderer.1.dylib"

# Rewrite any non-@rpath references between our built libraries.
for lib in libvulkan_kosmickrisp.dylib libdxmt-native.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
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
    esac
  done
  if ! otool -l "$path" | grep -q "@loader_path"; then
    install_name_tool -add_rpath "@loader_path" "$path"
  fi
done

for lib in libEGL.dylib libGLESv2.dylib libvulkan_kosmickrisp.dylib libMoltenVK.dylib libdxmt-native.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  codesign --force --sign - "$out/lib/$lib" >/dev/null 2>&1
done

# 8. Verify zero Homebrew or absolute workspace dependencies remain.
echo "==> Verifying dependencies:"
bad=0
for lib in libEGL.dylib libGLESv2.dylib libvulkan_kosmickrisp.dylib libMoltenVK.dylib libdxmt-native.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  echo "  $lib ($(du -h "$out/lib/$lib" | awk '{print $1}')):"
  otool -L "$out/lib/$lib" | tail -n +2 | sed 's/^/    /'
  if otool -L "$out/lib/$lib" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|work/virgl' >/dev/null; then
    echo "error: forbidden absolute dependency in $lib" >&2
    bad=1
  fi
done
[ "$bad" -eq 0 ]

echo "OK: VirGL + Venus + Neptune (ANGLE + KosmicKrisp + MoltenVK + DXMT) dylibs ready in $out/lib/"
