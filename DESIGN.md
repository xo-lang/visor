# Visor Architecture & Design

## 1. Vision

Visor is a native macOS (Apple Silicon) ARM64 virtual machine monitor built to run **Windows 11 ARM64**, **Linux ARM64** (desktop & headless), and **hardware-isolated Linux ARM64 agent sandboxes** (`visor sandbox`) alongside macOS with:

1. **Near-native CPU performance** using Apple's `Hypervisor.framework` and hardware-backed in-kernel GICv3 (`hv_gic_create`).
2. **Crisp 2D Retina desktop UX** (zero-copy unified-memory Metal scanout, hardware cursor compositing, aspect-ratio-locked window resize, bidirectional clipboard sync, shared folders, CoreAudio sound, and a native macOS VM Library UI) without 3D gaming driver bloat.
3. **Aggressive memory and power efficiency** tailored for users whose primary OS is macOS: sparse guest RAM, active `virtio-balloon` page reclamation, zero-CPU auto-freeze when hidden/idle, sparse VM snapshots, and instant APFS `clonefile` CoW cloning.
4. **Security-first agent sandboxing:** Hardware-isolated, airgapped-by-default (`--net none`) Linux ARM64 microVMs with scoped VirtIO-FS workspace mounting (live, `--ro`, or disposable APFS CoW `--copy`), pure-Xo domain allow/deny egress filtering, sub-second cached ephemeral cold boot (`~0.5–0.7 s`), and ~15 ms persistent `exec`.
5. **Pragmatic language boundaries:** Write everything in **Xo** (~83% of the codebase — 83.6% by lines, compiled across `darwin/arm64`, `windows/arm64`, and `linux/arm64`) where Xo is safer, cleaner, and zero-GC, and keep thin C/Objective-C shims strictly at Apple framework boundaries.

---

## 2. Why This Architecture (and Not `go-linux` or `Virtualization.framework`)

- **Why not `go-linux` / software CPU emulation?**
  Software CPU emulation costs 7–38× interpreted (or ~2–4× with a JIT) and cannot run closed-source ARM64 kernels like Windows `ntoskrnl.exe` efficiently. Apple Silicon hardware virtualization executes ARM64 guest instructions directly on the host CPU.
- **Why `Hypervisor.framework` instead of `Virtualization.framework`?**
  Apple's high-level `Virtualization.framework` does not expose a public **vTPM 2.0** device required by Windows 11, nor low-level control over custom snapshot/restore, page reclamation, pure-Xo userspace NAT filtering, or custom device buses. Using `Hypervisor.framework` with macOS 15+'s hardware **`hv_gic_create`** provides full VMM control with hardware-accelerated interrupt delivery.

See [ADR 0002](knowledgebase/decisions/0002-hypervisor-framework-over-virtualization-framework.md) for the full comparison.

---

## 3. Language Boundary: Xo vs. C / Objective-C

| Layer | Language | Rationale |
| --- | --- | --- |
| **`Hypervisor.framework` Shim** (`hv/visor_hv.c`) | **C** (`use c`) | Flat C wrapper around `hv_vm_*`, `hv_vcpu_*`, `hv_gic_*`, batched `vhv_vcpu_step` (with inline `ISV=0` MMU sysreg capture), `mmap`/`madvise`, and sparse disk helpers. |
| **macOS UI, Metal & Audio Shell** (`ui/`) | **Objective-C** (`libvisorui.dylib` + `bin/visor-ui`) | Thin AppKit/Metal/CoreAudio shim. Because Xo runs `main` on a worker thread, AppKit owns OS Thread 0 inside the standalone `bin/visor-ui` helper (both VM display over Unix `socketpair` + double-buffered POSIX SHM and VM Library Manager over newline-delimited JSON pipes). |
| **VMM Core, Board, Devices, NAT, vTPM, Storage & Sandboxes** (`vmm/`, `board/`, `tpm/`, `virtio/`, `net/`, `usb/`, `storage/`, `cmd/visor/`) | **Xo** (`darwin/arm64`, `--backend=llvm`) | Memory-safe, zero-GC ref-counted runtime, exhaustive `match` on VM exits, structured concurrency (`tasks`/channels/`Mutex`), pure-Xo vTPM 2.0 CRB, pure-Xo userspace NAT router, direct ARM64 Linux kernel loader, CPIO initramfs overlay writer, `.visorvm` bundle manager, and sandbox orchestrator. |
| **Windows Guest Integration Agent** (`guest/proto/`, `guest/agent/`) | **Xo** (`darwin/arm64` + `windows/arm64`) | Shared typed protocol compiled natively to `bin/visor-agent.exe` for bidirectional clipboard, OpenURL, and host shared-folder integration. |
| **Linux Sandbox Guest Daemon** (`guest/sandboxproto/`, `guest/sandboxd/`) | **Xo** (`darwin/arm64` + `linux/arm64` static ELF) | Zero-dependency statically linked `bin/visor-sandboxd` injected via CPIO initramfs overlay; runs identically on Debian (glibc), Alpine (musl), or any custom ARM64 Linux rootfs. |
| **External Components** | **Existing binaries** | **EDK2 ARM64 UEFI** (`edk2-aarch64-code.fd` / Secure Boot `AAVMF_CODE.ms.fd`) and Red Hat's Microsoft-signed **`virtio-win`** ARM64 Windows drivers. |

