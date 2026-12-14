#!/bin/bash
# End-to-end 3D verification harness for Visor:
#   Stage 1 (--host-only): Host-direct KosmicKrisp + MoltenVK Vulkan ICD smoke test + hv/virgl_test.xo
#   Stage 2 (--grub-only): Disposable APFS CoW clone GRUB arrow-key redraw + visor-ui Metal present check
#   Stage 3 (default):     Full Fedora 3D desktop boot + live 3D scanout pixel check + host RSS/FD/diag gate
#                          (and optional in-guest vkcube/glxgears/vulkaninfo matrix if VISOR_TEST_SSH is set)
#
# Never mutates ~/Visor/* — always runs on an ephemeral APFS copy-on-write clone in /tmp.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

MODE="full"
VM_BUNDLE="${VISOR_TEST_VM:-$HOME/Visor/Linux ARM64 - Fedora.visorvm}"
VISOR_BIN="${VISOR_BIN:-$root/bin/visor}"
VIRGL_LIB="$root/work/virgl/lib"

while [ $# -gt 0 ]; do
  case "$1" in
    --host-only) MODE="host"; shift ;;
    --grub-only) MODE="grub"; shift ;;
    --vm) VM_BUNDLE="$2"; shift 2 ;;
    --visor) VISOR_BIN="$2"; shift 2 ;;
    *) echo "usage: $0 [--host-only|--grub-only] [--vm <bundle>] [--visor <bin>]" >&2; exit 2 ;;
  esac
done

if [ ! -f "$VIRGL_LIB/libvirglrenderer.1.dylib" ]; then
  echo "error: $VIRGL_LIB/libvirglrenderer.1.dylib not found; run ./scripts/build-virgl-deps.sh first" >&2
  exit 1
fi

TMPDIR_3D=$(mktemp -d /tmp/visor-test-3d.XXXXXX)
trap 'rm -rf "$TMPDIR_3D"' EXIT

echo "==> Stage 1a: Host-direct Vulkan ICD smoke test (KosmicKrisp + MoltenVK)"
cat > "$TMPDIR_3D/vk_probe.c" <<'EOF'
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t VkBool32;
typedef uint32_t VkFlags;
typedef int32_t VkResult;
typedef void *VkInstance;
typedef void *VkPhysicalDevice;
typedef void (*PFN_vkVoidFunction)(void);
typedef PFN_vkVoidFunction (*PFN_vkGetInstanceProcAddr)(VkInstance, const char *);

#define VK_SUCCESS 0
#define VK_STRUCTURE_TYPE_APPLICATION_INFO 0
#define VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO 1
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 1000059000
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT 1000287002
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT 1000286000
#define VK_MAKE_API_VERSION(v, maj, min, pat) (((v)<<29)|((maj)<<22)|((min)<<12)|(pat))
#define VK_API_VERSION_MAJOR(v) (((v)>>22)&0x7fu)
#define VK_API_VERSION_MINOR(v) (((v)>>12)&0x3ffu)
#define VK_API_VERSION_PATCH(v) ((v)&0xfffu)

typedef struct {
  int32_t sType; const void *pNext;
  const char *pApplicationName; uint32_t applicationVersion;
  const char *pEngineName; uint32_t engineVersion;
  uint32_t apiVersion;
} VkApplicationInfo;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  const VkApplicationInfo *pApplicationInfo;
  uint32_t enabledLayerCount; const char *const *ppEnabledLayerNames;
  uint32_t enabledExtensionCount; const char *const *ppEnabledExtensionNames;
} VkInstanceCreateInfo;

typedef struct {
  uint32_t apiVersion, driverVersion, vendorID, deviceID, deviceType;
  char deviceName[256];
  uint8_t pipelineCacheUUID[16];
  uint8_t rest[1024];
} VkPhysicalDeviceProperties;

typedef struct {
  char extensionName[256];
  uint32_t specVersion;
} VkExtensionProperties;

typedef struct {
  VkBool32 f[55];
} VkPhysicalDeviceFeatures;

typedef struct {
  int32_t sType; void *pNext;
  VkPhysicalDeviceFeatures features;
} VkPhysicalDeviceFeatures2;

typedef struct {
  int32_t sType; void *pNext;
  VkBool32 robustBufferAccess2;
  VkBool32 robustImageAccess2;
  VkBool32 nullDescriptor;
} VkPhysicalDeviceRobustness2FeaturesEXT;

