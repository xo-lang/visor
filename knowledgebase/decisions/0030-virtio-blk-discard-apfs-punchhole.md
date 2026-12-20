# ADR 0030: VirtIO-BLK Discard (`VIRTIO_BLK_F_DISCARD`) and APFS `F_PUNCHHOLE` Disk Reclamation

- **Status:** Accepted (2026-12-19)

## Context

With APFS-sparse 250 GiB sandbox root disks (`--disk-gb`) and persistent `/work` data disks (`--data-disk`, ADR 0028), sparse files start small (`~8.4 MiB` for `/work`) and grow on write. However, without VirtIO-BLK discard/TRIM support, deleting build artifacts inside a guest leaves the host `.raw` image permanently bloated at its high-water mark, which is painful on macOS hosts with limited SSD free space.

## Decision

1. **Advertise `VIRTIO_BLK_F_DISCARD` (feature bit 13) on writable VirtIO-BLK devices (`virtio/blk.xo`):**
   - Populate `virtio_blk_config` (VirtIO 1.2 §5.2.4): `max_discard_sectors = 0x00200000` (1 GiB per segment), `max_discard_seg = 128`, `discard_sector_alignment = 8` (4 KiB APFS volume block alignment).
   - Handle `VIRTIO_BLK_T_DISCARD` (type 11) in `handle_blk_non_read_ro`, validating each 16-byte `virtio_blk_discard_write_zeroes` segment against disk capacity and calling `BlockBackend.discard(offset, len)` (`MemDisk` zeroes discarded bytes for unit tests).

2. **Punch holes on APFS via `fcntl(F_PUNCHHOLE)` (`hv/visor_hv.c`, `hv/hv.xo`):**
   - Add `vhv_disk_discard` / `FileDisk.discard`: align `(offset, offset + len)` inward to 4 KiB APFS block boundaries so we never punch outside the guest-discarded range, and invoke `fcntl(fd, F_PUNCHHOLE, &fp)`. Discard is advisory, so `ENOTSUP`/`EINVAL` on non-APFS volumes is ignored cleanly.

3. **Mount sandbox ext4 filesystems with `-o rw,discard` (`vmm/sandbox.xo`):**
   - Both `/newroot` (`/`) and `--data-disk` (`/work`) mount with `-o rw,discard` (falling back to `-o rw` if needed), so deleting files inside a sandbox reclaims host APFS blocks automatically without requiring manual `fstrim` (and `fstrim` works as well).

## Consequences

- **Positive:**
  - Verified live in a Debian sandbox with a 250 GiB sparse `/work` disk: baseline `8.4 MiB` → after writing `512 MiB` random data: `520 MiB` → immediately after `rm /work/big.bin && sync`: **`8.5 MiB`** (`511.5 MiB` reclaimed automatically on APFS) → after `fstrim -v /work`: `8.4 MiB`.
  - Works transparently for all writable VirtIO-BLK disks (Linux VMs, Windows VMs via TRIM/UNMAP, and sandboxes).
- **Trade-offs:**
  - `mkfs.ext4` continues to pass `nodiscard` when formatting brand-new sparse data disks so initial formatting stays `<1 s`.

## Alternatives Considered

- **Offline host-side sparsification (`cp --sparse` / re-cloning):** Requires stopping the VM and doubling temporary disk usage during copy, which fails when the host disk is nearly full.
