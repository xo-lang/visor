# Why Visor?

How **Visor** compares to Docker Desktop, Linux microVM tools, and desktop hypervisors on Apple Silicon, including where Visor wins and where other tools are still the better fit.

## Quick Comparison (macOS Apple Silicon)

| Capability | **Visor** | Docker Desktop | OrbStack | Lima / Colima | Apple `container` | Parallels / VMware Fusion | UTM / QEMU |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **Per-sandbox hardware VM isolation** | Yes (1 VM per sandbox) | No (1 shared Linux VM) | No (1 shared Linux VM) | 1 VM per instance (shared within instance) | Yes (1 VM per container) | Manual per VM | Manual per VM |
| **Built-in domain egress firewall (`--net-allow`)** | Yes (airgapped by default; built-in NAT) | Business tier only (`containersProxy` HTTP/SOCKS/PAC); custom proxy on Free | No | No | No (needs custom proxy/routing) | No | No |
| **Disposable APFS CoW workspace (`--copy`)** | Yes (1 flag, instant) | No | No | No | No | Manual snapshot | Manual snapshot |
| **Windows 11 ARM64 Desktop (Secure Boot + vTPM 2.0)** | Yes (2D Retina, zero bypasses) | No | No | No | No | Yes (with 3D DX11) | Yes (experimental 3D) |
| **Linux ARM64 (UEFI & Direct Kernel Boot)** | Yes (~0.5–0.7 s cached sandbox; ~1.6 s full ISO) | Containers only | Yes (shared kernel) | Yes | Containers (requires macOS 26+) | Yes | Yes |
| **Always-on background daemon** | None (0 MB RAM / 0% CPU when not running) | VM runs while open (Resource Saver pauses idle VM) | Lightweight background VM | Instance VM runs until stopped | `apiserver` `launchd` daemon | Helper services | None |
| **Size & license** | ~6 MB download (9.2 MiB `bin/visor`, ~16 MB `Visor.app` unpacked); MIT | ~700 MB DMG (~1.5–1.8 GB app); Commercial limits | Commercial (free personal use; $8/mo Pro) | Apache-2.0 (Lima) / MIT (Colima) | Apache-2.0 | Parallels: Paid; Fusion Pro: Free (Proprietary) | ~300–350 MB; Apache-2.0 / GPLv2 |
| **OCI / `docker compose` ecosystem** | No | Yes | Yes | Yes | OCI (no Compose) | No | No |
| **3D DirectX Gaming / CAD** | No (2D Retina only) | No | No | No | No | Yes (DirectX 11) | Experimental (DX11/12 via DXMT/D3DMetal) |
| **Full `x86_64` OS emulation** | No (ARM64 + Win11 Prism) | Rosetta (Linux) | Rosetta (Linux) | Rosetta (Linux) | Rosetta (Linux) | No (ARM64 + Prism) | Yes (QEMU TCG) |

---

## 1. Visor vs. Docker Desktop / Colima / Lima

- **True per-sandbox hardware boundary (no shared Linux kernel):** Docker Desktop puts every container inside a single shared Linux VM kernel (Colima shares one VM per profile, and Lima shares one VM across containers within a Lima instance). A container breakout or kernel exploit inside one untrusted AI coding agent exposes everything else inside that VM. Visor gives **each sandbox its own isolated `Hypervisor.framework` VM, kernel, and memory space**.
- **Built-in domain egress firewall (`--net none` / `--net-allow`):** Restricting container egress is not included in Docker Desktop's free tier (nor in Colima/Lima), where locking down outbound traffic typically requires maintaining your own proxy or `iptables` rules (Docker Desktop Business adds "Air-gapped containers" via HTTP/SOCKS/PAC proxy configuration). Visor sandboxes are **airgapped by default** (`--net none` removes the virtual NIC entirely) and enforce exact or wildcard domain allowlists (`--net-allow github.com,registry.npmjs.org`) directly in Visor's pure-Xo userspace NAT router. Because `net/nat.xo` answers DNS itself, returns DNS `REFUSED` for disallowed names, and only permits TCP/UDP to IPs resolved from allowed domains (while checking `deny_hosts`), it **limits** data exfiltration by blocking arbitrary direct-IP egress and DNS queries to unapproved domains. Caveat: if an allowed domain shares a multi-tenant CDN or cloud IP, other domains hosted on that resolved IP are reachable during that session, so use `--net none` when strict zero-exfiltration guarantees are required.
- **No background daemon or idle VM:** Docker Desktop runs a background Linux VM while the app is open (though its Resource Saver pauses the VM after idle periods and wakes in a few seconds), and Colima/Lima keep their instance VM running until stopped. Visor has **no always-on daemon**: when nothing is running, it consumes **0 MB RAM and 0% CPU**, while cached ephemeral sandboxes complete end-to-end in **~0.48 s (Alpine)** or **~0.73 s (Debian)**, full live Alpine ISO boots reach login in **~1.6 s**, and persistent named sandboxes run commands via `visor sandbox exec` in **~15 ms** (3-run means on Apple M5 Ultra; see [sandbox-benchmarks.md](knowledgebase/infrastructure/sandbox-benchmarks.md) for commands, machine details, and per-run timings).
- **Instant disposable workspace copies (`--copy`):** One flag APFS-clones your project folder via `cp -cR` so an agent can edit, compile, or run destructive commands without ever touching your host git working tree.
- **~6 MB MIT open-source download:** Both `Visor-v0.2.0-darwin-arm64.zip` (5.95 MB) and `visor-v0.2.0-darwin-arm64.tar.gz` (5.96 MB) unpack to a 9.2 MiB `bin/visor` binary (and ~16 MB `Visor.app` bundle including Windows and Linux guest agents) with no commercial seat limits or account logins.

