#!/bin/sh
# Builds lean, zero-LLVM arm64 macOS dylibs for VirtIO-GPU 3D (VirGL + Venus Vulkan on Metal):
#   work/virgl/lib/libEGL.dylib
#   work/virgl/lib/libGLESv2.dylib
#   work/virgl/lib/libepoxy.0.dylib
#   work/virgl/lib/libMoltenVK.dylib
#   work/virgl/lib/libvirglrenderer.1.dylib
#
# All outputs stay inside gitignored work/virgl/ and are bundled into
# Visor.app/Contents/Frameworks/ by scripts/package-app.sh.
#
# Prerequisites: Xcode Command Line Tools (or Xcode), meson, ninja, python3, curl, git, lipo.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
deps="$root/work/virgl-deps"
out="$root/work/virgl"
export MACOSX_DEPLOYMENT_TARGET=15.0

ANGLE_TAG="chromium-7151_rev1"
ANGLE_URL="https://github.com/kivy/angle-builder/releases/download/${ANGLE_TAG}/angle-macos-arm64.tar.gz"
MOLTENVK_TAG="v1.4.2"
MOLTENVK_URL="https://github.com/KhronosGroup/MoltenVK/releases/download/${MOLTENVK_TAG}/MoltenVK-macos.tar"
EPOXY_TAG="1.5.10"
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

# 5. Clone & build macOS-enabled virglrenderer (VirGL on ANGLE Metal + in-process Venus on MoltenVK).
VIRGL_DIR="$deps/virglrenderer-venus"
if [ ! -d "$VIRGL_DIR/.git" ]; then
  echo "==> Cloning virglrenderer (${VIRGL_COMMIT})..."
  git clone --filter=blob:none "$VIRGL_REPO" "$VIRGL_DIR"
  git -C "$VIRGL_DIR" checkout "$VIRGL_COMMIT"
fi

# Patch virglrenderer so:
#  (a) ANGLE Metal's GL_ANGLE_texture_multisample enables MSAA textures (OpenGL ES 3.0 / WebRender)
#  (b) Venus vkr_library.c prefers bundled @loader_path/libMoltenVK.dylib on macOS
python3 - "$VIRGL_DIR/src/vrend/vrend_renderer.c" "$VIRGL_DIR/src/vrend/vrend_formats.c" "$VIRGL_DIR/src/venus/vkr_library.c" <<'PY'
import sys

# Patch vrend_renderer.c
r_path = sys.argv[1]
with open(r_path, "r") as f:
    r = f.read()

helper_r = '''#include <dlfcn.h>
static void visor_glTexStorage2DMultisample(GLenum target, GLsizei samples, GLenum internalformat, GLsizei width, GLsizei height, GLboolean fixedsamplelocations)
{
   if (!epoxy_is_desktop_gl() && epoxy_gl_version() < 31 && epoxy_has_gl_extension("GL_ANGLE_texture_multisample")) {
      static PFNGLTEXSTORAGE2DMULTISAMPLEPROC pfn = NULL;
      if (!pfn) pfn = (PFNGLTEXSTORAGE2DMULTISAMPLEPROC)dlsym(RTLD_DEFAULT, "glTexStorage2DMultisampleANGLE");
      if (pfn) { pfn(target, samples, internalformat, width, height, fixedsamplelocations); return; }
   }
   glTexStorage2DMultisample(target, samples, internalformat, width, height, fixedsamplelocations);
}
'''

if "GL_ANGLE_texture_multisample" not in r:
    r = r.replace(
        'FEAT(storage_multisample, 43, 31,  "GL_ARB_texture_storage_multisample" ),',
        'FEAT(storage_multisample, 43, 31,  "GL_ARB_texture_storage_multisample", "GL_ANGLE_texture_multisample" ),',
        1,
    )
    r = r.replace(
        'FEAT(texture_multisample, 32, 31,  "GL_ARB_texture_multisample" ),',
        'FEAT(texture_multisample, 32, 31,  "GL_ARB_texture_multisample", "GL_ANGLE_texture_multisample" ),',
        1,
    )
    r = r.replace(
        'static inline bool vrend_format_can_readback(',
        helper_r + '\nstatic inline bool vrend_format_can_readback(',
        1,
    )
    r = r.replace(
        'glTexStorage2DMultisample(gr->target, pr->nr_samples,',
        'visor_glTexStorage2DMultisample(gr->target, pr->nr_samples,',
        1,
    )
    with open(r_path, "w") as f:
        f.write(r)
    print("patched virglrenderer vrend_renderer.c for GL_ANGLE_texture_multisample")
