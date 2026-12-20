# ADR 0028: Sandbox Sparse Rootfs Sizing (`--disk-gb`) and Persistent VirtIO-BLK Data Disk (`--data-disk`)

- **Status:** Accepted (2026-12-19)

## Context

The built-in Debian 12 nocloud ARM64 sandbox image (`rootfs.raw`) ships with a 3 GiB GPT disk (~2.8 GiB usable ext4 on `/dev/vda1`), which cannot hold large toolchains (e.g. `/opt/llvm` ~12 GiB plus build artifacts) needed for offload/CI workloads. In addition, persistent build state (such as `/work`) needs to survive sandbox teardown (`sandbox rm`) and saved-image rebuilds (`sandbox images build --replace`), while remaining APFS-sparse on macOS so 250 GiB logical volumes consume only the blocks actually written (matching Docker Desktop's `Docker.raw` model).

Debian 12 nocloud ARM64 includes `resize2fs`, `mkfs.ext4`, and `blkid`, but does **not** ship `sfdisk`, `sgdisk`, `parted`, or `growpart`, and Alpine's virt initramfs has no partitioning tools either.

## Decision

1. **Host-side sparse extension + pure-Xo GPT expansion (`storage/gpt.xo`, `hv.disk_resize_sparse`):**
   - Add `vhv_disk_resize_sparse` (`O_RDWR` + `ftruncate`, refusing to shrink) to `hv/visor_hv.c` and expose `hv.disk_resize_sparse` in `hv/hv.xo`.
   - Implement `storage.expand_gpt_to_size` and `storage.grow_disk_sparse` in pure Xo (`storage/gpt.xo`): when a raw disk has a valid `"EFI PART"` GPT header, extend the file sparsely, grow the highest-ending active partition (partition 1 on Debian) to `new_last_usable_lba`, recompute IEEE CRC32 checksums for the entry array and both headers, relocate the backup GPT entry array and header to the new end of the file, and update the protective MBR `0xEE` sector count. Unpartitioned raw ext4 images are simply extended via `ftruncate`.
   - When `--disk-gb N` is set on a disk-backed sandbox (including `visor sandbox images build`), `prepare_sandbox_instance` calls `storage.grow_disk_sparse` on the instance's CoW-cloned `rootfs.raw`, and `serve_sandbox_inner` passes `visor.grow_root=1` on the kernel command line. In guest stage 2 (`visor-stage2.sh`), `resize2fs` runs online against the mounted root device (idempotent no-op once already grown).

2. **Second multi-queue VirtIO-BLK device for persistent data disks (`--data-disk PATH[:MOUNT]`, `--data-disk-gb N`):**
   - Add `data_disk_path` / `data_disk_ro` to `UefiConfig` and attach a second multi-queue VirtIO-BLK controller at PCI slot 14 (`00:0e.0`), which already has a dedicated unshared GIC SPI (INTID 48 / SPI 16) in FDT `interrupt-map` and ACPI `_PRT` plus MSI-X support.
   - Default mount point is `/work` when `:MOUNT` is omitted; default sparse size when creating a new file is `250` GiB (`DEFAULT_DATA_DISK_GB`), overridable via `--data-disk-gb N`. Existing files are preserved (and grown sparsely if `--data-disk-gb` exceeds their current size).
   - `serve_sandbox_inner` passes `visor.data_dev=vdb` (or `vda` on ISO-based Alpine) and `visor.data_mount=<MOUNT>` on the kernel command line. Guest stage 2 first attempts `mount -t ext4 -o rw`; only if mounting fails **and** `blkid` reports no existing filesystem signature does it format with `mkfs.ext4 -q -F -E lazy_itable_init=1,lazy_journal_init=1,nodiscard` (keeping 250 GiB images at ~8.4 MiB physical APFS usage and formatting in <1 s). If `--data-disk-gb` was specified, online `resize2fs` grows the filesystem if needed.

3. **Persistence & image recipes:**
   - Persist `disk_gb`, `data_disk_path`, `data_disk_mount`, and `data_disk_gb` in `SandboxConfig` (`config.json`).
   - `recipe_flags_of` preserves `--disk-gb` in `image.json` for `--replace` rebuilds, while stripping machine-local `--data-disk` / `--data-disk-gb` flags. `sandbox rm` deletes only the instance directory and never deletes external data disks.

## Consequences

- **Positive:**
  - Verified live: a Debian sandbox with `--disk-gb 250 --data-disk work.raw:/work` boots with 246 GiB ext4 on `/` (2.8 GiB physical APFS, unchanged from base) and 246 GiB ext4 on `/work` (8.4 MiB physical APFS), persists files across `sandbox rm` and fresh sandboxes, and grows data disks online (`10 GiB -> 20 GiB`) without data loss.
  - Zero guest package dependencies for partitioning (pure-Xo GPT expansion on the host before boot).
  - Full multi-queue + zero-copy VirtIO-BLK performance on `/work` via PCI `00:0e.0`.
- **Trade-offs / Limits:**
  - Shrinking disks is intentionally refused to prevent filesystem corruption.
  - Auto-formatting an empty data disk requires `mkfs.ext4` in the guest (pre-installed on Debian; Alpine ISO guests need an existing ext4 image or `e2fsprogs`).

## Alternatives Considered

- **Running `sfdisk`/`growpart` inside the guest:** Rejected because Debian 12 nocloud does not ship `sfdisk` or `growpart`, and updating GPT on the host in pure Xo takes <1 ms with zero guest dependencies and avoids `BLKRRPART` races on a mounted rootfs.
- **Sharing `/work` over VirtIO-FS:** Rejected for heavy build trees and LLVM/ext4 workloads because VirtIO-FS has FUSE/host-FS semantic differences (case sensitivity on APFS, POSIX inode/locking semantics) and lower metadata throughput than a native ext4 VirtIO-BLK disk.