typedef struct {
  int32_t sType; void *pNext;
  VkBool32 customBorderColors;
  VkBool32 customBorderColorWithoutFormat;
} VkPhysicalDeviceCustomBorderColorFeaturesEXT;

static int probe_icd(const char *path, int require_kk_features) {
  void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    fprintf(stderr, "FAIL: dlopen(%s): %s\n", path, dlerror());
    return 1;
  }
  PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
  if (!gipa) gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vk_icdGetInstanceProcAddr");
  if (!gipa) {
    fprintf(stderr, "FAIL: %s missing vkGetInstanceProcAddr / vk_icdGetInstanceProcAddr\n", path);
    return 1;
  }

  typedef VkResult (*pfn_create_inst)(const VkInstanceCreateInfo *, const void *, VkInstance *);
  typedef void (*pfn_destroy_inst)(VkInstance, const void *);
  typedef VkResult (*pfn_enum_pd)(VkInstance, uint32_t *, VkPhysicalDevice *);
  typedef void (*pfn_get_props)(VkPhysicalDevice, VkPhysicalDeviceProperties *);
  typedef VkResult (*pfn_enum_ext)(VkPhysicalDevice, const char *, uint32_t *, VkExtensionProperties *);
  typedef void (*pfn_get_feats2)(VkPhysicalDevice, VkPhysicalDeviceFeatures2 *);

  pfn_create_inst vkCreateInstance = (pfn_create_inst)gipa(NULL, "vkCreateInstance");
  if (!vkCreateInstance) { fprintf(stderr, "FAIL: no vkCreateInstance\n"); return 1; }

  VkApplicationInfo ai = {
    .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
    .pApplicationName = "visor-vk-probe",
    .apiVersion = VK_MAKE_API_VERSION(0, 1, 3, 0),
  };
  VkInstanceCreateInfo ici = {
    .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    .pApplicationInfo = &ai,
  };
  VkInstance inst = NULL;
  VkResult r = vkCreateInstance(&ici, NULL, &inst);
  if (r != VK_SUCCESS || !inst) {
    fprintf(stderr, "FAIL: vkCreateInstance(%s) rc=%d\n", path, r);
    return 1;
  }

  pfn_destroy_inst vkDestroyInstance = (pfn_destroy_inst)gipa(inst, "vkDestroyInstance");
  pfn_enum_pd vkEnumeratePhysicalDevices = (pfn_enum_pd)gipa(inst, "vkEnumeratePhysicalDevices");
  pfn_get_props vkGetPhysicalDeviceProperties = (pfn_get_props)gipa(inst, "vkGetPhysicalDeviceProperties");
  pfn_enum_ext vkEnumerateDeviceExtensionProperties = (pfn_enum_ext)gipa(inst, "vkEnumerateDeviceExtensionProperties");
  pfn_get_feats2 vkGetPhysicalDeviceFeatures2 = (pfn_get_feats2)gipa(inst, "vkGetPhysicalDeviceFeatures2");

  uint32_t ndev = 0;
  vkEnumeratePhysicalDevices(inst, &ndev, NULL);
  if (ndev == 0) { fprintf(stderr, "FAIL: 0 physical devices\n"); return 1; }
  VkPhysicalDevice pd = NULL;
  uint32_t one = 1;
  vkEnumeratePhysicalDevices(inst, &one, &pd);

  VkPhysicalDeviceProperties props;
  memset(&props, 0, sizeof(props));
  vkGetPhysicalDeviceProperties(pd, &props);

  uint32_t nexts = 0;
  vkEnumerateDeviceExtensionProperties(pd, NULL, &nexts, NULL);
  VkExtensionProperties *exts = calloc(nexts ? nexts : 1, sizeof(VkExtensionProperties));
  vkEnumerateDeviceExtensionProperties(pd, NULL, &nexts, exts);

  int has_rob2 = 0, has_cbc = 0, has_host_mem = 0, has_xfb = 0;
  for (uint32_t i = 0; i < nexts; i++) {
    if (strcmp(exts[i].extensionName, "VK_EXT_robustness2") == 0) has_rob2 = 1;
    if (strcmp(exts[i].extensionName, "VK_EXT_custom_border_color") == 0) has_cbc = 1;
    if (strcmp(exts[i].extensionName, "VK_EXT_external_memory_host") == 0) has_host_mem = 1;
    if (strcmp(exts[i].extensionName, "VK_EXT_transform_feedback") == 0) has_xfb = 1;
  }
  free(exts);

  VkPhysicalDeviceCustomBorderColorFeaturesEXT cbc = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT,
  };
  VkPhysicalDeviceRobustness2FeaturesEXT rob2 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT,
    .pNext = &cbc,
  };
  VkPhysicalDeviceFeatures2 f2 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
    .pNext = &rob2,
  };
  if (vkGetPhysicalDeviceFeatures2) {
    vkGetPhysicalDeviceFeatures2(pd, &f2);
  }
  // geometryShader is index 4 in VkPhysicalDeviceFeatures (robustBufferAccess, fullDrawIndexUint32, imageCubeArray, independentBlend, geometryShader)
  int has_gs = (f2.features.f[4] != 0);

  printf("  ICD %s -> %s (Vulkan %u.%u.%u, %u exts) host_mem=%d rob2/nullDesc=%d/%u customBorder=%d/%u xfb=%d gs=%d\n",
         strrchr(path, '/') ? strrchr(path, '/') + 1 : path,
         props.deviceName,
         VK_API_VERSION_MAJOR(props.apiVersion),
         VK_API_VERSION_MINOR(props.apiVersion),
         VK_API_VERSION_PATCH(props.apiVersion),
         nexts, has_host_mem, has_rob2, rob2.nullDescriptor,
         has_cbc, cbc.customBorderColors, has_xfb, has_gs);

  vkDestroyInstance(inst, NULL);
  if (!has_host_mem) {
    fprintf(stderr, "FAIL: %s missing VK_EXT_external_memory_host\n", path);
    return 1;
  }
  if (require_kk_features) {
    if (!has_rob2 || !rob2.nullDescriptor) {
      fprintf(stderr, "FAIL: KosmicKrisp missing nullDescriptor (required for Zink)\n");
      return 1;
    }
    if (!has_cbc || !cbc.customBorderColors) {
      fprintf(stderr, "FAIL: KosmicKrisp missing VK_EXT_custom_border_color\n");
      return 1;
    }
    if (!has_xfb) {
      fprintf(stderr, "FAIL: KosmicKrisp missing VK_EXT_transform_feedback (required for Zink OpenGL 3.0+)\n");
      return 1;
    }
    if (!has_gs) {
      fprintf(stderr, "FAIL: KosmicKrisp missing geometryShader (required for Zink OpenGL 3.2+)\n");
      return 1;
    }
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  int rc = 0;
  for (int i = 1; i < argc; i++) {
    int req_kk = strstr(argv[i], "kosmickrisp") != NULL;
    if (probe_icd(argv[i], req_kk) != 0) rc = 1;
  }
  return rc;
}
EOF

