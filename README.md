# Visor (`xo-lang/visor`)

A fast, memory-efficient **Windows 11 ARM64 desktop virtual machine for macOS (Apple Silicon)** written primarily in **Xo**, using minimal C and Objective-C shims only where Apple's native ABI requires them.

> **Status:** Live **Windows 11 Pro ARM64 (`10.0.26300.9457`) Desktop** verified end-to-end inside a native macOS Metal window (`bin/visor-ui` main-thread AppKit helper with aspect-ratio-locked resizing and full native **Edit / VM / Devices / View** menu bar: Copy/Paste, Pause/Resume, Save/Restore Snapshot, Screenshot, Graceful Shut Down, live USB ISO CD-ROM mount/eject, and resolution presets) with **zero hardware check bypasses** alongside **Alpine Linux 3.25.0 `aarch64` (`7.3.7-1-virt`)**. Visor runs Windows 11 Pro ARM64 on 4-vCPU SMP + hardware GICv3 + ACPI 2.0 (clean UI `Shut down` → `PSCI SYSTEM_OFF`) + UEFI Secure Boot (`AAVMF_CODE.ms.fd` + CFI PFlash NVRAM persistence) + pure-Xo TPM 2.0 CRB + seamless `etc/ramfb` → Microsoft-signed `viogpudo.sys` (`virtio-gpu` 2D with VESA EDID 1.4 1:1 widescreen `1280x800` & hardware cursor compositing) + `viostor.sys` (64 GiB zero-copy VirtIO-BLK) + `netkvm.sys` (pure-Xo NAT `10.0.2.15/24` with TCP backpressure) + **inbox USB Audio Class 1.0 (`usbaudio.sys` real-time Isoch → macOS CoreAudio)** + `USBXHCI.SYS` absolute mouse, scroll wheel, keyboard & hot-pluggable BOT CD-ROMs + **Host ↔ Guest Integration** (`windows/arm64` `visor-agent.exe` bidirectional clipboard/OpenURL bridge on `10.0.2.2:5500` + WebDAV/HTTP Mac shared folder on `http://10.0.2.2:5501/`) + all 8 `virtio-win` ARM64 drivers, sparse snapshots, instant APFS `clonefile` cloning, idle auto-freeze, and `--control-addr` autonomous testing. See [DESIGN.md](DESIGN.md) and [knowledgebase/](knowledgebase/README.md).

## Goals

- **Native CPU speed on Apple Silicon** via macOS `Hypervisor.framework` (including hardware-backed in-kernel GICv3 via `hv_gic_create`).
- **Full 2D Retina Windows 11 desktop** rendered into a Metal `CAMetalLayer` via Microsoft-signed `virtio-win` ARM64 drivers (`viogpudo`, `vioscsi`, `netkvm`, `balloon`, `viofs`, `viosock`).
- **Best-in-class memory and battery efficiency** when macOS is your primary OS: sparse guest RAM, active `virtio-balloon` + `madvise` reclamation, zero-CPU auto-freeze when hidden/idle, and fast snapshot/restore.
- **Xo wherever Xo beats C/C++/Objective-C** (~85–88% of the codebase): memory-safe, zero-GC VMM core, VirtIO device emulators, storage/snapshot engine, and a single shared Xo guest integration protocol compiled natively for both `darwin/arm64` and `windows/arm64`.
- **Zero background bloat:** single native macOS app/CLI with no always-on daemons.

## Explicit Non-Goals

- **3D DirectX gaming / CAD acceleration:** Writing a Microsoft-signed WDDM DirectX 11/12 → Metal kernel driver is out of scope. For 3D gaming, use VMware Fusion or Parallels.
- **Software CPU emulation for x86_64 Windows:** Visor targets ARM64 guests on Apple Silicon (Windows 11 ARM64's built-in Prism handles x86/x64 Windows apps inside the guest).

## Planned Layout

```text
visor/
├── AGENTS.md           # Agent workflow and knowledgebase maintenance rules
├── DESIGN.md           # Full architecture, device model, and phased roadmap
├── entitlements.plist  # macOS com.apple.security.hypervisor entitlement
├── xo.mod              # Xo module definition
├── knowledgebase/      # Durable project notes (decisions, gotchas, infrastructure)
├── cmd/visor/          # CLI + macOS app entry (`visor run`, `visor create`, `visor snapshot`)
├── hv/                 # Thin C shim to Hypervisor.framework
├── ui/                 # Thin Objective-C shim (AppKit NSWindow, CAMetalLayer, NSEvent, CoreAudio)
├── vmm/                # Xo VMM core: vCPU supervisor, VM-exit dispatch, memory & ballooning
├── board/              # ARM64 board: EDK2 UEFI loader, ACPI tables, PCIe ECAM, PL011
├── tpm/                # vTPM 2.0 device (Xo CRB state machine + thin libtpms C shim)
├── virtio/             # VirtIO-PCI transport + blk/scsi, gpu-2d, net, fs, vsock, balloon, input
├── storage/            # Sparse / CoW disk images and VM memory snapshots
└── guest/agent/        # Shared Xo protocol + windows/arm64 guest agent over virtio-vsock
```

## Documentation

- [DESIGN.md](DESIGN.md) — Complete architectural plan and milestone roadmap.
- [AGENTS.md](AGENTS.md) — Mandatory rules for agents working in this repo (including keeping `knowledgebase/` up to date).
- [knowledgebase/README.md](knowledgebase/README.md) — Index of decisions, gotchas, and infrastructure notes.
