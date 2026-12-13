# 0008: Per-Device Concurrency, Zero-Copy Metal Display, and Dedicated Unshared PCIe SPIs

Status: Accepted (2026-12-13)

## Context

Early Windows 11 ARM64 desktop runs serialized all MMIO exits, VirtIO-BLK disk I/O, VirtIO-GPU transfers, VirtIO-NET traffic, xHCI USB HID/Audio, and GUI input polling behind a single global `Mutex[MachineBus]`, polled GUI events every 4 ms, software-blended the hardware cursor into a flattened 4–8 MiB framebuffer copy on every frame (including mouse-only moves), and shared 4 GICv3 SPIs (`35..38`) across 11 PCIe devices. Under concurrent YouTube video + audio + disk + mouse activity, this caused lock contention, unnecessary CPU memory bandwidth, and cross-device ISR wakeups inside Windows.

## Decision

Adopt a fully decoupled, event-driven VMM architecture while keeping ~86% of Visor in safe Xo:

1. **Per-Device Mutexes & Lock-Free Counters (`vmm/machine.xo`):**
   - Split hot PCIe devices out of `MachineBus` into independent locks: `pcie_mu`, `gpu_mu`, `blk_mu`, `net_mu`, `xhci_mu`, and `cdrom_mu`, plus atomic `total_exits` and `ramfb_active`.
   - `dispatch_mmio_write` / `dispatch_mmio_read` route hot PCIe BARs directly without acquiring `bus_mu`, and dispatch VirtIO-NET TX into `HostNat` outside `net_mu`.

   - **Fast MMIO & Virtqueue Hot Path (`hv/visor_hv.c`, `board/pcie.xo`, `virtio/pci.xo`, `vmm/machine.xo`):**
     - `vhv_vcpu_step` captures `SCTLR_EL1`, `TCR_EL1`, `TTBR0_EL1`, and `TTBR1_EL1` inline on the owning vCPU thread whenever `EC_DATA_ABORT_LOWER` hits with `ISV == 0`, eliminating 4 cross-thread `pthread` mailbox wakeups per instruction walk.
     - `MachineDeps.slot_bar0` mirrors MSE-enabled 16 KiB PCIe BAR0 bases in lock-free `Atomic[Int]` slots (`ecam_write` sync), bypassing `pcie_mu` and 32-slot BAR scanning on hot MMIO exits.
     - `VirtQueue.read_desc` unpacks each 16-byte descriptor in 2 `read_u64` calls instead of 4 separate FFI reads.
     - `os_display_active: Atomic[Bool]` eliminates periodic `gpu_mu`/`bus_mu` `ramfb` polling once `viogpudo.sys` takes over, and VirtIO-NET MMIO writes skip trailing `net_mu` RX re-locking unless TX frames were produced.

2. **Async Off-vCPU VirtIO-BLK Worker (`virtio/blk.xo`, `vmm/machine.xo`):**
   - `VirtioBlk.write_notify` only updates PCI common config or signals `blk_kick_ch` on queue notify, returning immediately to the vCPU.
   - A dedicated `blk_task` fiber pops pending descriptor chains under `blk_mu`, executes `pread`/`pwrite`/`fsync` (and zero-copy `read_ranges`) completely unlocked, then pushes completions and asserts SPI `35`.

3. **Event-Driven Input & GPU Present Fibers (`ui/visor_ui.m`, `vmm/machine.xo`):**
   - `input_task` blocks on `vui_wait_events` (`poll()` on the UI Unix socket) for `< 0.1 ms` click/key/pointer injection and `0%` idle CPU.
   - `gpu_present_task` blocks on `gpu_kick_ch` (`< 0.1 ms` wakeup on `RESOURCE_FLUSH` / `SET_SCANOUT`, paced at `<= 120 Hz` with coalescing, `0%` idle CPU), relaxing the main housekeeping loop to `16 ms`.

4. **Zero-Copy Unified-Memory `MTLBuffer` Display + Metal Hardware Cursor (`virtio/gpu.xo`, `ui/visor_ui.m`, `ui/visor_ui_app.m`):**
   - `visor-ui` wraps POSIX shared memory (`g_shm`, 16 KiB-aligned) with `[MTLDevice newBufferWithBytesNoCopy:... options:MTLResourceStorageModeShared deallocator:nil]` and blits directly from unified memory to `CAMetalDrawable.texture` via `copyFromBuffer:...toTexture:...` (zero CPU `replaceRegion` copy).
   - `VirtioGpu` coalesces physically contiguous `GpuMemEntry` ranges on `RESOURCE_ATTACH_BACKING`, removes the resource from `g.resources` while mutating `rows` (keeping `rows` at `refcount == 1` to eliminate 1080-element `List[Bytes]` CoW clones), mutates partial rows in-place via `.put(...)`, batches consecutive full-width contiguous rows via `vui_fb_write_rows`, and fast-paths single-entry `read_backing_span`; subsequent flushes send only a 24-byte `VuiFrameMsg` (`vui_present_shm`).
   - Hardware cursor images (`'VUCI'`) and positions (`'VUCP'`) render via an inline MSL alpha-blending Metal render pipeline pass over the drawable; mouse moves copy zero framebuffer bytes.
   - Proposed Xo stdlib `MutBytes` bulk copy/fill (tracked as Xo `#2121`, see `knowledgebase/infrastructure/xo-language-gaps.md`) will let Xo perform direct dirty-rect writes without FFI row calls once released.

5. **Dedicated Unshared GIC SPIs per PCIe Slot (`board/pcie.xo`, `board/fdt.xo`, `board/acpi.xo`, `vmm/machine.xo`):**
   - Map PCIe slots `1..15` 1:1 to GICv3 INTIDs `35..49` (SPIs `3..17`, well below the GICv2m MSI frame at `64..127`) in ECAM Interrupt Line, FDT `interrupt-map`, and ACPI `_PRT`.
   - Replace the shared `irq_mu` wired-OR state with edge-filtered per-slot `spi_high: List[Atomic[Bool]]` invoked inside each slot's own mutex — eliminating both cross-device IRQ lock contention and shared-IRQ ISR wakeups in Windows/Linux.

6. **VirtIO-NET Checksum & `HOST_TSO4` Offloads (`virtio/net.xo`, `net/nat.xo`):**
   - Advertise `VIRTIO_NET_F_CSUM`, `VIRTIO_NET_F_GUEST_CSUM`, and `VIRTIO_NET_F_HOST_TSO4`.
   - Set `VIRTIO_NET_HDR_F_DATA_VALID` (`0x02`) on IPv4 TCP/UDP RX packets when `GUEST_CSUM` is negotiated, and handle `IPv4.tot_len == 0` multi-MSS TSO4 TX super-frames (up to 64 KiB) directly in `NatSwitch.handle_tx`.

## Consequences

- Disk I/O, network traffic, USB audio/HID, and display updates proceed concurrently across all 4 Apple Silicon vCPU cores without blocking each other.
- Mouse cursor motion and small dirty rects avoid megabyte-scale per-frame allocations and copies.
- Windows `netkvm.sys` offloads TX segmentation and skips redundant software checksum verification on RX.
