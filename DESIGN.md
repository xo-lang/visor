# Visor Design & Implementation Plan

## 1. Vision

Visor is a native macOS (Apple Silicon) desktop virtual machine monitor built to run **Windows 11 ARM64** alongside macOS with:

1. **Near-native CPU performance (~95–99%)** using Apple's `Hypervisor.framework` and hardware-backed GICv3 (`hv_gic_create`).
2. **Crisp 2D Retina desktop UX** (60–120 Hz dirty-rect Metal scanout, dynamic window resize, clipboard sync, shared folders, audio, drag-and-drop) without 3D gaming driver bloat.
3. **Aggressive memory and power efficiency** tailored for users whose primary OS is macOS: sparse guest RAM, continuous `virtio-balloon` page reclamation, zero-CPU auto-freeze when Windows is hidden/idle, and fast snapshot/restore.
4. **Pragmatic language boundaries:** Write everything in **Xo** where Xo is safer, cleaner, or more maintainable than C/C++/Objective-C, and keep thin C/Objective-C shims strictly at Apple framework and C-library boundaries.

---

## 2. Why This Architecture (and Not `go-linux` or `Virtualization.framework`)

- **Why not `go-linux` / `unkernel` software emulation?**
  `go-linux` compiles an open-source Linux kernel to Wasm→Go and emulates an arm64 CPU in software. Windows's kernel (`ntoskrnl.exe`) is closed-source, multi-gigabyte, and cannot be compiled or embedded that way; software emulation also costs 7–38× interpreted (or ~2–4× even with a JIT).
- **Why `Hypervisor.framework` instead of `Virtualization.framework`?**
  Apple's high-level `Virtualization.framework` (`VZVirtualMachine`) does not expose a public **vTPM 2.0** device required by Windows 11, and restricts low-level control over custom snapshot/restore, page reclamation, and device buses. Using `Hypervisor.framework` (the same low-level layer VMware Fusion uses on Apple Silicon) with macOS 15+'s hardware **`hv_gic_create`** gives full control without having to emulate an ARM GICv3 in software.

See [ADR 0002](knowledgebase/decisions/0002-hypervisor-framework-over-virtualization-framework.md) for the full comparison.

---

## 3. Language Boundary: Xo vs. C / Objective-C

| Layer | Language | Rationale |
| --- | --- | --- |
| **macOS UI & Display Shell** (`ui/`) | **Objective-C** (~500–800 LOC) | Native ABI for `AppKit` (`NSWindow`, `NSEvent`, HiDPI scaling), `CAMetalLayer` (zero-copy scanout), and `CoreAudio`. Wrapping every Cocoa selector in Xo is strictly worse. |
| **`Hypervisor.framework` Shim** (`hv/`) | **C** (~300 LOC, via `use c`) | Thin wrapper around `hv_vm_*`, `hv_vcpu_*`, `hv_gic_*`, exposing clean flat C functions to Xo (same pattern as `xometal.m` in `xo-lang/llm`). |
| **External Battle-Tested Components** | **Existing binaries / C libs** | **EDK2 ARM64 UEFI** firmware, **`libtpms`** (C lib via `use c` for vTPM 2.0), and Red Hat's Microsoft-signed **`virtio-win`** ARM64 Windows drivers. |
| **VMM Core & Devices** (`vmm/`, `board/`, `tpm/`, `virtio/`, `storage/`) | **Xo** (`--backend=llvm`) | Eliminates C/C++ memory safety bugs in virtqueue/MMIO parsing and Go GC frame hitches. Exhaustive `match` on VM exits, bounds checking, ref-counted zero-GC runtime, structured concurrency (`scope`/tasks/channels), and safe `Mutex[T]`. |
| **Host ↔ Guest Desktop Agent** (`guest/agent/`) | **Xo** (`darwin/arm64` + `windows/arm64`) | One shared typed protocol compiled natively for both macOS and Windows ARM64 over `virtio-vsock`. |

