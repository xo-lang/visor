#!/bin/bash
# End-to-end guest desktop & browser visual torture harness for Visor (Fedora 45).
#
# Runs on a disposable APFS CoW clone in /tmp (never mutates ~/Visor/*):
#   1. Boots Fedora 45 with 3D GPU (VirGL + Venus) and logs into KDE Plasma Wayland.
#   2. Launches Firefox on a synthetic CSS + WebGL2 torture page testing:
#      - Overflowing tab title fade (WebRender R8 mask-multiply shader)
#      - CSS mask-image: linear-gradient(...) white bar + white text
#      - CSS backdrop-filter: blur() + opacity compositing
#      - WebGL2 solid green + bitwise mix(vec4, vec4, bvec4) subnormal shader -> cyan
#   3. Captures a live 1920x1080 screenshot via Visor's control socket and asserts
#      exact color/anti-corruption invariants across every region.
#   4. Runs glxinfo (VirGL + Zink), vulkaninfo (Venus 1.4), vkcube (Wayland + X11),
#      and verifies zero virtio_gpu/kernel errors in dmesg.
#
# Usage:
#   VISOR_TEST_USER=<user> VISOR_TEST_PASS=<pass> ./scripts/test-guest-apps.sh [--vm <bundle>] [--visor <bin>] [--keep-shot <png>]
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

VM_BUNDLE="${VISOR_TEST_VM:-$HOME/Visor/Linux ARM64 - Fedora.visorvm}"
VISOR_BIN="${VISOR_BIN:-$root/bin/visor}"
VIRGL_LIB="$root/work/virgl/lib"
GUEST_USER="${VISOR_TEST_USER:-}"
GUEST_PASS="${VISOR_TEST_PASS:-}"
KEEP_SHOT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --vm) VM_BUNDLE="$2"; shift 2 ;;
    --visor) VISOR_BIN="$2"; shift 2 ;;
    --keep-shot) KEEP_SHOT="$2"; shift 2 ;;
    *) echo "usage: VISOR_TEST_USER=<user> VISOR_TEST_PASS=<pass> $0 [--vm <bundle>] [--visor <bin>] [--keep-shot <png>]" >&2; exit 2 ;;
  esac
done

if [ -z "$GUEST_USER" ] || [ -z "$GUEST_PASS" ]; then
  echo "error: set VISOR_TEST_USER and VISOR_TEST_PASS for guest login" >&2
  exit 2
fi

if [ ! -d "$VM_BUNDLE" ]; then
  echo "error: VM bundle not found at $VM_BUNDLE" >&2
  exit 1
fi
if [ ! -f "$VIRGL_LIB/libvirglrenderer.1.dylib" ]; then
  echo "error: $VIRGL_LIB/libvirglrenderer.1.dylib not found; run ./scripts/build-virgl-deps.sh first" >&2
  exit 1
fi
if [ ! -x "$VISOR_BIN" ]; then
  echo "==> Building visor binary..."
  ./scripts/build.sh
fi

FW_PATH=""
for cand in "$HOME/Visor/AAVMF_CODE.ms.fd" "$HOME/Visor/AAVMF_CODE.fd" "$root/work/aavmf/usr/share/AAVMF/AAVMF_CODE.fd" "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"; do
  if [ -f "$cand" ]; then
    FW_PATH="$cand"
    break
  fi
done
if [ -z "$FW_PATH" ]; then
  echo "error: no UEFI AAVMF firmware found" >&2
  exit 1
fi

TMPDIR_APP=$(mktemp -d /tmp/visor-guest-apps.XXXXXX)
trap 'rm -rf "$TMPDIR_APP"' EXIT

echo "==> Guest App Visual Torture Suite: disposable CoW clone of $(basename "$VM_BUNDLE")"
CLONE_DIR="$TMPDIR_APP/vm"
cp -c -R "$VM_BUNDLE" "$CLONE_DIR"

python3 - "$CLONE_DIR" "$VISOR_BIN" "$FW_PATH" "$TMPDIR_APP" "$VIRGL_LIB" "$GUEST_USER" "$GUEST_PASS" "$KEEP_SHOT" <<'PY'
import json, os, re, select, shutil, socket, struct, subprocess, sys, time, zlib

clone_dir, visor_bin, fw_path, tmp_dir, virgl_lib, g_user, g_pass, keep_shot = sys.argv[1:9]

cfg_path = os.path.join(clone_dir, "config.json")
cfg = json.load(open(cfg_path))
cfg["gui"] = False
cfg["gpu_3d"] = True
cfg["ramfb"] = False
cfg["width"] = 1920
cfg["height"] = 1080
cfg["refresh_hz"] = 120
cfg["cdrom_path"] = ""
cfg["share_dir"] = ""
cfg["fw_path"] = fw_path
json.dump(cfg, open(cfg_path, "w"), indent=2)