else:
    print("virglrenderer vrend_renderer.c already patched")

# Patch vrend_formats.c
f_path = sys.argv[2]
with open(f_path, "r") as f:
    fc = f.read()

helper_f = '''#include <dlfcn.h>
static void visor_fmt_glTexStorage2DMultisample(GLenum target, GLsizei samples, GLenum internalformat, GLsizei width, GLsizei height, GLboolean fixedsamplelocations)
{
   if (!epoxy_is_desktop_gl() && epoxy_gl_version() < 31 && epoxy_has_gl_extension("GL_ANGLE_texture_multisample")) {
      static PFNGLTEXSTORAGE2DMULTISAMPLEPROC pfn = NULL;
      if (!pfn) pfn = (PFNGLTEXSTORAGE2DMULTISAMPLEPROC)dlsym(RTLD_DEFAULT, "glTexStorage2DMultisampleANGLE");
      if (pfn) { pfn(target, samples, internalformat, width, height, fixedsamplelocations); return; }
   }
   glTexStorage2DMultisample(target, samples, internalformat, width, height, fixedsamplelocations);
}

static void visor_fmt_glGetMultisamplefv(GLenum pname, GLuint index, GLfloat *val)
{
   if (!epoxy_is_desktop_gl() && epoxy_gl_version() < 31 && epoxy_has_gl_extension("GL_ANGLE_texture_multisample")) {
      static PFNGLGETMULTISAMPLEFVPROC pfn = NULL;
      if (!pfn) pfn = (PFNGLGETMULTISAMPLEFVPROC)dlsym(RTLD_DEFAULT, "glGetMultisamplefvANGLE");
      if (pfn) { pfn(pname, index, val); return; }
   }
   glGetMultisamplefv(pname, index, val);
}
'''

if "GL_ANGLE_texture_multisample" not in fc:
    fc = fc.replace(
        'void vrend_check_texture_multisample(',
        helper_f + '\nvoid vrend_check_texture_multisample(',
        1,
    )
    fc = fc.replace(
        'glTexStorage2DMultisample(GL_TEXTURE_2D_MULTISAMPLE,',
        'visor_fmt_glTexStorage2DMultisample(GL_TEXTURE_2D_MULTISAMPLE,',
    )
    fc = fc.replace(
        'glGetMultisamplefv(GL_SAMPLE_POSITION,',
        'visor_fmt_glGetMultisamplefv(GL_SAMPLE_POSITION,',
    )
    with open(f_path, "w") as f:
        f.write(fc)
    print("patched virglrenderer vrend_formats.c for GL_ANGLE_texture_multisample")
else:
    print("virglrenderer vrend_formats.c already patched")

# Patch vkr_library.c so macOS loads bundled @rpath/libMoltenVK.dylib directly
v_path = sys.argv[3]
with open(v_path, "r") as f:
    vc = f.read()

v_old = '''#ifdef __APPLE__
   lib->handle = dlopen("libvulkan.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);'''

v_new = '''#ifdef __APPLE__
   lib->handle = dlopen("@rpath/libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libMoltenVK.dylib", RTLD_NOW | RTLD_LOCAL);
   if (lib->handle == NULL)
      lib->handle = dlopen("libvulkan.1.dylib", RTLD_NOW | RTLD_LOCAL);'''

if v_new in vc:
    print("virglrenderer vkr_library.c already patched for @rpath/libMoltenVK.dylib")
elif v_old in vc:
    vc = vc.replace(v_old, v_new, 1)
    with open(v_path, "w") as f:
        f.write(vc)
    print("patched virglrenderer vkr_library.c for @rpath/libMoltenVK.dylib")
