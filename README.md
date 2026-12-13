# Visor (`xo-lang/visor`)

A fast, memory-efficient **Windows 11 ARM64 desktop virtual machine for macOS (Apple Silicon)** written primarily in **Xo**, using minimal C and Objective-C shims only where Apple's native ABI requires them.

> **Status:** Stages 1–3 core VMM & macOS host stack complete (awaiting live Windows 11 ARM64 ISO bring-up) — Visor boots real EDK2 ARM64 UEFI (`edk2-aarch64-code.fd`) with 4-vCPU SMP + hardware GICv3, installs ACPI 2.0 tables via `fw_cfg` DMA (`FADT`/`MADT`/`GTDT`/`MCFG`/`SPCR`/`TPM2`/`DSDT`), mounts FAT/UDF images via `virtio-blk` (zero-copy `MutBytes` `read_ranges` DMA) + `virtio-scsi`, shares Mac folders via `virtio-fs`, renders 2D Retina Metal scanouts via `virtio-gpu` (dynamic HiDPI resize + PNG export), streams stereo PCM audio via `virtio-snd` + CoreAudio `AudioQueue`, exposes `xHCI` USB HID (with AppKit modifiers), attaches `virtio-net` + pure-Xo user-space NAT (`--net-allow`/`--net-deny`), batches vCPU exits via `vhv_vcpu_step`, supports sparse RAM + `hv_gic_state_*` snapshots (`--save-snapshot`/`--restore-snapshot`) + instant APFS `clonefile` disk cloning (`clone-disk`), auto-freezes on idle or hidden window (`--idle-freeze-ms`), auto-reclaims RAM under macOS `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` via `virtio-balloon` (`madvise`), bridges bidirectional clipboard / resize / safe `OpenUrl` over `virtio-vsock` (`guest/proto` + `vmm/agent_host.xo`), exposes vTPM 2.0 CRB, and cross-compiles `visor-agent.exe` (`windows/arm64`) directly from macOS. Next: end-to-end Windows 11 ARM64 ISO install (`libtpms` + `virtio-win` drivers + Windows-side clipboard/display hooks in `visor-agent.exe`). See [DESIGN.md](DESIGN.md) and [knowledgebase/](knowledgebase/README.md).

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