See [ADR 0003](knowledgebase/decisions/0003-language-boundary-xo-vs-c-objc.md), [ADR 0005](knowledgebase/decisions/0005-dual-target-xo-guest-agent-over-vsock.md), and [ADR 0010](knowledgebase/decisions/0010-linux-agent-sandbox-microvms.md).

---

## 4. Virtual Hardware Model (ARM64 `virt`-class Board)

### 4.1 Core Platform & Boot Paths
- **CPU:** Pinned-thread Apple Silicon ARM64 vCPUs via `Hypervisor.framework` (SMP configurable `1..16`, `MPIDR_EL1` affinity routing, PSCI `CPU_ON` / `CPU_OFF` / `SYSTEM_OFF` / `SYSTEM_RESET`).
- **Interrupt Controller:** Hardware-backed **GICv3** (distributor, per-vCPU redistributors, GICv2m MSI frame `64..127`) via `hv_gic_create`.
- **Timers:** ARM Generic Architectural Timer (`CNTV_*` / `CNTP_*`, PPIs 27/30/29/26) virtualized by `Hypervisor.framework`.
- **Boot Mode 1 — EDK2 UEFI (`visor uefi` / `boot_mode: "uefi"`):** Loads `QEMU_EFI.fd` / `AAVMF_CODE.ms.fd` at Flash 0 and writable CFI PFlash01 NVRAM vars at Flash 1, providing full Secure Boot + ACPI 2.0 (`RSDP`, `XSDT`, `FADT`, `MADT`, `GTDT`, `MCFG`, `TPM2`, `SPCR`, `DSDT` delivered via `fw_cfg` DMA) and FDT.
- **Boot Mode 2 — Direct ARM64 Linux Kernel (`visor linux` / `visor sandbox` / `boot_mode: "linux"`):** Unpacks raw ARM64 `Image`, `Image.gz`, or Linux EFI `zboot` (`MZ..zimg` gzip) in pure Xo (`vmm/linux.xo`), installs FDT with `/chosen` (`bootargs`, `linux,initrd-start`, `linux,initrd-end`), concatenates optional gzipped CPIO initramfs overlays in guest RAM, and enters vCPU 0 directly at `PC = kernel_ipa`, `X0 = fdt_ipa`, `X1..X3 = 0`.
- **vTPM 2.0:** Pure-Xo CRB (Command Response Buffer) MMIO state machine + `SoftTpm2` backend (`tpm/`), passing unmodified Windows 11 Setup TPM 2.0 & Secure Boot checks with zero bypasses.

### 4.2 Guest Physical Address (GPA) Map

| GPA Range | Size | Device / Region |
| --- | --- | --- |
| `0x0000_0000 – 0x03FF_FFFF` | 64 MiB | Flash 0 (EDK2 UEFI firmware code, read-only) |
| `0x0400_0000 – 0x07FF_FFFF` | 64 MiB | Flash 1 (CFI PFlash01 writable UEFI NVRAM vars) |
| `0x0800_0000 – 0x0800_FFFF` | 64 KiB | GICv3 Distributor (`GICD`) |
| `0x0802_0000 – 0x0802_FFFF` | 64 KiB | GICv2m MSI Frame (SPIs `64..127`) |
| `0x0900_0000 – 0x0900_0FFF` | 4 KiB | PL011 UART0 (primary serial console, GIC SPI 1 / INTID `33`) |
| `0x0901_0000 – 0x0901_0FFF` | 4 KiB | PL031 RTC (GIC SPI 2 / INTID `34`) |
| `0x0902_0000 – 0x0902_0017` | 24 B | QEMU-compatible `fw_cfg` MMIO + DMA (`etc/ramfb`, ACPI tables) |
| `0x0903_0000 – 0x0903_4FFF` | 20 KiB | vTPM 2.0 CRB MMIO (`MSFT0101` / `TPM2`) |
| `0x0904_0000 – 0x0904_0FFF` | 4 KiB | PL011 UART1 (sandbox RPC fallback for guests resumed from older snapshots, ADR 0037; GIC SPI 18 / INTID `50`, emitted in FDT when enabled) |
| `0x0A00_0000 – 0x0BFF_FFFF` | 32 MiB | GICv3 Redistributors (`GICR`, 128 KiB per vCPU) |
| `0x1000_0000 – 0x2EFF_FFFF` | 496 MiB | PCIe 32-bit MMIO BAR window |
| `0x2F00_0000 – 0x2F00_FFFF` | 64 KiB | PCIe PIO window |
| `0x3000_0000 – 0x3FFF_FFFF` | 256 MiB | PCIe ECAM configuration space |
| `0x4000_0000+` | Dynamic | Guest RAM (sparse anonymous `mmap`, 128 MiB–16+ GiB) |

