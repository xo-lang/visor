# 0013: PCIe MSI-X Interrupts, Multi-Queue VirtIO-BLK, and VirtIO-FS Writeback Cache

- **Status:** Accepted (2026-12-15)
- **Updates:** [0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md](0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md)

## Context

Even after moving blocking vCPU and device workers onto dedicated `QOS_CLASS_USER_INTERACTIVE` OS threads (`v0.3.63`), three I/O bottlenecks remained on Linux ARM64 guests:

1. **Legacy level-triggered PCIe INTx only:** All VirtIO PCI devices shared the legacy INTx interrupt path with no per-queue vector steering or multi-CPU IRQ affinity.
2. **Single-queue `virtio-blk`:** `VirtioBlk` exposed only 1 request queue (`VIRTIO_BLK_F_MQ` unset), serializing parallel storage I/O through one queue and one worker thread.
3. **Slow `virtio-fs` shared-folder writes (`44 MB/s`):** `VirtioFs` negotiated a 128-entry queue with 64 KiB `max_write`, no `FUSE_WRITEBACK_CACHE`, and reopened/closed the host file on every `FUSE_WRITE` / `FUSE_READ` packet.

## Decision

1. **PCIe MSI-X Capability + Apple Silicon GICv2m (`board/pcie.xo`, `board/fdt.xo`, `virtio/pci.xo`, `vmm/machine.xo`):**
   - Add a standard PCIe MSI-X Capability (Cap ID `0x11` at ECAM `0x84`, 16 vectors, Table at BAR1 offset `0x0000`, PBA at BAR1 offset `0x0800`, 4 KiB 32-bit MMIO BAR1) to every VirtIO PCI device, chaining the optional SHM capability (Cap 6) at `0x90`.
   - Implement `MsixState` in `board/pcie.xo` supporting 32-bit and 64-bit BAR1 Table/PBA MMIO accesses, per-vector mask bits (all masked on reset), MSI-X Enable and Function Mask bits in Message Control, and automatic PBA pending drain on unmask.
   - Advertise `v2m@8020000` (`arm,gic-v2m-frame`, `GIC_MSI_SIZE = 0x10000`, SPIs `64..127`) and `msi-parent` on the PCIe host bridge in `board/fdt.xo` (matching the existing ACPI MADT Type 13 GIC MSI Frame).
   - Track per-queue and config MSI-X vectors on `VirtioTransport` (`raise_queue_irq`, `raise_config_irq`, `take_pending_msix_vectors`) and route every VirtIO device in `vmm/machine.xo` through unified `deliver_virtio_irq` (edge `hv.gic_send_msi` when MSI-X is enabled; seamless legacy INTx fallback when disabled or during UEFI boot).

2. **Multi-Queue `virtio-blk` (`virtio/blk.xo`, `vmm/machine.xo`):**
   - Advertise `VIRTIO_BLK_F_MQ` (bit 12) and config-space `num_queues` at offset `0x22` via `virtio_blk_new_mq`, matching guest vCPU count up to 8 queues (`num_queues = min(vcpus, 8)`).
   - Spawn one pinned `QOS_CLASS_USER_INTERACTIVE` worker OS thread and bounded `Chan` per queue so parallel storage submissions execute concurrently across host cores and deliver completions on per-queue MSI-X vectors.

3. **`virtio-fs` Writeback Cache & Persistent Host Handles (`virtio/fs.xo`):**
   - Negotiate `FUSE_ASYNC_READ | FUSE_BIG_WRITES | FUSE_DO_READDIRPLUS | FUSE_MAX_PAGES` plus `FUSE_WRITEBACK_CACHE` on read-write mounts, raising `max_write` to `1048576` (1 MiB), `max_pages` to `256`, `max_background` to `64`, `congestion_threshold` to `48`, and the virtqueue size from `128` to `512`.
   - Use `mem.gather_bytes` for fast multi-descriptor FUSE request reads and zero-clone slicing for `FUSE_WRITE` payloads.
   - Maintain a per-`fh` host `File` handle cache in `HostFsBackend` (`open_handle`, `close_handle`, `close_all_handles`, `read_handle`, `write_handle`, `sync_handle`), opening writable handles `O_RDWR` so kernel writeback-cache read-modify-write pages work even when a guest process opens `O_WRONLY`, implementing real `FUSE_FSYNC` via `File.sync()`, and closing handles on `FUSE_RELEASE`, `FUSE_DESTROY`, and VirtIO reset.

## Consequences

Verified live on Fedora 45 (4 vCPUs, disposable APFS CoW clone) and Windows 11 ARM64:
- **MSI-X:** `lspci -vv` shows `MSI-X: Enable+ Count=16 Masked-`; `/proc/interrupts` confirms all VirtIO devices (`blk`, `gpu`, `fs`, `vsock`, `net`, `input`, `balloon`, `rng`) run on edge-triggered `GICv2m-PCI-MSIX-*` IRQs with per-CPU affinity across CPUs 0–3. Windows 11 boots cleanly to 3D desktop with zero `hv_gic_send_msi` errors.
- **Multi-queue `virtio-blk`:** `/sys/block/vda/mq/` exposes 4 queues; 4 KiB `O_DIRECT` random reads scale from **17,727 IOPS** (`56.4 µs`, 1 thread) to **37,960 IOPS** (`26.3 µs`, 4 threads — **2.14× scaling**).
- **`virtio-fs`:** 256 MiB writes jump from **44 MB/s** to **1.5 GB/s** (`conv=fsync`, **34×**) and **2.2 GB/s** (buffered, **50×**); cold 256 MiB reads improve from **1.1 GB/s** to **2.9 GB/s** (**2.6×**), with verified guest/host SHA-256 integrity.
