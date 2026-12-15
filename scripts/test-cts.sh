#!/bin/bash
# Khronos VK-GL-CTS conformance sweep for Visor's host GPU stacks:
#   - Vulkan 1.4 CTS (deqp-vk) against work/virgl/lib/libvulkan_kosmickrisp.dylib
#   - OpenGL ES 3.0 CTS (deqp-gles3) against work/virgl/lib/libEGL.dylib + libGLESv2.dylib (ANGLE Metal)
#
# Uses the cached build in work/cts/ (built automatically on first run if absent).
# Usage:
#   ./scripts/test-cts.sh                  # fast curated mustpass (~45 s, ~4,000 tests)
#   ./scripts/test-cts.sh --vk-only        # Vulkan 1.4 CTS only
#   ./scripts/test-cts.sh --gles3-only     # GLES 3.0 CTS only
#   ./scripts/test-cts.sh --precision      # full fp precision + float_controls sweep (~14,200 Vulkan tests, ~15 min);
#                                          # guards patches/mesa-kosmickrisp-fast-transcendentals.patch
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

RUN_VK=1
RUN_GLES3=1
PRECISION=0
while [ $# -gt 0 ]; do
  case "$1" in
    --vk-only) RUN_GLES3=0; shift ;;
    --gles3-only) RUN_VK=0; shift ;;
    --precision) PRECISION=1; RUN_GLES3=0; shift ;;
    *) echo "usage: $0 [--vk-only|--gles3-only|--precision]" >&2; exit 2 ;;
  esac
done

VIRGL_LIB="$root/work/virgl/lib"
CTS_ROOT="$root/work/cts"
CTS_SRC="$CTS_ROOT/vk-gl-cts"
DEQP_VK="$CTS_ROOT/build-vk/external/vulkancts/modules/vulkan/deqp-vk"
DEQP_GLES3="$CTS_ROOT/build-gles3/modules/gles3/deqp-gles3"
CTS_TAG="vulkan-cts-1.4.7.2"

if [ ! -f "$VIRGL_LIB/libvulkan_kosmickrisp.dylib" ] || [ ! -f "$VIRGL_LIB/libEGL.dylib" ]; then
  echo "error: work/virgl/lib dylibs missing; run ./scripts/build-virgl-deps.sh first" >&2
  exit 1
fi

if [ ! -d "$CTS_SRC/.git" ]; then
  echo "==> Cloning Khronos VK-GL-CTS ($CTS_TAG) into work/cts/vk-gl-cts..."
  mkdir -p "$CTS_ROOT"
  git clone --depth 1 --branch "$CTS_TAG" https://github.com/KhronosGroup/VK-GL-CTS.git "$CTS_SRC"
  (cd "$CTS_SRC" && python3 external/fetch_sources.py)
fi

if [ "$RUN_VK" -eq 1 ] && [ ! -x "$DEQP_VK" ]; then
  echo "==> Building deqp-vk..."
  cmake -G Ninja -S "$CTS_SRC" -B "$CTS_ROOT/build-vk" -DDEQP_TARGET=osx -DCMAKE_BUILD_TYPE=Release
  ninja -C "$CTS_ROOT/build-vk" deqp-vk
fi

if [ "$RUN_GLES3" -eq 1 ] && [ ! -x "$DEQP_GLES3" ]; then
  echo "==> Building deqp-gles3 (surfaceless ANGLE Metal)..."
  python3 - "$CTS_SRC" <<'PY'
import os, sys
src = sys.argv[1]
cm = os.path.join(src, "framework/platform/CMakeLists.txt")
s = open(cm).read()
s = s.replace("elseif (DE_OS_IS_UNIX AND DEQP_USE_SURFACELESS)", "elseif ((DE_OS_IS_UNIX OR DE_OS_IS_OSX) AND DEQP_USE_SURFACELESS)")
open(cm, "w").write(s)

sp = os.path.join(src, "framework/platform/surfaceless/tcuSurfacelessPlatform.cpp")
s = open(sp).read()
if "__APPLE__" not in s:
    s = s.replace('#define DEQP_GLES2_LIBRARY_PATH "libGLESv2.so"', '#ifdef __APPLE__\n#define DEQP_GLES2_LIBRARY_PATH "libGLESv2.dylib"\n#else\n#define DEQP_GLES2_LIBRARY_PATH "libGLESv2.so"\n#endif')
    s = s.replace(': m_egl("libEGL.so")', '#ifdef __APPLE__\n    : m_egl("libEGL.dylib")\n#else\n    : m_egl("libEGL.so")\n#endif')
    s = s.replace('m_eglDisplay = m_egl.getDisplay(NULL);', 'if (getenv("VISOR_ANGLE_METAL")) { const eglw::EGLAttrib da[] = { 0x3203, 0x3489, EGL_NONE }; m_eglDisplay = m_egl.getPlatformDisplay(0x3202, NULL, da); } else { m_eglDisplay = m_egl.getDisplay(NULL); }')
    open(sp, "w").write(s)