def ctl(addr, obj, timeout=15.0):
    host, port = addr.split(":")
    with socket.create_connection((host, int(port)), timeout=timeout) as s:
        s.sendall((json.dumps(obj) + "\n").encode())
        chunks = []
        while True:
            b = s.recv(65536)
            if not b:
                break
            chunks.append(b)
            if b.endswith(b"\n"):
                break
        return json.loads(b"".join(chunks).decode(errors="replace"))

def decode_png_rgba(path):
    raw = open(path, "rb").read()
    assert raw[:8] == b"\x89PNG\r\n\x1a\n", f"invalid PNG: {path}"
    pos = 8
    idat = bytearray()
    w = h = bit_depth = color_type = 0
    while pos + 8 <= len(raw):
        ln = struct.unpack(">I", raw[pos:pos+4])[0]
        typ = raw[pos+4:pos+8]
        data = raw[pos+8:pos+8+ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h, bit_depth, color_type = struct.unpack(">IIBB", data[:10])
        elif typ == b"IDAT":
            idat.extend(data)
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG format depth={bit_depth} ct={color_type}"
    bpp = 4 if color_type == 6 else 3
    dec = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(h * w * 4)
    prev = bytearray(stride)
    for y in range(h):
        ftype = dec[y * (stride + 1)]
        row = bytearray(dec[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
        if ftype == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xff
        elif ftype == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xff
        elif ftype == 3:
            for i in range(stride):
                left = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 0xff
        elif ftype == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xff
        prev = row
        dst_off = y * w * 4
        if bpp == 4:
            out[dst_off : dst_off + w * 4] = row
        else:
            for x in range(w):
                out[dst_off + x*4 : dst_off + x*4 + 3] = row[x*3 : x*3 + 3]
                out[dst_off + x*4 + 3] = 255
    return w, h, out

err_log = os.path.join(tmp_dir, "visor.stderr.log")
env = os.environ.copy()
env["VISOR_VIRGL_DIR"] = virgl_lib
ef = open(err_log, "w+b")
proc = subprocess.Popen(
    [visor_bin, "run", clone_dir, "--no-audio"],
    stdin=subprocess.DEVNULL,
    stdout=subprocess.PIPE,
    stderr=ef,
    env=env,
    close_fds=True,
)
fd = proc.stdout.fileno()
ctl_addr = None

def read_until(needles, timeout=120.0):
    buf = b""
    dl = time.time() + timeout
    while time.time() < dl:
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            ch = os.read(fd, 16384)
            if not ch:
                break
            buf += ch
            for n in needles:
                if n in buf:
                    return buf, n
    return buf, None

try:
    t0 = time.monotonic()
    buf, hit = read_until([b"login:"], timeout=120.0)
    ef.flush()
    err_txt = open(err_log, "rb").read()
    m = re.search(rb"control server listening on (127\.0\.0\.1:\d+)", err_txt + buf)
    assert m and hit, "VM failed to reach login prompt or expose control server"
    ctl_addr = m.group(1).decode()
    print(f"  [+{time.monotonic()-t0:.1f}s] Guest booted (ctl={ctl_addr})", flush=True)

    time.sleep(1.0)
    ctl(ctl_addr, {"cmd": "SerialSend", "text": f"{g_user}\r"})
    _, hit = read_until([b"Password:"], timeout=30.0)
    assert hit, "no Password prompt"
    time.sleep(0.2)
    ctl(ctl_addr, {"cmd": "SerialSend", "text": f"{g_pass}\r"})
    _, hit = read_until([b"$ ", b"# "], timeout=30.0)
    assert hit, "serial login failed"

    # Unlock SDDM / KDE Plasma Wayland session
    time.sleep(3.5)
    ctl(ctl_addr, {"cmd": "TypeText", "text": f"{g_pass}\n"})
    time.sleep(9.0)

    # 1. Firefox CSS mask-image + backdrop-filter + WebGL2 torture page
    guest_script = r"""
export XDG_RUNTIME_DIR=/run/user/1000
export WAYLAND_DISPLAY=$(ls /run/user/1000/wayland-* 2>/dev/null | grep -v lock | head -n1 | xargs -r basename)
export DISPLAY=:0
export XAUTHORITY=$(ls /run/user/1000/xauth_* 2>/dev/null | head -n1)

cat > /tmp/visor_torture.html << 'HTMLEOF'
<!doctype html>
<html>
<head>
<title>Sign in successful | Claude — Long Overflowing Tab Title Torture Test</title>
<style>
  html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #202020; color: #fff; font: 36px sans-serif; overflow: hidden; }
  .wrap { padding: 30px; }
  .row { margin-bottom: 24px; }
  .white-bar { width: 500px; height: 48px; background: #ffffff; }
  .mask-bar { width: 500px; height: 48px; background: #ffffff;
              mask-image: linear-gradient(to right, rgba(0,0,0,1) 60%, rgba(0,0,0,0) 100%); }
  .mask-text { width: 560px; white-space: nowrap; overflow: hidden; color: #ffffff;
               mask-image: linear-gradient(to right, black 70%, transparent 100%); }
  .blur-bg { position: relative; width: 400px; height: 64px; background: linear-gradient(to right, #0040ff, #00c0ff); }
  .blur-fg { position: absolute; inset: 8px; background: rgba(255,255,255,0.35); backdrop-filter: blur(8px); }
  canvas { display: block; border: none; }
</style>
</head>
<body>
<div class="wrap">
  <div class="row white-bar"></div>
  <div class="row mask-bar"></div>
  <div class="row mask-text">Masked Text: Sign in successful | Claude</div>
  <div class="row blur-bg"><div class="blur-fg"></div></div>
  <div class="row" style="display:flex;gap:24px;">
    <canvas id="c1" width="160" height="120"></canvas>
    <canvas id="c2" width="160" height="120"></canvas>
  </div>
</div>
<script>
// c1: WebGL2 solid green
{
  const gl = document.getElementById('c1').getContext('webgl2');
  if (gl) { gl.clearColor(0, 1, 0, 1); gl.clear(gl.COLOR_BUFFER_BIT); }
}
// c2: WebGL2 subnormal integer bit-select via mix(vec4, vec4, bvec4) -> solid cyan (0, 255, 255)
{
  const gl = document.getElementById('c2').getContext('webgl2');
  if (gl) {
    const vsSrc = `#version 300 es
      in vec2 p;
      flat out vec4 v;
      void main() {
        vec4 a = vec4(uintBitsToFloat(1u));
        vec4 b = vec4(uintBitsToFloat(0xffffffffu));
        v = mix(b, a, bvec4(true));
        gl_Position = vec4(p, 0.0, 1.0);
      }`;
    const fsSrc = `#version 300 es
      precision highp float;
      flat in vec4 v;
      out vec4 o;
      void main() {
        bool ok = floatBitsToUint(v.x) == 1u;
        o = ok ? vec4(0.0, 1.0, 1.0, 1.0) : vec4(1.0, 0.0, 0.0, 1.0);
      }`;
    const mk = (t, s) => { const sh = gl.createShader(t); gl.shaderSource(sh, s); gl.compileShader(sh); return sh; };
    const pr = gl.createProgram();
    gl.attachShader(pr, mk(gl.VERTEX_SHADER, vsSrc));
    gl.attachShader(pr, mk(gl.FRAGMENT_SHADER, fsSrc));
    gl.linkProgram(pr); gl.useProgram(pr);
    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 3,-1, -1,3]), gl.STATIC_DRAW);
    const loc = gl.getAttribLocation(pr, 'p');
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
}
</script>
</body>
</html>
HTMLEOF

firefox --new-window file:///tmp/visor_torture.html >/tmp/ff_torture.log 2>&1 &
FF_PID=$!
sleep 9
printf '\n__FF_READY__\n'
"""
    ctl(ctl_addr, {"cmd": "SerialSend", "text": guest_script + "\r"})
    _, hit = read_until([b"\n__FF_READY__"], timeout=60.0)
    assert hit, "Firefox torture page did not reach ready marker"

    shot_path = os.path.join(tmp_dir, "firefox_torture.png")
    res = ctl(ctl_addr, {"cmd": "Screenshot", "path": shot_path})
    assert res.get("ok"), f"Screenshot failed: {res}"
    if keep_shot:
        shutil.copyfile(shot_path, keep_shot)

    w, h, rgba = decode_png_rgba(shot_path)
    assert w == 1920 and h == 1080, f"unexpected screenshot dimensions {w}x{h}"

    # Scan full frame for our known torture landmarks:
    # 1. Pure green WebGL2 canvas (c1): R < 15, G > 235, B < 15
    # 2. Pure cyan WebGL2 subnormal mix() canvas (c2): R < 15, G > 235, B > 235
    # 3. Red-corrupted pixels anywhere in Firefox window (R > 160, G < 40, B < 40)
    #    Note: Firefox taskbar icon has an orange/red fox at y > 1020, so scan y in [30..980]
    green_px = 0
    cyan_px = 0
    pure_red_px = 0
    white_px = 0
    mid_gray_fade_px = 0
    blue_blur_px = 0

    for y in range(30, 980):
        row_off = y * w * 4
        for x in range(100, 1820):
            o = row_off + x * 4
            r, g, b = rgba[o], rgba[o+1], rgba[o+2]
            if r < 15 and g > 235 and b < 15:
                green_px += 1
            elif r < 15 and g > 235 and b > 235:
                cyan_px += 1
            elif r > 160 and g < 40 and b < 40:
                pure_red_px += 1
            elif r > 245 and g > 245 and b > 245:
                white_px += 1
            elif 80 <= r <= 190 and abs(r - g) <= 6 and abs(r - b) <= 6:
                mid_gray_fade_px += 1
            elif b > 180 and g > 80 and r < 160:
                blue_blur_px += 1

    print(f"  Firefox pixel scan: green(WebGL2)={green_px} cyan(WebGL2_mix)={cyan_px} "
          f"white(bars/text)={white_px} gray_fade(mask)={mid_gray_fade_px} "
          f"blue_blur={blue_blur_px} bogus_red={pure_red_px}", flush=True)

    assert green_px >= 10000, f"WebGL2 green canvas missing/corrupt (green_px={green_px})"
    assert cyan_px >= 10000, f"WebGL2 subnormal mix() cyan canvas failed (cyan_px={cyan_px}, bogus_red={pure_red_px})"
    assert white_px >= 25000, f"White reference + masked bars missing (white_px={white_px})"
    assert mid_gray_fade_px >= 4000, f"CSS mask-image gradient fade missing (mid_gray_fade_px={mid_gray_fade_px})"
    assert blue_blur_px >= 10000, f"CSS backdrop-filter blur block missing (blue_blur_px={blue_blur_px})"
    assert pure_red_px < 100, f"Detected red corruption in Firefox masked/tab rendering! (pure_red_px={pure_red_px})"
    print("  [PASS] firefox_css_mask_blur_webgl2_torture", flush=True)

    # 2. Close Firefox and run in-guest VirGL + Zink + Venus + vkcube + dmesg checks
    check_cmd = r"""
kill $FF_PID 2>/dev/null || true
sleep 1
echo "=== VIRGL ==="
glxinfo -B | grep -E 'OpenGL renderer|OpenGL version|OpenGL ES profile version'
echo "=== ZINK ==="
MESA_LOADER_DRIVER_OVERRIDE=zink glxinfo -B | grep -E 'OpenGL renderer|OpenGL core profile version|OpenGL ES profile version'
echo "=== VULKAN ==="
vulkaninfo --summary 2>/dev/null | grep -E 'apiVersion|deviceName|driverName' | head -n 6
echo "=== VKCUBE_WL ==="
vkcube --wsi wayland --c 60 >/dev/null 2>&1; echo "vkcube_wl_rc=$?"
echo "=== VKCUBE_X11 ==="
vkcube --wsi xcb --c 60 >/dev/null 2>&1; echo "vkcube_x11_rc=$?"
KLOG=$(journalctl -k -b --no-pager 2>/dev/null | grep -iE 'virtio_gpu.*ERROR|soft lockup|BUG:|Call trace:' | head -n 5)
printf '=== KLOG_BEGIN ===\n%s\n=== KLOG_END ===\n' "$KLOG"
printf '\n__CHECKS_DONE__\n'
"""
    ctl(ctl_addr, {"cmd": "SerialSend", "text": check_cmd + "\r"})
    out_b, hit = read_until([b"\n__CHECKS_DONE__"], timeout=60.0)
    assert hit, "in-guest 3D checks timed out"
    txt = out_b.decode(errors="replace")
    assert "virgl" in txt, f"VirGL renderer missing:\n{txt}"
    assert "4.6" in txt and "zink" in txt.lower(), f"Zink OpenGL 4.6 missing:\n{txt}"
    assert "Venus" in txt and "1.4." in txt, f"Venus Vulkan 1.4 missing:\n{txt}"
    assert "vkcube_wl_rc=0" in txt, f"vkcube Wayland failed:\n{txt}"
    assert "vkcube_x11_rc=0" in txt, f"vkcube X11 failed:\n{txt}"
    klog_sec = txt.split("=== KLOG_BEGIN ===")[-1].split("=== KLOG_END ===")[0].strip()
    assert klog_sec == "", f"Kernel/virtio_gpu errors detected in journal:\n{klog_sec}"
    print("  [PASS] guest_virgl_zink_gl46_venus_vk14_vkcube_dmesg_clean", flush=True)

    ctl(ctl_addr, {"cmd": "SerialSend", "text": "systemctl poweroff -i\r"})
    try:
        proc.wait(timeout=20)
    except subprocess.TimeoutExpired:
        ctl(ctl_addr, {"cmd": "ForceOff"})
        proc.wait(timeout=10)
    print("OK: Guest app visual & 3D torture suite passed!", flush=True)
finally:
    if proc.poll() is None:
        if ctl_addr:
            try: ctl(ctl_addr, {"cmd": "ForceOff"})
            except Exception: pass
        try: proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.terminate()
            proc.wait(timeout=5)
PY