### 4.3 PCIe Device Bus & Dedicated Unshared GIC SPIs

Slots `1..15` map 1:1 to dedicated unshared GIC SPIs `35..49` (eliminating shared-IRQ storms between display, disk, network, and USB audio; see [ADR 0008](knowledgebase/decisions/0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md)):

| PCI Slot | GIC INTID | Device | Guest Driver (Windows / Linux) |
| --- | --- | --- | --- |
| `00:01.0` | `35` | **VirtIO-BLK** (async off-vCPU worker, zero-copy `MutBytes` DMA) | `viostor.sys` / `virtio_blk` |
| `00:02.0` | `36` | **VirtIO-GPU 2D** (EDID 1.4, row-partitioned backing, HW cursor) | `viogpudo.sys` / `virtio-gpu` |
| `00:03.0` | `37` | **VirtIO-SCSI** (CD-ROM + VirtIO driver ISO) | `vioscsi.sys` / `virtio_scsi` |
| `00:04.0` | `38` | **VirtIO-Balloon** (16 KiB `madvise` reclamation) | `balloon.sys` / `virtio_balloon` |
| `00:05.0` | `39` | **VirtIO-Input** (keyboard) | `vioinput.sys` / `virtio_input` |
| `00:06.0` | `40` | **VirtIO-Input** (absolute tablet) | `vioinput.sys` / `virtio_input` |
| `00:07.0` | `41` | **VirtIO-VSOCK** (`CID 3` guest ↔ `CID 2` host) | `viosock.sys` / `vmw_vsock_virtio_transport` |
| `00:08.0` | `42` | **VirtIO-FS** (capability-confined Mac shared folder) | `viofs.sys` / `virtiofs` |
| `00:09.0` | `43` | **xHCI USB 3.0** (HID keyboard/tablet, hot-pluggable BOT CD-ROM, USB Audio Class 1.0 Isoch → CoreAudio) | Inbox `usbxhci` / `usbaudio.sys` / `xhci_hcd` |
| `00:0A.0` | `44` | **VirtIO-Net** (pure-Xo userspace NAT `10.0.2.15/24`, `CSUM`/`HOST_TSO4`, host allow/deny firewall) | `netkvm.sys` / `virtio_net` |
| `00:0B.0` | `45` | **VirtIO-SND** (PCM output → CoreAudio) | Linux `virtio_snd` |

---

## 5. Concurrency, Display & Audio Performance Architecture

See [ADR 0007](knowledgebase/decisions/0007-virtio-snd-and-coreaudio-audio-path.md) and [ADR 0008](knowledgebase/decisions/0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md):

