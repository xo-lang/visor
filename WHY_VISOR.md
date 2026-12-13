# Why Visor?

How **Visor** compares to Docker Desktop, Linux microVM tools, and desktop hypervisors on Apple Silicon — including where Visor wins and where other tools are still the better choice.

## Quick Comparison (macOS Apple Silicon)

| Capability | **Visor** | Docker Desktop / Colima | OrbStack / Lima / Apple `container` | Parallels / VMware Fusion | UTM / QEMU |
| --- | --- | --- | --- | --- | --- |
| **Per-sandbox hardware VM isolation** | Yes (1 VM per sandbox) | No (1 shared Linux VM kernel) | Yes / Varies | Manual | Manual |
| **Built-in domain egress firewall (`--net-allow`)** | Yes (airgapped by default) | No (needs custom proxy/iptables) | No | No | No |
| **Disposable APFS CoW workspace (`--copy`)** | Yes (1 flag, instant) | No | No | Manual snapshot | Manual |
| **Windows 11 ARM64 Desktop (Secure Boot + vTPM 2.0)** | Yes (2D Retina, zero bypasses) | No | No | Yes (with 3D) | Yes (slower / QEMU) |
| **Linux ARM64 (UEFI & Direct Kernel Boot)** | Yes (~1 s boot) | Containers only | Yes | Yes | Yes |
| **Always-on background daemon** | None (0% idle CPU / 0 MB RAM) | Yes (heavy VM daemon) | Yes (light daemon) | Optional / helper services | None |
| **App size & license** | ~6 MB · MIT Open Source | ~1.5 GB · Commercial limits | Closed / OSS mix | Commercial / Proprietary | ~300+ MB · Apache/GPL |
| **OCI / `docker compose` ecosystem** | No | Yes | Yes | No | No |
| **3D DirectX Gaming / CAD** | No (2D Retina only) | No | No | Yes | Limited |
| **Full `x86_64` OS emulation** | No (ARM64 + Win11 Prism) | Rosetta (Linux) | Rosetta (Linux) | No (ARM64 + Prism) | Yes (QEMU TCG) |

---

## 1. Visor vs. Docker Desktop / Colima / Lima

- **True per-sandbox hardware boundary (no shared Linux kernel):** Docker on macOS puts *every* container inside a single shared Linux VM kernel. A container breakout or kernel bug in one untrusted AI coding agent exposes everything else running in Docker. Visor gives **each sandbox its own isolated `Hypervisor.framework` VM, kernel, and memory space**.
- **Built-in domain egress firewall (`--net none` / `--net-allow`):** Docker has no native domain allowlist — restricting outbound traffic requires maintaining custom proxies (`iptables` + Squid/Envoy). Visor sandboxes are **airgapped by default** and enforce exact or wildcard domain allowlists (`--net-allow github.com,registry.npmjs.org`) natively in Visor's pure-Xo userspace NAT router, stopping prompt-injected agents from exfiltrating source code or credentials.
- **Zero background daemon & zero idle battery drain:** Docker Desktop keeps a multi-GB Linux VM and daemon running all day. Visor has **no always-on daemon** — when nothing is running, it uses **0 MB RAM and 0% CPU**, while still cold-booting ephemeral sandboxes in ~1 second and running persistent `exec` commands in ~15 ms.
- **Instant disposable workspace copies (`--copy`):** One flag APFS-clones your project folder in milliseconds so an agent can make destructive changes or run untrusted scripts without ever touching your real git working tree.
- **6 MB MIT open-source app:** No multi-GB install, account login, or commercial seat licensing.

---

## 2. Visor vs. MicroVM Solutions (Firecracker, Apple `container`, OrbStack, Lima)

- **Firecracker** requires Linux KVM and does not run on macOS.
- **Apple `container`, OrbStack, and Lima** target Linux only. **Visor is one 6 MB app** that runs **Windows 11 ARM64 desktops** (Secure Boot + pure-Xo vTPM 2.0 + CoreAudio + bidirectional clipboard), **Linux ARM64 desktops & servers**, *and* **airgapped AI-agent microVM sandboxes**.
- **Full stack visibility in memory-safe Xo:** Because Visor implements its VMM, VirtIO devices, and userspace NAT in ~86% **Xo** rather than delegating networking and devices to opaque black-box frameworks, it provides domain-level egress filtering, zero-copy unified-memory Metal scanout, sparse snapshots, and scripted `--control-addr` automation with zero restricted macOS entitlements.

---

## 3. Visor vs. Parallels / VMware Fusion / UTM

- **vs. Parallels & VMware Fusion:** Free, MIT open-source, ~6 MB, zero background bloat, and built-in scriptable CLI/sandbox automation (`visor sandbox`, `visor vm`, `--control-addr`).
- **vs. UTM & QEMU:** Purpose-built for Apple Silicon in memory-safe, zero-GC Xo (tens of thousands of lines instead of QEMU's millions of lines of C), with native `visor sandbox` isolation, pure-Xo egress filtering, and APFS CoW workflows built in.

---

## When to Use Another Tool Instead

Visor is intentionally focused and does not try to replace every tool:

- **Use Docker / OrbStack** when you need `docker compose`, `Dockerfile` builds, or pulling OCI container images like `postgres:16` or `redis:7`.
- **Use Parallels or VMware Fusion** when you need hardware **3D DirectX 11/12 gaming or CAD** inside Windows.
- **Use UTM / QEMU** when you need full-system software emulation of **non-ARM64 operating systems** (`x86_64`, `riscv64`, `ppc`).

---

## Summary

Choose **Visor** when you want a **tiny, zero-daemon, MIT-licensed native macOS app** on Apple Silicon that gives you both:
1. A fast, memory-efficient **Windows 11 ARM64 & Linux ARM64 desktop VM**, and
2. **Hardware-isolated, airgapped-by-default AI-agent sandboxes** with built-in domain egress filtering and disposable APFS CoW workspaces.