See [ADR 0003](knowledgebase/decisions/0003-language-boundary-xo-vs-c-objc.md) and [ADR 0005](knowledgebase/decisions/0005-dual-target-xo-guest-agent-over-vsock.md).

---

## 4. Virtual Hardware Model (ARM64 `virt`-class Board)

Designed to match what EDK2 ARM64 UEFI and Windows 11 ARM64 expect with minimal device count:

### 4.1 Core Platform
- **CPU:** Apple Silicon ARM64 vCPUs via `Hypervisor.framework` (SMP configurable, e.g., 4–8 vCPUs, proper `MPIDR_EL1` affinity routing).
- **Interrupt Controller:** Hardware-backed **GICv3** (distributor, redistributors, MSI) via `hv_gic_create`.
- **Timers:** ARM Generic Architectural Timer (`CNTV_*` / `CNTP_*`) virtualized by `Hypervisor.framework`.
- **Firmware:** **EDK2 ARM64 UEFI** (`QEMU_EFI.fd` / `AAVMF_CODE.fd` + persistent NVRAM `VARS.fd` with Secure Boot variables).
- **Hardware Description:** **ACPI** tables (`RSDP`, `XSDT`, `FADT`, `MADT` for GICv3, `GTDT` for ARM timers, `MCFG` for PCIe ECAM, `TPM2` for vTPM CRB, `SPCR`/`DBG2` for PL011 serial) + minimal FDT for EDK2 early boot.
- **Serial Console:** PL011 UART (for UEFI debugging, early bring-up, and headless diagnostics).
- **vTPM 2.0:** CRB (Command Response Buffer) MMIO device backed by `libtpms` with encrypted/sealed state stored beside the VM image.
- **PCIe Root Complex:** ECAM configuration space + 32-bit/64-bit MMIO BAR windows + GICv3 MSI-X routing.

### 4.2 Guest Devices & Drivers
| Device | Purpose | Windows 11 ARM64 Driver |
| --- | --- | --- |
| **`virtio-scsi` / `virtio-blk`** | Primary OS disk + ISO CD-ROM | Signed `virtio-win` (`vioscsi` / `viostor`) |
| **`virtio-gpu` (2D)** | Retina / HiDPI framebuffer + dirty-rect updates | Signed `virtio-win` (`viogpudo` WDDM display-only) |
| **`virtio-net`** | High-speed networking (macOS `vmnet` or user-space NAT) | Signed `virtio-win` (`netkvm`) |
| **`virtio-balloon`** | Dynamic RAM reclamation back to macOS | Signed `virtio-win` (`balloon`) |
| **`virtio-fs`** | Native macOS ↔ Windows shared folders | Signed `virtio-win` (`viofs`) |
| **`virtio-vsock`** | Host ↔ guest control channel (clipboard, resize, exec) | Signed `virtio-win` (`viosock`) |
| **Minimal `xHCI` USB** | Keyboard + absolute tablet pointer (works during Win11 Setup before `virtio-win` is installed) + optional USB audio | Built-in Windows inbox `usbxhci` / HID / USB audio |
| **`virtio-input` (optional)** | Lower-overhead post-install keyboard/mouse | Signed `virtio-win` (`vioinput`) |
| **Audio** | Playback & mic capture | Inbox Intel HDA / USB Audio, or WASAPI-over-`vsock` via Xo guest agent |

### 4.3 Planned Guest Physical Address (GPA) Map (Draft — finalize in Stage 1)
- `0x0000_0000 – 0x07FF_FFFF` (128 MiB): Flash 0 (EDK2 code, read-only) + Flash 1 (UEFI NVRAM vars, R/W)
- `0x0800_0000 – 0x08FF_FFFF` (16 MiB): GICv3 Distributor, Redistributors, and MSI frame (configured via `hv_gic_config_t`)
- `0x0900_0000 – 0x0900_FFFF`: PL011 UART, PL031 RTC, GPIO/Power-off
- `0x0901_0000 – 0x0901_FFFF`: vTPM 2.0 CRB MMIO region
- `0x1000_0000 – 0x3EFF_FFFF`: PCIe 32-bit MMIO BAR window
- `0x3F00_0000 – 0x3FFF_FFFF`: PCIe PIO / misc
- `0x4000_0000+`: Guest RAM (sparse `mmap`, dynamically sized, e.g., 4–16 GiB)
- `0x40_0000_0000 – 0x40_0FFF_FFFF` (256 MiB): PCIe ECAM configuration space
- `0x40_1000_0000 – 0x7F_FFFF_FFFF`: PCIe 64-bit MMIO BAR window (VirtIO-PCI bars, `virtio-gpu` VRAM/shared memory, `virtio-fs` DAX if enabled)