PY
  PKG_CONFIG_PATH="$root/work/virgl-deps/pkgconfig" cmake -G Ninja -S "$CTS_SRC" -B "$CTS_ROOT/build-gles3" \
    -DDEQP_TARGET=surfaceless -DCMAKE_BUILD_TYPE=Release \
    -DGLES2_LIBRARIES="$VIRGL_LIB/libGLESv2.dylib" \
    -DGLES3_LIBRARIES="$VIRGL_LIB/libGLESv2.dylib" \
    -DGLES2_INCLUDE_PATH="$root/work/virgl/include" \
    -DGLES3_INCLUDE_PATH="$root/work/virgl/include" \
    -DCMAKE_EXE_LINKER_FLAGS="-L$VIRGL_LIB -Wl,-rpath,$VIRGL_LIB"
  ninja -C "$CTS_ROOT/build-gles3" deqp-gles3
fi

TMPDIR_CTS=$(mktemp -d /tmp/visor-cts.XXXXXX)
trap 'rm -rf "$TMPDIR_CTS"' EXIT

if [ "$RUN_VK" -eq 1 ]; then
  VK_LOADER_DIR=""
  for d in /opt/homebrew/opt/vulkan-loader/lib /usr/local/opt/vulkan-loader/lib; do
    [ -f "$d/libvulkan.1.dylib" ] && VK_LOADER_DIR="$d" && break
  done
  if [ -z "$VK_LOADER_DIR" ]; then
    echo "error: Homebrew vulkan-loader not found (brew install vulkan-loader)" >&2
    exit 1
  fi
  cat > "$TMPDIR_CTS/kk_icd.json" <<EOF
{
  "file_format_version": "1.0.0",
  "ICD": {
    "library_path": "$VIRGL_LIB/libvulkan_kosmickrisp.dylib",
    "api_version": "1.4.0"
  }
}
EOF
  if [ "$PRECISION" -eq 1 ]; then
  # Every mustpass case for transcendental/geometric precision and SPIR-V float_controls
  # (SignedZeroInfNanPreserve etc.), which the sampled curated list below barely touches.
  python3 - "$CTS_SRC" "$TMPDIR_CTS/vk_curated.txt" <<'PY'
import glob, os, re, sys
mp = os.path.join(sys.argv[1], "external/vulkancts/mustpass/main/vk-default")
fn = r"(sin|cos|tan|asin|acos|atan|atan2|sinh|cosh|tanh|asinh|acosh|atanh|sqrt|inversesqrt|pow|exp|exp2|log|log2|length|distance|normalize|reflect|refract|degrees|radians)"
cases = set()
for p in glob.glob(os.path.join(mp, "**", "*.txt"), recursive=True):
    for l in open(p):
        l = l.strip()
        if re.match(r"dEQP-VK\.glsl\.builtin\.precision.*\." + fn + r"\.", l) or "float_controls" in l:
            cases.add(l)
open(sys.argv[2], "w").write("\n".join(sorted(cases)) + "\n")
print(f"==> Vulkan 1.4 CTS precision + float_controls: {len(cases)} cases")
PY
  else
  python3 - "$CTS_SRC" "$TMPDIR_CTS/vk_curated.txt" <<'PY'
