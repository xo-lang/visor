# <img src="assets/visor-logo.png" height="36" align="absmiddle" alt="Visor logo"> Visor (`xo-lang/visor`)

A fast, memory-efficient **ARM64 virtual machine and airgapped AI-agent sandbox for macOS (Apple Silicon)** supporting **Windows 11 ARM64**, **Linux ARM64**, and **hardware-isolated Linux microVM sandboxes (`visor sandbox`)**, written primarily in [**Xo**](https://github.com/xo-lang/xo) with minimal C and Objective-C shims only where Apple's native ABI requires them.

See [WHY_VISOR.md](WHY_VISOR.md) for how Visor compares to Docker and other microVM/hypervisor tools, [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md) for running AI coding agents (built-in `visor mcp` server vs. `visor sandbox` CLI, interactive TUIs, and host messaging bridges), and [MANUAL.md](MANUAL.md) for the complete user guide and CLI reference.

## Features

- **Hardware-isolated Linux agent sandboxes (`visor sandbox`) & built-in MCP server (`visor mcp`):** Run AI coding agents or untrusted builds inside airgapped-by-default (`--net none`) ARM64 Linux microVMs (`debian` glibc, `alpine` musl, or any custom image) so your Mac's `~/.ssh`, Keychain, and other files are never exposed. Supports scoped `/workspace` mounting (live VirtIO-FS, `--ro`, or disposable APFS CoW `--copy`), opt-in `--net-allow` domain egress filtering, pinned `--host-forward` host-service bridges (including airgapped `host-only` mode), full raw PTY + `SIGWINCH` interactive TUIs (`--tty` / `sandbox shell`), a host-policy-pinned stdio MCP server (`visor mcp`, with optional `--allow-multi` and `--enable-vm-tools` GUI VM automation), sub-second cached ephemeral cold boot (`~0.5–0.7 s`), and `~15 ms` persistent `exec` via a statically linked pure-Xo `linux/arm64` guest daemon (`visor-sandboxd`).
- **Native Apple Silicon virtualization:** Built directly on macOS `Hypervisor.framework` with hardware-backed in-kernel GICv3 (`hv_gic_create`), multi-core SMP (PSCI `CPU_ON` / `SYSTEM_OFF` / `SYSTEM_RESET`), ACPI 2.0, and Flattened Device Tree (FDT).
- **Windows 11 ARM64 & Linux ARM64 guests:**
  - **Windows 11 Pro ARM64** with UEFI Secure Boot (`AAVMF_CODE.ms.fd` + CFI PFlash NVRAM), pure-Xo vTPM 2.0 CRB, and Microsoft-signed `virtio-win` drivers — zero hardware-check bypasses.
  - **Linux ARM64** via standard EDK2 UEFI or **Direct Kernel Boot** (`visor linux`) supporting raw ARM64 `Image`, `Image.gz`, `Image.zst` (pure-Xo Zstandard), Linux EFI `zboot` (`gzip`/`zstd`), and PE32+ UKI `.linux` containers—plus automatic 4-tier ISO bootloader resolution (GRUB2 with `configfile` & `set` vars, UAPI.1 BLS `loader/entries/*.conf`, Syslinux/Extlinux, and generic kernel/initrd fallback).
- **Native macOS VM Library UI & `.visorvm` bundles:** Create, configure, save, clone, reveal, start, and stop portable `~/Visor/<Name>.visorvm` bundles with presets for *Windows 11 ARM64*, *Linux (UEFI)*, and *Linux (Direct Kernel)*.
- **Concurrent multi-VM execution:** Run multiple Windows and Linux VMs (and sandboxes) simultaneously from the same `bin/visor` binary with isolated per-VM processes, `vm.lock` duplicate-run protection, and ephemeral control ports.
- **GUI or headless operation:**
  - **GUI mode:** Native AppKit + Metal `CAMetalLayer` display with zero-copy unified-memory scanout, hardware cursor compositing, aspect-ratio-locked resizing, and native **Edit / VM / Devices / View** menus.
  - **Headless mode:** Zero-window serial console (`--headless`, optional `--no-gpu`) for Linux servers, scripting, and autonomous testing.
- **Full VirtIO & USB device stack:** Async VirtIO-BLK, VirtIO-SCSI CD-ROM, VirtIO-GPU 2D & 3D (EDID 1.4 widescreen, Linux VirGL OpenGL ES 3.0 + Venus Vulkan 1.4 / Zink OpenGL 4.6 via KosmicKrisp, and experimental Windows DX11 via Neptune/DXMT + native ARM64 DX12 via `vkd3d-proton` → KosmicKrisp), pure-Xo userspace NAT VirtIO-Net (`CSUM`/`HOST_TSO4` + host allow/deny policy), VirtIO-FS host folder sharing, VirtIO-Balloon, VirtIO-SND + inbox USB Audio Class 1.0 → macOS CoreAudio, and xHCI USB HID keyboard/tablet + hot-pluggable ISO CD-ROMs.
- **Host ↔ Guest desktop integration:** Single shared Xo codebase compiled for both `darwin/arm64` and `windows/arm64` (`visor-agent.exe`) providing bidirectional clipboard sync, host OpenURL, and a WebDAV/HTTP shared folder bridge.
- **Efficiency & storage:** Sparse APFS disk images, instant APFS `clonefile` Copy-on-Write VM cloning, sparse VM memory snapshots/restore, automatic balloon memory reclamation, and zero-CPU idle auto-freeze.

## Supported Operating Systems

- **Host (macOS):** Apple Silicon (`arm64`) Macs running **macOS 15 (Sequoia) or newer** — including macOS 15 Sequoia, macOS 26 Tahoe, and macOS 27 Golden Gate (`hv_gic_create` requires macOS 15+). Prebuilt Developer ID signed `Visor.app` and CLI releases are available on the [Releases](https://github.com/xo-lang/visor/releases) page.
- **Guests:** **Windows 11 ARM64** (UEFI Secure Boot + vTPM 2.0), **Linux ARM64** (EDK2 UEFI or Direct Kernel Boot — Debian, Alpine, Ubuntu, Fedora, or custom ARM64 kernels/images), and **Linux ARM64 microVM sandboxes** (`visor sandbox`).

## Quick Start

Building from source requires an Apple Silicon Mac running **macOS 15+**, Xcode Command Line Tools (`clang`), and [**Xo**](https://github.com/xo-lang/xo) (`>= 0.61.0`).

```sh
# Build bin/visor, bin/visor-ui, bin/visor-agent.exe, and bin/visor-sandboxd
./scripts/build.sh

# Run a command inside an airgapped Linux ARM64 microVM sandbox (mounts current dir at /workspace)
./bin/visor sandbox --dir . -- /bin/bash -c "uname -a && ls /workspace"

# Launch the native macOS VM Library & Creator UI (stores VMs in ~/Visor/)
./bin/visor

# Or create and run a full VM from the CLI
./bin/visor vm create "Ubuntu ARM64" --preset linux-uefi --cpus 4 --ram-mb 4096 --disk-gb 32 --cdrom ~/Downloads/ubuntu-arm64.iso
./bin/visor run "Ubuntu ARM64"
```

## Explicit Non-Goals

- **Software CPU emulation for x86_64 guests:** Visor targets ARM64 guests on Apple Silicon (Windows 11 ARM64's built-in Prism handles x86/x64 Windows apps inside the guest).

## Repository Layout

```text
visor/
├── MANUAL.md           # Complete user manual, CLI & .visorvm reference
├── DESIGN.md           # Full architecture, device model, and design details
├── AGENTS.md           # Contributor/agent rules and knowledgebase workflow
├── entitlements.plist  # macOS com.apple.security.hypervisor entitlement
├── xo.mod              # Xo module definition
├── knowledgebase/      # Durable project notes (decisions, gotchas, infrastructure)
├── cmd/visor/          # CLI + macOS app entry (visor, ui, run, vm, linux, uefi, probes)
├── hv/                 # Thin C shim + Xo bindings to Hypervisor.framework
├── ui/                 # Thin Objective-C AppKit/Metal display & Manager UI + CoreAudio
├── vmm/                # Xo VMM core: vCPU loop, direct Linux loader, .visorvm bundles, manager
├── board/              # ARM64 board: EDK2 UEFI flash, FDT (UEFI + Linux), ACPI, PCIe ECAM, PL011/PL031
├── tpm/                # Pure-Xo vTPM 2.0 CRB state machine + SHA-256 / NV state
├── virtio/             # Modern VirtIO-PCI transport + blk, scsi, gpu (2D/3D), net, fs, snd, vsock, balloon, input
├── net/                # Pure-Xo userspace NAT router (ARP, DHCP, DNS, UDP, TCP) + egress policy
├── usb/                # xHCI USB controller + HID keyboard/tablet, BOT CD-ROM, USB Audio 1.0
├── storage/            # Sparse / APFS CoW disk helpers and VM memory snapshot engine
├── guest/proto/        # Shared Xo host/guest integration protocol
├── guest/agent/        # Windows ARM64 guest agent (visor-agent.exe)
└── scripts/            # Build and end-to-end test scripts
```

## Documentation

- [WHY_VISOR.md](WHY_VISOR.md) — Why Visor vs. Docker, Firecracker/OrbStack/Lima, Parallels/Fusion, and UTM/QEMU.
- [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md) — Running AI coding agents (Claude Code, Codex, local-model agents) in `visor sandbox` with raw PTYs (`--tty`), `--net-allow`, and `--host-forward` messaging bridges.
- [MANUAL.md](MANUAL.md) — Complete user manual: native UI, `.visorvm` bundles, CLI flags, GUI/headless mode, Windows 11 & Linux setup, and troubleshooting.
- [DESIGN.md](DESIGN.md) — Architectural plan and device model.
- [AGENTS.md](AGENTS.md) — Mandatory rules for agents working in this repository.
- [SECURITY.md](SECURITY.md) — Security scope and vulnerability reporting policy.
- [knowledgebase/README.md](knowledgebase/README.md) — Architecture Decision Records (ADRs), gotchas, and infrastructure notes.

## License

[MIT](LICENSE) © 2026 Joseph Spurrier