else:
    sys.stderr.write("error: unexpected __APPLE__ block in vkr_library.c\n")
    sys.exit(1)
PY

echo "==> Building virglrenderer (VirGL + Venus in-process thread server)..."
rm -rf "$deps/build-virgl"
PATH="$deps/.venv/bin:$PATH" \
PKG_CONFIG_PATH="$out/lib/pkgconfig:$deps/pkgconfig" \
  meson setup "$deps/build-virgl" "$VIRGL_DIR" \
    --prefix="$out" \
    --buildtype=release \
    -Dplatforms= \
    -Dvenus=true \
    -Dneptune=false \
    -Dvulkan-dload=true \
    -Drender-server-mode=thread \
    -Drender-server-worker=thread \
    -Dtests=false \
    -Dvalgrind=false \
    -Dcheck-gl-errors=false \
    -Dc_args="-mmacosx-version-min=15.0 -I$deps/angle/include" \
    -Dc_link_args="-mmacosx-version-min=15.0 -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path"
ninja -C "$deps/build-virgl"
ninja -C "$deps/build-virgl" install

# 6. Copy ANGLE + MoltenVK dylibs and headers into work/virgl/.
cp -f "$deps/angle/libEGL.dylib" "$out/lib/libEGL.dylib"
cp -f "$deps/angle/libGLESv2.dylib" "$out/lib/libGLESv2.dylib"
cp -f "$deps/moltenvk/libMoltenVK.dylib" "$out/lib/libMoltenVK.dylib"
cp -R "$deps/angle/include/EGL" "$out/include/"
cp -R "$deps/angle/include/GLES2" "$out/include/"
cp -R "$deps/angle/include/GLES3" "$out/include/"
cp -R "$deps/angle/include/KHR" "$out/include/"

# 7. Normalize install names & rpaths so all 5 dylibs are relocatable (@rpath + @loader_path).
echo "==> Normalizing Mach-O install names..."
chmod u+w "$out/lib/libEGL.dylib" "$out/lib/libGLESv2.dylib" \
          "$out/lib/libMoltenVK.dylib" \
          "$out/lib/libepoxy.0.dylib" "$out/lib/libvirglrenderer.1.dylib"

# Prebuilt ANGLE dylibs have tight Mach-O header pads; keep their short IDs (they are dlopen'd).
install_name_tool -id "libEGL.dylib" "$out/lib/libEGL.dylib"
install_name_tool -id "libGLESv2.dylib" "$out/lib/libGLESv2.dylib"
install_name_tool -id "@rpath/libMoltenVK.dylib" "$out/lib/libMoltenVK.dylib"
install_name_tool -id "@rpath/libepoxy.0.dylib" "$out/lib/libepoxy.0.dylib"
install_name_tool -id "@rpath/libvirglrenderer.1.dylib" "$out/lib/libvirglrenderer.1.dylib"

# Rewrite any non-@rpath references between our built libraries.
for lib in libepoxy.0.dylib libvirglrenderer.1.dylib; do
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

for lib in libEGL.dylib libGLESv2.dylib libMoltenVK.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  codesign --force --sign - "$out/lib/$lib" >/dev/null 2>&1
done

# 8. Verify zero Homebrew or absolute workspace dependencies remain.
echo "==> Verifying dependencies:"
bad=0
for lib in libEGL.dylib libGLESv2.dylib libMoltenVK.dylib libepoxy.0.dylib libvirglrenderer.1.dylib; do
  echo "  $lib ($(du -h "$out/lib/$lib" | awk '{print $1}')):"
  otool -L "$out/lib/$lib" | tail -n +2 | sed 's/^/    /'
  if otool -L "$out/lib/$lib" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|work/virgl' >/dev/null; then
    echo "error: forbidden absolute dependency in $lib" >&2
    bad=1
  fi
done
[ "$bad" -eq 0 ]

echo "OK: VirGL + Venus (ANGLE + MoltenVK) dylibs ready in $out/lib/"
