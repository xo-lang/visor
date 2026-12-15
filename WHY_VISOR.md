# Why Visor?

How **Visor** compares to Docker Desktop, Linux microVM tools, and desktop hypervisors on Apple Silicon, including where Visor wins and where other tools are still the better fit.

## Quick Comparison (macOS Apple Silicon)

| Capability | **Visor** | Docker Desktop | OrbStack | Lima / Colima | Apple `container` | Parallels / VMware Fusion | UTM / QEMU |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Per-sandbox hardware VM isolation** | Yes (1 VM per sandbox) | No (1 shared Linux VM) | No (1 shared Linux VM) | 1 VM per instance (shared within instance) | Yes (1 VM per container) | Manual per VM | Manual per VM |
| **Built-in domain egress firewall (`--net-allow`)** | Yes (airgapped by default; built-in NAT) | Business tier only (`containersProxy` HTTP/SOCKS/PAC); custom proxy on Free | No | No | No (needs custom proxy/routing) | No | No |
| **Disposable APFS CoW workspace (`--copy`)** | Yes (1 flag, instant) | No | No | No | No | Manual snapshot | Manual snapshot |
| **Windows 11 ARM64 Desktop (Secure Boot + vTPM 2.0)** | Yes (2D Retina + experimental DX11/12 via Neptune/DXMT + native ARM64 vkd3d-proton, zero bypasses) | No | No | No | No | Yes (with 3D DX11) | Yes (experimental DX11/12 via DXMT/D3DMetal) |
| **Linux ARM64 (UEFI & Direct Kernel Boot)** | Yes (~0.5–0.7 s cached sandbox; ~1.6 s full ISO) | Containers only | Yes (shared kernel) | Yes | Containers (requires macOS 26+) | Yes | Yes |
| **Always-on background daemon** | None (0 MB RAM / 0% CPU when not running) | VM runs while open (Resource Saver pauses idle VM) | Lightweight background VM | Instance VM runs until stopped | `apiserver` `launchd` daemon | Helper services | None |
| **Size & license** | 8.5 MB CLI / 27.6 MB full `Visor.app` zip (13 MB `bin/visor`); MIT | ~700 MB DMG (~1.5–1.8 GB app); Commercial limits | Commercial (free personal use; $8/mo Pro) | Apache-2.0 (Lima) / MIT (Colima) | Apache-2.0 | Parallels: Paid; Fusion Pro: Free (Proprietary) | 290.5 MB DMG (~800 MB–1 GB app); Apache-2.0 / GPLv2 |
| **OCI / `docker compose` ecosystem** | No | Yes | Yes | Yes | OCI (no Compose) | No | No |
| **3D Graphics (Linux & Windows)** | Linux: VirGL (GLES 3.0) + Venus Vulkan 1.4 / Zink OpenGL 4.6 (KosmicKrisp); Windows: experimental DX11 (DXMT) + native ARM64 DX12 (`vkd3d-proton` → KosmicKrisp, zero Rosetta) | No | No | No | No | Yes (DirectX 11) | Linux: VirGL + Venus Vulkan 1.3 (MoltenVK) / Core OpenGL 4.1; Windows: experimental DX11 (DXMT) + DX12 (D3DMetal via Rosetta) |
| **Full `x86_64` OS emulation** | No (ARM64 + Win11 Prism) | Rosetta (Linux) | Rosetta (Linux) | Rosetta (Linux) | Rosetta (Linux) | No (ARM64 + Prism) | Yes (QEMU TCG) |

---

## 1. Visor vs. Docker Desktop / Colima / Lima