---

## 2. Visor vs. MicroVM Solutions (Firecracker, Apple `container`, OrbStack, Lima)

- **Firecracker** requires Linux KVM and does not run on macOS.
- **Apple `container` (`apple/container`)** runs 1 micro-VM per container on macOS 26+ (Apple Silicon), while **OrbStack** runs containers and Linux machines inside 1 shared lightweight Linux VM (does not isolate per container), and **Lima** isolates per VM instance. All three target Linux workloads only. **Visor** (`~6 MB` download / `~16 MB` `Visor.app`) runs **Windows 11 ARM64 desktops** (Secure Boot + pure-Xo vTPM 2.0 + CoreAudio + bidirectional clipboard), **Linux ARM64 desktops & servers**, *and* **airgapped AI-agent microVM sandboxes**.
- **Transparent, memory-safe Xo stack:** Roughly **~83% of Visor's codebase is Xo** (83.6% by lines: 22,703 of 27,170 lines across `.xo`/`.c`/`.m`/`.h`; 83.0% by bytes). Note that GitHub's repository language bar currently shows Objective-C (~65%), C (~26%), and Shell (~9%) only because GitHub Linguist does not recognize `.xo` source files yet. Keeping the VMM, VirtIO devices, vTPM 2.0, and userspace NAT in memory-safe Xo provides built-in domain egress filtering, zero-copy Metal scanout, sparse snapshots, and scripted `--control-addr` automation with only the standard `com.apple.security.hypervisor` entitlement.

---

## 3. Visor vs. Parallels / VMware Fusion / UTM

- **vs. Parallels Desktop & VMware Fusion:** Visor is MIT open-source, lightweight (~6 MB download), free of background helper services, and built for scripted CLI/agent isolation (`visor sandbox`, `visor vm`, `--control-addr`). (VMware Fusion Pro is now free for personal and commercial use under Broadcom, while Parallels Desktop remains paid subscription software; both remain closed-source.)
- **vs. UTM & QEMU:** Purpose-built for Apple Silicon in memory-safe, zero-GC Xo (tens of thousands of lines rather than QEMU's millions of lines of C), with native `visor sandbox` isolation, pure-Xo domain egress filtering, and APFS CoW workflows built in.

---

## When to Use Another Tool Instead

Visor is intentionally focused and does not try to replace every tool:

- **Use Docker / OrbStack / Lima / Apple `container`** when you need `docker compose`, `Dockerfile` builds, or pulling OCI container images like `postgres:16` or `redis:7`.
- **Use Parallels or VMware Fusion** when you need hardware **3D DirectX 11** gaming or CAD inside Windows on Apple Silicon (neither supports DirectX 12 on Apple Silicon), or **UTM** for its experimental DirectX 11/12 guest tools.
- **Use UTM / QEMU** when you need full-system software emulation of **non-ARM64 operating systems** (`x86_64`, `riscv64`, `ppc`).

---

## Summary

Choose **Visor** when you want a **small, zero-daemon, MIT-licensed native macOS app** on Apple Silicon that gives you both:
1. A fast, memory-efficient **Windows 11 ARM64 & Linux ARM64 desktop VM**, and
2. **Hardware-isolated, airgapped-by-default AI-agent sandboxes** with built-in domain egress filtering and disposable APFS CoW workspaces.
