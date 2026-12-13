# Visor (`xo-lang/visor`)

A fast, memory-efficient **Windows 11 ARM64 desktop virtual machine for macOS (Apple Silicon)** written primarily in **Xo**, using minimal C and Objective-C shims only where Apple's native ABI requires them.

> **Status:** Full ARM64 Linux 7.3.7 boot verified end-to-end (awaiting live Windows 11 ARM64 ISO) — Visor boots both EDK2 ARM64 UEFI and **Alpine Linux 3.25.0 `aarch64` (`7.3.7-1-virt`)** on 4-vCPU SMP + hardware GICv3 + ACPI 2.0, with live verified `virtio-blk` (zero-copy `MutBytes` `read_ranges` DMA), `virtio-scsi`, `virtio-gpu` 2D (`fb0` DRM framebuffer + Metal `NSWindow` + PNG capture), `virtio-fs` (live Mac shared folder mount), `virtio-net` + pure-Xo user-space NAT (DHCP `10.0.2.15/24`, ICMP, DNS, outbound TCP/HTTP `wget`), `virtio-snd` (`/dev/snd/pcmC0D0p` + CoreAudio `AudioQueue`), `virtio-vsock` (`/dev/vsock` + host clipboard/resize/OpenURL agent bridge), `virtio-balloon` (`madvise` + macOS memory pressure), `virtio-input` + `xHCI` USB 3.0 HID, vTPM 2.0 CRB, batched `vhv_vcpu_step` exits, sparse RAM + `hv_gic_state_*` snapshots (`--save-snapshot`/`--restore-snapshot`), APFS `clonefile` disk cloning (`clone-disk`), zero-CPU idle/hidden auto-freeze (`--idle-freeze-ms`), a headless JSON control server (`--control-addr`) for autonomous screen/keyboard/mouse testing, and `windows/arm64` cross-compilation of `visor-agent.exe`. Next: live Windows 11 ARM64 ISO install (`libtpms` + `virtio-win` drivers + Windows-side hooks in `visor-agent.exe`). See [DESIGN.md](DESIGN.md) and [knowledgebase/](knowledgebase/README.md).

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