- **True per-sandbox hardware boundary (no shared Linux kernel):** Docker Desktop puts every container inside a single shared Linux VM kernel (Colima shares one VM per profile, and Lima shares one VM across containers within a Lima instance). A container breakout or kernel exploit inside one untrusted AI coding agent exposes everything else inside that VM. Visor gives **each sandbox its own isolated `Hypervisor.framework` VM, kernel, and memory space**.
- **Built-in domain egress firewall (`--net none` / `--net-allow`):** Restricting container egress is not included in Docker Desktop's free tier (nor in Colima/Lima), where locking down outbound traffic typically requires maintaining your own proxy or `iptables` rules (Docker Desktop Business adds "Air-gapped containers" via HTTP/SOCKS/PAC proxy configuration). Visor sandboxes are **airgapped by default** (`--net none` removes the virtual NIC entirely) and enforce exact or wildcard domain allowlists (`--net-allow github.com,registry.npmjs.org`) directly in Visor's pure-Xo userspace NAT router. Because `net/nat.xo` answers DNS itself, returns DNS `REFUSED` for disallowed names, and only permits TCP/UDP to IPs resolved from allowed domains (while checking `deny_hosts`), it **limits** data exfiltration by blocking arbitrary direct-IP egress and DNS queries to unapproved domains. Caveat: if an allowed domain shares a multi-tenant CDN or cloud IP, other domains hosted on that resolved IP are reachable during that session, so use `--net none` when strict zero-exfiltration guarantees are required.
- **No background daemon or idle VM:** Docker Desktop runs a background Linux VM while the app is open (though its Resource Saver pauses the VM after idle periods and wakes in a few seconds), and Colima/Lima keep their instance VM running until stopped. Visor has **no always-on daemon**: when nothing is running, it consumes **0 MB RAM and 0% CPU**, while cached ephemeral sandboxes complete end-to-end in **~0.48 s (Alpine)** or **~0.73 s (Debian)**, full live Alpine ISO boots reach login in **~1.6 s**, and persistent named sandboxes run commands via `visor sandbox exec` in **~15 ms** (3-run means on Apple M5 Ultra; see [sandbox-benchmarks.md](knowledgebase/infrastructure/sandbox-benchmarks.md) for commands, machine details, and per-run timings).
- **Instant disposable workspace copies (`--copy`):** One flag APFS-clones your project folder via `cp -cR` so an agent can edit, compile, or run destructive commands without ever touching your host git working tree.
- **Small MIT open-source download:** In `v0.3.53`, the CLI release (`visor-v0.3.53-darwin-arm64.tar.gz`) is **8.5 MB** (`13 MB` `bin/visor`), and the full `Visor.app` bundle (`Visor-v0.3.53-darwin-arm64.zip`) is **27.6 MB** including bundled VirGL/ANGLE/KosmicKrisp/DXMT 3D libraries, Windows and Linux guest agents, and `visor-sandboxd`—with no commercial seat limits or account logins.

---

## 2. Visor vs. MicroVM Solutions (Firecracker, Apple `container`, OrbStack, Lima)

- **Firecracker** requires Linux KVM and does not run on macOS.
- **Apple `container` (`apple/container`)** runs 1 micro-VM per container on macOS 26+ (Apple Silicon), while **OrbStack** runs containers and Linux machines inside 1 shared lightweight Linux VM (does not isolate per container), and **Lima** isolates per VM instance. All three target Linux workloads only. **Visor** (`8.5 MB` CLI / `27.6 MB` full `Visor.app`) runs **Windows 11 ARM64 desktops** (Secure Boot + pure-Xo vTPM 2.0 + CoreAudio + bidirectional clipboard + experimental Metal-backed DX11), **Linux ARM64 desktops & servers** (with Metal-backed 3D acceleration), *and* **airgapped AI-agent microVM sandboxes**.
- **Transparent, memory-safe Xo stack:** Roughly **~76% of Visor's codebase is Xo** (76.3% by lines: 37,792 of 49,499 lines across `.xo`/`.c`/`.m`/`.h`; 75.5% by bytes). Note that GitHub's repository language bar currently shows Objective-C, C, and Shell only because GitHub Linguist does not recognize `.xo` source files yet. Keeping the VMM, VirtIO devices, vTPM 2.0, and userspace NAT in memory-safe Xo provides built-in domain egress filtering, zero-copy IOSurface Metal scanout, sparse snapshots, and scripted `--control-addr` automation with only the standard `com.apple.security.hypervisor` entitlement.

---

## 3. Visor vs. Parallels / VMware Fusion / UTM