clang -O2 "$TMPDIR_3D/vk_probe.c" -o "$TMPDIR_3D/vk_probe"
if [ -f "$VIRGL_LIB/libvulkan_kosmickrisp.dylib" ]; then
  MVK_CONFIG_LOG_LEVEL=1 MESA_KK_EXPERIMENTAL=custom_border "$TMPDIR_3D/vk_probe" \
    "$VIRGL_LIB/libvulkan_kosmickrisp.dylib" \
    "$VIRGL_LIB/libMoltenVK.dylib"
else
  MVK_CONFIG_LOG_LEVEL=1 "$TMPDIR_3D/vk_probe" "$VIRGL_LIB/libMoltenVK.dylib"
fi

echo "==> Stage 1b: Visor hv/virgl_test.xo (ANGLE ES 3.0 caps, GPU CLEAR pixel verify, IOSurface rotation, Venus+Neptune leak stress)"
VISOR_VIRGL_DIR="$VIRGL_LIB" xo test -v ./hv/...

if [ "$MODE" = "host" ]; then
  echo "==> Host-only 3D checks passed."
  exit 0
fi

if [ ! -d "$VM_BUNDLE" ]; then
  echo "==> Skipping Stage 2/3: VM bundle not found at $VM_BUNDLE (pass --vm <path> or --host-only)"
  exit 0
fi

if [ ! -x "$VISOR_BIN" ]; then
  echo "==> Building visor binary..."
  ./scripts/build.sh
fi

echo "==> Stage 2/3: Disposable APFS CoW clone of $(basename "$VM_BUNDLE") (read-only on source)"
CLONE_DIR="$TMPDIR_3D/vm"
mkdir -p "$CLONE_DIR"
cp -c "$VM_BUNDLE/disk.img" "$CLONE_DIR/disk.img"
cp -c "$VM_BUNDLE/vars.fd" "$CLONE_DIR/vars.fd"
cp "$VM_BUNDLE/config.json" "$CLONE_DIR/config.json"