import glob, os, sys
mp = os.path.join(sys.argv[1], "external/vulkancts/mustpass/main/vk-default")
out_path = sys.argv[2]
slices = [
    ("api.txt", 300),
    ("binding-model.txt", 200),
    ("compute.txt", 200),
    ("draw.txt", 300),
    ("dynamic-state.txt", 200),
    ("fragment-operations.txt", 250),
    ("geometry.txt", 200),
    ("glsl.txt", 300),
    ("memory.txt", 150),
    ("query-pool.txt", 150),
    ("rasterization.txt", 150),
    ("renderpasses.txt", 250),
    ("robustness.txt", 200),
    ("texture.txt", 300),
]
cases = []
for fn, n in slices:
    p = os.path.join(mp, fn)
    if not os.path.exists(p): continue
    lines = [l.strip() for l in open(p) if l.strip()]
    step = max(1, len(lines) // n)
    cases.extend(lines[::step][:n])
# Include all occlusion queries + custom border color
with open(os.path.join(mp, "query-pool.txt")) as f:
    for l in f:
        if "occlusion_query." in l:
            cases.append(l.strip())
for p in glob.glob(os.path.join(mp, "pipeline", "*.txt")):
    for l in open(p):
        if "custom_border" in l:
            cases.append(l.strip())
cases = sorted(set(cases))
open(out_path, "w").write("\n".join(cases) + "\n")
print(f"==> Vulkan 1.4 CTS curated mustpass: {len(cases)} cases")
PY
  fi
  (cd "$(dirname "$DEQP_VK")" && \
   MESA_KK_EXPERIMENTAL=custom_border \
   VK_ICD_FILENAMES="$TMPDIR_CTS/kk_icd.json" \
   VK_DRIVER_FILES="$TMPDIR_CTS/kk_icd.json" \
   DYLD_LIBRARY_PATH="$VK_LOADER_DIR" \
   ./deqp-vk --deqp-caselist-file="$TMPDIR_CTS/vk_curated.txt" \
     --deqp-log-filename="$TMPDIR_CTS/vk.qpa" \
     --deqp-log-images=disable --deqp-log-shader-sources=disable \
     > "$TMPDIR_CTS/vk.out" 2>&1 || true)
  grep -E 'Passed:|Failed:|Not supported:' "$TMPDIR_CTS/vk.out" | tail -n 5 || true
  VK_FAILS=$(grep -E 'Failed:\s+[0-9]+' "$TMPDIR_CTS/vk.out" | tail -n 1 | awk '{print $2}' | cut -d/ -f1 || true)
  if [ -z "${VK_FAILS:-}" ] || [ "$VK_FAILS" -ne 0 ]; then
    echo "FAIL: Vulkan 1.4 CTS reported ${VK_FAILS:-crash} failure(s):" >&2
    grep -B 1 'Fail (' "$TMPDIR_CTS/vk.out" | head -n 30 >&2 || tail -n 30 "$TMPDIR_CTS/vk.out" >&2
    exit 1
  fi
  echo "  [PASS] Vulkan 1.4 CTS curated mustpass (0 failures)"
fi

if [ "$RUN_GLES3" -eq 1 ]; then
  python3 - "$CTS_SRC" "$TMPDIR_CTS/gles3_curated.txt" <<'PY'
import os, sys
mp = os.path.join(sys.argv[1], "external/openglcts/data/gl_cts/data/mustpass/gles/aosp_mustpass/main/gles3-main.txt")
out_path = sys.argv[2]
lines = [l.strip() for l in open(mp) if l.strip()]
step = max(1, len(lines) // 1500)
cases = lines[::step][:1500]
open(out_path, "w").write("\n".join(cases) + "\n")
print(f"==> OpenGL ES 3.0 CTS curated mustpass (ANGLE Metal): {len(cases)} cases")
PY
  (cd "$(dirname "$DEQP_GLES3")" && \
   VISOR_ANGLE_METAL=1 DYLD_LIBRARY_PATH="$VIRGL_LIB" \
   ./deqp-gles3 --deqp-surface-type=pbuffer --deqp-surface-width=256 --deqp-surface-height=256 \
     --deqp-gl-config-name=rgba8888d24s8ms0 --deqp-caselist-file="$TMPDIR_CTS/gles3_curated.txt" \
     --deqp-log-filename="$TMPDIR_CTS/gles3.qpa" \
     --deqp-log-images=disable --deqp-log-shader-sources=disable \
     > "$TMPDIR_CTS/gles3.out" 2>&1 || true)
  grep -E 'Passed:|Failed:|Not supported:' "$TMPDIR_CTS/gles3.out" | tail -n 5 || true
  GL_FAILS=$(grep -E 'Failed:\s+[0-9]+' "$TMPDIR_CTS/gles3.out" | tail -n 1 | awk '{print $2}' | cut -d/ -f1 || true)
  if [ -z "${GL_FAILS:-}" ] || [ "$GL_FAILS" -ne 0 ]; then
    echo "FAIL: OpenGL ES 3.0 CTS reported ${GL_FAILS:-crash} failure(s):" >&2
    grep -B 1 'Fail (' "$TMPDIR_CTS/gles3.out" | head -n 30 >&2 || tail -n 30 "$TMPDIR_CTS/gles3.out" >&2
    exit 1
  fi
  echo "  [PASS] OpenGL ES 3.0 CTS curated mustpass (0 failures)"
fi

echo "OK: Khronos CTS conformance sweep passed!"