- **vs. Parallels Desktop & VMware Fusion:** Visor is MIT open-source, lightweight (`8.5 MB` CLI / `27.6 MB` full `Visor.app`), free of background helper services, and built for scripted CLI/agent isolation (`visor sandbox`, `visor vm`, `--control-addr`), while also providing Metal-backed Linux 3D and experimental Windows DX11. (VMware Fusion Pro is now free for personal and commercial use under Broadcom, while Parallels Desktop remains paid subscription software; both remain closed-source.)
- **vs. UTM (v5.0) & QEMU:**
  - **Footprint & architecture:** Visor is purpose-built for Apple Silicon in ~49.5K lines of primarily memory-safe, zero-GC Xo (`8.5 MB` CLI / `27.6 MB` full `Visor.app` zip), with native `visor sandbox` isolation, pure-Xo domain egress filtering, and APFS CoW workflows built in. UTM `v5.0.9-2` ships a `290.5 MB` DMG (~800 MB–1 GB unpacked; ~10.5× larger than full `Visor.app`, ~34× larger than the Visor CLI) wrapping QEMU's 2M+ lines of C, SPICE, and Apple Virtualization.framework.
  - **Unified Metal 3D stack:** Visor runs a single unified, 100% open-source native `arm64` Metal graphics stack across Linux and Windows with zero-copy IOSurface scanouts and zero Rosetta: **VirGL** (ANGLE → Metal, OpenGL ES 3.0), **Venus Vulkan 1.4 & Zink OpenGL 4.6** via patched **KosmicKrisp** on macOS 26+ Metal 4 (adding `geometryShader`, `VK_EXT_transform_feedback`, `R32G32B32` uniform texel buffer emulation, and single-texel buffer alignment on Apple Silicon, with MoltenVK/ANGLE fallback on macOS 15), **Windows 11 DirectX 11 / DXGI** via **Neptune + DXMT** (including shared-texture zero-init fixes for Windows Direct2D text), and experimental **native ARM64 DirectX 12** via **Neptune + `vkd3d-proton` → KosmicKrisp** (zero-copy POSIX SHM presentation into DXMT/DWM, zero Rosetta, zero proprietary Apple D3DMetal). By contrast, UTM v5.0 splits Linux 3D between a separate deprecated Apple Core OpenGL 4.1 backend (which does not support Vulkan or DirectX) and Venus Vulkan 1.3 (MoltenVK, where UTM v5.0 notes Linux desktop rendering in Vulkan does not work due to missing indirect-draw geometry shader support), and relies on Apple's proprietary `x86_64`-only D3DMetal under Rosetta for DirectX 12.
  - **Where UTM v5.0 leads:** Apple's **D3DMetal** DirectX 12 compatibility (for titles needing D3DMetal's proprietary DXIL compiler), **USB device passthrough** (including 10 Gbps SSDs), **multiple displays** and **120Hz ProMotion** refresh matching, a GUI **Snapshots** tab, **macOS guests**, **iOS/iPadOS** support, and full-system software emulation (`x86_64`, `riscv64`, `ppc`).

---

## When to Use Another Tool Instead

Visor is intentionally focused and does not try to replace every tool:

- **Use Docker / OrbStack / Lima / Apple `container`** when you need `docker compose`, `Dockerfile` builds, or pulling OCI container images like `postgres:16` or `redis:7`.
- **Use Parallels or VMware Fusion** when you need mature, commercially supported **DirectX 11** gaming or CAD inside Windows on Apple Silicon (neither supports DirectX 12 on Apple Silicon).
- **Use UTM (v5.0) / QEMU** when you need experimental **DirectX 12** (D3DMetal via Rosetta), **USB device passthrough**, **multi-display / 120Hz ProMotion**, **macOS guests**, **iOS/iPadOS**, or full-system software emulation of **non-ARM64 operating systems** (`x86_64`, `riscv64`, `ppc`).

---

## Summary

Choose **Visor** when you want a **small, zero-daemon, MIT-licensed native macOS app** on Apple Silicon that gives you both:
1. A fast, memory-efficient **Windows 11 ARM64 & Linux ARM64 desktop VM**, and
2. **Hardware-isolated, airgapped-by-default AI-agent sandboxes** with built-in domain egress filtering and disposable APFS CoW workspaces.