FW_PATH=""
for cand in "$HOME/Visor/AAVMF_CODE.fd" "$HOME/Visor/AAVMF_CODE.ms.fd" "$root/work/aavmf/usr/share/AAVMF/AAVMF_CODE.fd" "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"; do
  if [ -f "$cand" ]; then
    FW_PATH="$cand"
    break
  fi
done
if [ -z "$FW_PATH" ]; then
  echo "error: no UEFI AAVMF firmware found" >&2
  exit 1
fi

python3 - "$CLONE_DIR" "$VISOR_BIN" "$FW_PATH" "$MODE" "$TMPDIR_3D" "$VIRGL_LIB" <<'PY'
import json, os, re, select, socket, subprocess, sys, time, zlib, struct

clone_dir, visor_bin, fw_path, mode, tmp_dir, virgl_lib = sys.argv[1:7]

cfg_path = os.path.join(clone_dir, "config.json")
cfg = json.load(open(cfg_path))
cfg["cdrom_path"] = ""
cfg["share_dir"] = ""
cfg["fw_path"] = fw_path
cfg["gpu_3d"] = True
cfg["gui"] = True
cfg["ramfb"] = False
json.dump(cfg, open(cfg_path, "w"), indent=2)

def ctl(port, obj, timeout=10.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.sendall((json.dumps(obj) + "\n").encode())
    chunks = []
    while True:
        b = s.recv(65536)
        if not b:
            break
        chunks.append(b)
        if b.endswith(b"\n"):
            break
    s.close()
    return json.loads(b"".join(chunks).decode(errors="replace"))

def png_nonzero_bytes(path):
    raw = open(path, "rb").read()
    assert raw[:8] == b"\x89PNG\r\n\x1a\n", f"invalid PNG: {path}"
    pos = 8
    idat = bytearray()
    w = h = 0
    while pos + 8 <= len(raw):
        ln = struct.unpack(">I", raw[pos:pos+4])[0]
        typ = raw[pos+4:pos+8]
        data = raw[pos+8:pos+8+ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h = struct.unpack(">II", data[:8])
        elif typ == b"IDAT":
            idat.extend(data)
    dec = zlib.decompress(bytes(idat))
    # Count non-zero RGB bytes across sampled rows
    stride = 1 + w * 4
    nz = 0
    for y in range(0, h, max(1, h // 64)):
        row = dec[y * stride + 1 : y * stride + stride]
        for i in range(0, len(row), 16):
            if row[i] or row[i+1] or row[i+2]:
                nz += 1
    return w, h, nz, raw

env = os.environ.copy()
env["VISOR_VIRGL_DIR"] = virgl_lib

t0 = time.monotonic()
proc = subprocess.Popen(
    [visor_bin, "run", clone_dir],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0, env=env
)
fd = proc.stdout.fileno()
os.set_blocking(fd, False)

try:
    port = None
    buf = ""
    grub_ready = False
    desktop_3d = False

    # Wait for GRUB menu
    while time.monotonic() - t0 < 25.0:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            chunk = os.read(fd, 16384).decode(errors="replace")
            if not chunk:
                break
            buf += chunk
            if port is None:
                m = re.search(r"control server listening on 127\.0\.0\.1:(\d+)", buf)
                if m:
                    port = int(m.group(1))
            if "highlighted entry" in buf:
                grub_ready = True
                break

    assert port is not None, "control server port never appeared"
    assert grub_ready, "GRUB menu did not appear within 25s"
    print(f"  [+{time.monotonic()-t0:.2f}s] GRUB menu ready (ctl port {port})", flush=True)

    # Stage 2: GRUB arrow-key burst + visor-ui Metal present verification
    s0 = ctl(port, {"cmd": "Stats"})
    shot1 = os.path.join(tmp_dir, "grub1.png")
    r1 = ctl(port, {"cmd": "Screenshot", "path": shot1})
    assert r1.get("ok"), f"grub screenshot 1 failed: {r1}"
    w1, h1, nz1, raw1 = png_nonzero_bytes(shot1)
    assert nz1 > 0, "GRUB screenshot 1 is completely black"

    t_key = time.monotonic()
    ctl(port, {"cmd": "Key", "code": 125, "down": True})
    time.sleep(0.03)
    ctl(port, {"cmd": "Key", "code": 125, "down": False})

    flushes_ok = False
    presents_ok = False
    s1 = s0
    while time.monotonic() - t_key < 2.0:
        s1 = ctl(port, {"cmd": "Stats"})
        if s1["gpu_flushes"] > s0["gpu_flushes"] + 50:
            flushes_ok = True
        if s1["ui_presents"] > s0["ui_presents"]:
            presents_ok = True
        if flushes_ok and presents_ok and (time.monotonic() - t_key) > 0.2:
            break
        time.sleep(0.02)

    dt_ms = (time.monotonic() - t_key) * 1000.0
    shot2 = os.path.join(tmp_dir, "grub2.png")
    r2 = ctl(port, {"cmd": "Screenshot", "path": shot2})
    assert r2.get("ok"), f"grub screenshot 2 failed: {r2}"
    _, _, nz2, raw2 = png_nonzero_bytes(shot2)
    assert flushes_ok, f"GRUB flushes did not advance after Down Arrow: {s0['gpu_flushes']} -> {s1['gpu_flushes']}"
    assert presents_ok, f"visor-ui ui_presents did not advance: {s0['ui_presents']} -> {s1['ui_presents']}"
    assert s1["ui_dropped_drawables"] == 0, f"visor-ui dropped {s1['ui_dropped_drawables']} drawables during GRUB"
    assert nz2 > 0 and raw1 != raw2, "GRUB screenshot did not visually change after Down Arrow"
    print(f"  PASS Stage 2 (GRUB): redraw in {dt_ms:.0f} ms (flushes +{s1['gpu_flushes']-s0['gpu_flushes']}, "
          f"ui_presents +{s1['ui_presents']-s0['ui_presents']}, dropped={s1['ui_dropped_drawables']}, pixels changed)",
          flush=True)

    if mode == "grub":
        sys.exit(0)

    # Press Up Arrow back to default Fedora entry and Enter to boot
    ctl(port, {"cmd": "Key", "code": 126, "down": True})
    time.sleep(0.03)
    ctl(port, {"cmd": "Key", "code": 126, "down": False})
    time.sleep(0.15)
    ctl(port, {"cmd": "Key", "code": 36, "down": True})
    time.sleep(0.03)
    ctl(port, {"cmd": "Key", "code": 36, "down": False})

    # Stage 3: Wait for live 3D scanout on Fedora desktop
    t_boot = time.monotonic()
    while time.monotonic() - t_boot < 45.0:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            chunk = os.read(fd, 32768).decode(errors="replace")
            if not chunk:
                break
            buf += chunk
        st = ctl(port, {"cmd": "Stats"})
        if "3d scanout active" in buf and st.get("gpu_3d") and st.get("ui_presents", 0) > s1["ui_presents"] + 3:
            desktop_3d = True
            break

    assert desktop_3d, f"Fedora 3D desktop scanout did not become active within 45s (last stats: {st})"
    # Let greeter finish initial paint (1s) and verify live 3D screenshot + zero GPU errors
    time.sleep(1.5)
    st_desk = ctl(port, {"cmd": "Stats"})
    shot_desk = os.path.join(tmp_dir, "desktop3d.png")
    rd = ctl(port, {"cmd": "Screenshot", "path": shot_desk})
    assert rd.get("ok"), f"desktop 3D screenshot failed: {rd}"
    wd, hd, nzd, _ = png_nonzero_bytes(shot_desk)
    assert nzd > 10, f"Fedora 3D desktop screenshot appears black (nonzero_samples={nzd})"
    assert st_desk["pending_gpu_fences"] == 0, f"stuck pending_gpu_fences={st_desk['pending_gpu_fences']}"
    assert "virtio_gpu" not in buf or "*ERROR*" not in buf, "virtio_gpu *ERROR* seen in guest kernel log"

    # Host RSS & open FD sanity check
    rss_kb = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(proc.pid)]).decode().strip() or "0")
    fd_cnt = len(subprocess.check_output(["lsof", "-p", str(proc.pid)]).decode().splitlines())
    print(f"  PASS Stage 3 (Fedora 3D desktop): {wd}x{hd} nonzero_samples={nzd}, "
          f"ui_presents={st_desk['ui_presents']}, dropped={st_desk['ui_dropped_drawables']}, "
          f"pending_fences={st_desk['pending_gpu_fences']}, rss={rss_kb//1024} MiB, fds={fd_cnt}, "
          f"diag=[{st_desk['gpu_diag']}]", flush=True)

    # Clean ACPI shutdown
    ctl(port, {"cmd": "Shutdown"})
finally:
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except Exception:
        proc.kill()
PY

echo "==> All 3D verification stages passed!"