---

## 5. Memory & Power Efficiency Design

Making macOS stay snappy while Windows is available on demand is a primary goal:

1. **Sparse RAM Allocation:** Allocate guest RAM with anonymous `mmap` (`MAP_PRIVATE | MAP_ANON`). Pages are never resident in physical RAM until Windows touches them.
2. **Active Ballooning + Page Discarding:** Monitor host macOS memory pressure (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE`) and guest idle memory via `virtio-balloon`. Reclaimed guest pages are immediately returned to macOS via `madvise(..., MADV_DONTNEED)` / `MADV_FREE`.
3. **Auto-Freeze on Idle / Hidden Window:** When the Visor window is minimized, hidden, or untouched for a configurable grace period (e.g., 5 minutes, with no active audio/background job), cleanly pause all vCPUs (`hv_vcpu_exit`) so Visor consumes **0% CPU and zero timer wakeups**. Unhiding resumes instantaneously.
4. **Fast Snapshots:** Serialize vCPU registers, GICv3 state (`hv_gic_state_*`), device state, and dirty RAM pages (using sparse/compressed chunks) alongside a CoW disk snapshot, enabling sub-second restore to a booted Windows desktop.
5. **Sparse CoW Disk Images:** Use APFS clonefile-friendly sparse raw images or a compact custom CoW image format so disk usage grows only with actual written blocks and snapshots are near-instant.

---

## 6. Phased Implementation Roadmap

### Stage 1: Minimal ARM64 VMM Booting UEFI to Serial Console
- Set up `hv/` C shim (`hv_vm_create`, `hv_gic_create`, `hv_vcpu_create`, `hv_vcpu_run`, `hv_vm_map`) with `entitlements.plist` codesigning script.
- Implement `vmm/` vCPU loop + MMIO/PSCI trap handling in Xo.
- Implement `board/` minimal GPA layout, FDT generator, PL011 UART, and EDK2 ARM64 flash loader.
- **Exit criterion:** `visor run --uefi` boots EDK2 ARM64 cleanly to the interactive UEFI shell over terminal serial I/O with multiple vCPUs passing timer & GICv3 interrupt tests.

### Stage 2: Boot Windows 11 ARM64 to a 2D Retina Desktop *(device stack built & EDK2-verified; Windows ISO test pending)*
- [x] PCIe ECAM + VirtIO-PCI modern transport (`virtio/`), SMP PSCI `CPU_ON`, batched `vhv_vcpu_step` exit loop, and `MutBytes` `read_ranges` zero-copy `virtio-blk` DMA.
- [x] ACPI 2.0 table generator (`RSDP`, `XSDT`, `FADT`, `MADT`, `GTDT`, `MCFG`, `TPM2`, `SPCR`, `DSDT`).
- [x] `tpm/` CRB MMIO device state machine (`libtpms` C FFI integration remains for live Windows 11 installer cryptographic endorsement).
- [x] `virtio-blk` / `virtio-scsi` for disk + ISO CD-ROM (`edk2` FAT + UDF boot verified).
- [x] Minimal `xHCI` USB 3.0 HID keyboard (incl. AppKit modifiers) & absolute tablet pointer (`XhciDxe` + `UsbKbDxe` verified).
- [x] `virtio-gpu` 2D + `ui/` Objective-C `NSWindow` + Metal `CAMetalLayer` dirty-rect scanout + PNG screenshot export.
- [x] **Real ARM64 OS Verification (Alpine Linux 3.25.0 `aarch64`, Kernel `7.3.7-1-virt`):** Booted end-to-end via EDK2 UEFI + GRUB + ACPI 2.0 on 4-vCPU SMP (`nproc=4`), verifying live `virtio-blk` (`/dev/vda1`), `virtio-scsi`, `virtio-gpu` (`fb0`), `virtio-fs` (`mount -t virtiofs`), `virtio-net` NAT (DHCP + ICMP + DNS + outbound HTTP `wget`), `virtio-snd` (`/dev/snd/pcmC0D0p`), `virtio-vsock` (`/dev/vsock`), `virtio-input` + `xHCI` USB HID, and autonomous screen/keyboard/mouse driving via `--control-addr`.
- [ ] **Windows 11 Exit Criterion:** Boot an unmodified Windows 11 ARM64 ISO, pass TPM 2.0 & Secure Boot checks, load `viogpudo`, and verify a responsive HiDPI 2D desktop.

### Stage 3: Daily-Driver Polish, Memory Efficiency & Shared Xo Guest Agent *(core VMM + host integration built; Windows ISO verification pending)*
- [x] `virtio-net` + pure-Xo Sans-I/O user-space NAT (`net/nat.xo`, ARP/DHCP/ICMP/DNS/UDP/TCP, `--net-allow`/`--net-deny`, ADR 0006; `VirtioNetDxe` attach verified).
- [x] `virtio-fs` capability-confined Mac shared folders (`--share`, EDK2 read verified).
- [x] `virtio-balloon` (`madvise` 16 KiB reclamation) + macOS `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` auto-ballooning (`vmm/balloon_policy.xo`) + `virtio-input` + `virtio-vsock`.
- [x] Zero-CPU idle & hidden-window auto-freeze (`--idle-freeze-ms` + AppKit occlusion/miniaturize events), sparse RAM + vCPU + `hv_gic_state_*` snapshots (`--save-snapshot`/`--restore-snapshot`, `snapshot-probe`), and instant APFS `clonefile` CoW disk cloning (`visor clone-disk`).
- [x] Modern `virtio-snd` audio output (PCI `00:0B.0`, `virtio/snd.xo`) + thin CoreAudio `AudioQueue` shim (ADR 0007, `--audio`/`--no-audio`).
- [x] Host ↔ guest desktop integration over `virtio-vsock` (`guest/proto`, `vmm/agent_host.xo`, `guest/agent` `windows/arm64`): split-frame stream reassembly, bidirectional macOS `NSPasteboard` clipboard sync with echo suppression, HiDPI AppKit resize -> `VirtioGpu` `EVENT_DISPLAY` + `ResizeDisplay`, safe `http(s)` `OpenUrl`, and `ExecReq`/`ExecResp` (`os.proc.run`).
- [ ] Windows-side native desktop hooks in `visor-agent.exe` (`OpenClipboard`/`SetDisplayConfig`/AF_VSOCK WinSock transport) + live Windows 11 ARM64 ISO end-to-end desktop test.
- **Exit criterion:** Daily-driver Windows 11 desktop with snappy 60/120 Hz UI, automatic RAM reclamation, 0% idle CPU when hidden, and seamless Mac integration.

---

## 7. Open Decisions to Lock Down Before Stage 2/3

- **Networking backend:** `vmnet.framework` (fast, Apple-native, requires entitlement/NAT setup) vs. pure-Xo user-space TCP/UDP/DNS NAT (zero extra entitlements, works everywhere, easy per-host filtering like `go-linux`).
- **Disk image format:** APFS sparse raw files + APFS `clonefile` snapshots (simplest, fastest, native macOS CoW) vs. custom CoW block format (portable across filesystems).
- **Audio path:** Minimal emulated Intel HDA / USB Audio (zero guest driver install) vs. Xo guest agent WASAPI streaming over `virtio-vsock` (simpler VMM, requires agent running).