- **Per-device mutex isolation:** Hot devices (`blk_mu`, `gpu_mu`, `net_mu`, `xhci_mu`, `pcie_mu`, `uart1_mu`) each own independent locks so storage, GPU scanout, audio, and network never contend on a global bus lock.
- **Lock-free PCIe BAR0 dispatch (`slot_bar0`):** Atomically cached BAR0 addresses eliminate mutex acquisition on every PCIe MMIO exit; `vhv_vcpu_step` batches MMIO exit handling and captures `ISV=0` instruction/MMU sysregs inline.
- **Async VirtIO-BLK:** Disk I/O executes on an off-vCPU worker fiber using `MutBytes` zero-copy DMA so guest vCPUs never stall on host filesystem latency.
- **Zero-copy Metal scanout & hardware cursor:** `VirtioGpu` writes dirty scanout rows directly into double-buffered POSIX SHM (`vui_fb_write_rows`), and `bin/visor-ui` wraps SHM in a zero-copy unified-memory `MTLBuffer` (`newBufferWithBytesNoCopy`) with dedicated hardware cursor compositing and coalesced event-driven frame presentation.
- **Real-time audio:** Windows uses inbox USB Audio Class 1.0 Isochronous transfers (`usbaudio.sys`, paced by QEMU-parity MFINDEX + `CC_RING_UNDERRUN` on a dedicated audio fiber) and Linux supports both USB Audio and VirtIO-SND, routed into a non-blocking CoreAudio HAL `AudioUnit`.
- **Pure-Xo Userspace NAT (`net/nat.xo`):** Zero special macOS entitlements (no `vmnet.framework`), implementing ARP, DHCP, ICMP, DNS proxy, UDP, and TCP with receive-window pacing, Fast Retransmit, RTO, `CSUM`/`HOST_TSO4` offloads, and domain/wildcard/CIDR allow/deny policy (backed by Xo's `host_net.only(...)` capability confinement).

---

## 6. Memory, Storage & Power Efficiency

1. **Sparse RAM Allocation:** Guest RAM is allocated via anonymous `mmap` (`MAP_PRIVATE | MAP_ANON`), committing physical host pages only as touched.
2. **Active Ballooning + Page Reclamation:** `vmm/balloon_policy.xo` watches macOS `DISPATCH_SOURCE_TYPE_MEMORYPRESSURE` and instructs `virtio-balloon` to reclaim idle guest pages back to macOS via `madvise(..., MADV_DONTNEED)`.
3. **Zero-CPU Idle Auto-Freeze:** `--idle-freeze-ms` paired with AppKit occlusion/miniaturization events pauses vCPUs when hidden/idle (0% host CPU) and resumes instantaneously on focus/input.
4. **Fast Sparse Snapshots:** Serializes vCPU registers (incl. SIMD, PAC keys, vtimer and GIC CPU-interface registers), hardware GICv3 state (`hv_gic_state_*`), every device's state (`vmm/devsnap.xo`, ADR 0014), and non-zero guest RAM pages (`storage/snapshot.xo`), with live menu/control/MCP save and in-process restore. 3D GPU, virtio-fs and virtio-snd VMs are refused until later phases.
5. **APFS Sparse Disks & Instant CoW Clones:** Raw disks use APFS sparse allocation and `clonefile` Copy-on-Write (`visor clone-disk`, `visor vm clone`, sandbox rootfs/workspace cloning).

---

## 7. `.visorvm` Bundles, Multi-VM Concurrency & Native Manager UI

See [ADR 0009](knowledgebase/decisions/0009-direct-linux-boot-visorvm-bundles-and-multi-vm-manager.md):

- **Portable Bundles (`~/Visor/<Name>.visorvm/`):** Stores `config.json` (`VmConfig`, 1:1 with all CLI flags), optional bundle-local `disk.img` and `vars.fd`, plus runtime `vm.lock` and `vm.run.json` (`pid`, `control_addr`).
- **Multi-VM Process Isolation:** Apple `Hypervisor.framework` permits one VM per process. Visor spawns each VM in an isolated `bin/visor run <bundle>` child process with exclusive `vm.lock` protection, PID-scoped POSIX SHM (`/vfb_<pid>_<seq>`), and ephemeral `127.0.0.1:0` control/agent ports.
- **Native macOS Library & Creator UI:** Launching `visor` (or double-clicking `Visor.app`) starts `vmm/manager.xo` driving `bin/visor-ui --manager` (AppKit `ui/visor_manager.m`) over newline-delimited JSON stdin/stdout pipes for preset creation, full 4-tab configuration editing, inline sparse disk creation, APFS CoW cloning, and concurrent multi-VM Start/Stop.

---

## 8. Hardware-Isolated Linux ARM64 Agent Sandboxes (`visor sandbox`)

See [ADR 0010](knowledgebase/decisions/0010-linux-agent-sandbox-microvms.md):

- **Isolation Model:** Hardware ARM64 Linux microVM (`Hypervisor.framework`) with **airgapped networking by default (`--net none`)**, opt-in `--net-allow <domains>` / `--net nat`, and scoped VirtIO-FS workspace mounting (`--dir` → `/workspace`, `--ro`, `--no-dir`, or APFS CoW disposable `--copy`).
- **Universal Image Support (`~/Visor/sandboxes/images/`):** Auto-caches `debian` (Debian 12 glibc, default) and `alpine` (Alpine 3.25 musl), and accepts any custom ARM64 ext4 disk image or kernel/initrd.
- **Airgap-Safe Guest RPC & Raw PTY (`visor-sandboxd`):** Statically linked pure-Xo `linux/arm64` daemon injected at boot via pure-Xo CPIO initramfs overlay (`vmm/cpio.xo`), speaking `VSRPC:<json>\n` over a virtio-console port (`org.visor.sandbox.0`, ADR 0037). Supports both non-interactive `exec` and full-duplex Linux PTY sessions (`std/pty`, macOS raw mode + `SIGWINCH` `TIOCSWINSZ` resize forwarding, disconnect process-group cleanup) across ephemeral (`~0.5–0.7 s` cached cold boot) and persistent named sandboxes (`start`/`exec`/`shell`/`list`/`stop`/`rm`, `~10 ms` `exec` latency).
- **Scoped Host Forwards (`--host-forward`):** Exposes explicit `10.0.2.2:<guest_port> -> <host_addr>` loopback bridges in `net/nat.xo` (`host_forward_addrs` + `host_forwards_only` airgap mode), while disabling the desktop clipboard/WebDAV bridges (`5500`/`5501`) inside sandboxes.
- **Built-In Stdio MCP Server (`visor mcp`, `mcp/mcp.xo`):** Pure-Xo JSON-RPC 2.0 MCP server pinning workspace, network, and host-forward policies on the host side. Always exposes `sandbox_exec` (captured stdout/stderr + timeout, auto-start, ~10–15 ms steady-state), `sandbox_status`, and `sandbox_reset`; optionally exposes `--allow-multi` (`sandbox_start`/`list`/`stop`/`rm` with traversal-checked `subdir`) and `--enable-vm-tools` (`vm_list`, `vm_status`, `vm_screenshot` returning native MCP image blocks (JPEG default), `vm_watch` and `settle_ms` on keyboard/mouse input (ADR 0027), pause/resume, and bundle-scoped snapshots). See [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md).

---

## 9. Packaging, CI & Signed Releases

See [knowledgebase/infrastructure/releases-and-signing.md](knowledgebase/infrastructure/releases-and-signing.md):

- **Relocatable `Visor.app` & CLI Tarball (`scripts/package-app.sh`, `scripts/release.sh`):** Rewrites dylib install names to `@executable_path/../Frameworks/libvisor*.dylib` so the exact same Developer ID signed binaries run inside both `Visor.app` and the standalone CLI tarball.
- **Signing & Notarization (`scripts/sign-macos.sh`):** Inside-out Developer ID + Hardened Runtime + Apple secure timestamp signing with `entitlements.plist` (`com.apple.security.hypervisor`) and optional `notarytool` notarization + stapling.
- **CI (`.github/workflows/ci.yml`):** Runs `scripts/test-linux.sh` on Linux ARM for every push to `main` and every PR (guest agent builds, unit tests). `mac.yml`, started by hand, runs the Mac part on `macos-26` (host build, FDT `dtc` check, `net-probe`, disks, `.visorvm` CRUD, `Visor.app` packaging). VMs start only in `scripts/test.sh` on a real Mac.

---

## 10. Architecture Decision Records

All major design choices are locked and tracked in [knowledgebase/decisions/README.md](knowledgebase/decisions/README.md):

- [ADR 0001](knowledgebase/decisions/0001-name-visor.md) — Project & app naming (`xo-lang/visor`, `Visor.app`)
- [ADR 0002](knowledgebase/decisions/0002-hypervisor-framework-over-virtualization-framework.md) — `Hypervisor.framework` + `hv_gic_create`
- [ADR 0003](knowledgebase/decisions/0003-language-boundary-xo-vs-c-objc.md) — Xo vs. C / Objective-C boundary
- [ADR 0004](knowledgebase/decisions/0004-2d-retina-desktop-scope-no-3d-gaming.md) — 2D Retina desktop scope (no 3D gaming)
- [ADR 0005](knowledgebase/decisions/0005-dual-target-xo-guest-agent-over-vsock.md) — Dual-target Xo guest integration agent
- [ADR 0006](knowledgebase/decisions/0006-userspace-nat-over-vmnet.md) — Pure-Xo userspace NAT over `vmnet.framework`
- [ADR 0007](knowledgebase/decisions/0007-virtio-snd-and-coreaudio-audio-path.md) — Audio path (VirtIO-SND / USB Audio → CoreAudio)
- [ADR 0008](knowledgebase/decisions/0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md) — Per-device concurrency, zero-copy Metal, unshared PCIe SPIs, net offloads
- [ADR 0009](knowledgebase/decisions/0009-direct-linux-boot-visorvm-bundles-and-multi-vm-manager.md) — Direct Linux boot, `.visorvm` bundles, multi-VM concurrency, Manager UI
- [ADR 0010](knowledgebase/decisions/0010-linux-agent-sandbox-microvms.md) — Hardware-isolated Linux ARM64 agent sandboxes (`visor sandbox`)
