# Linux sent one segment per disk request

**Observed 2026-12-23** (v0.3.79, Debian sandbox)

**Symptom:** large uncached reads were slow, and `/sys/block/vda/queue/max_segments` was 1.

**Cause:** the virtio-blk config held `size_max` and `seg_max`, but a guest reads them only when the device offers `VIRTIO_BLK_F_SIZE_MAX` and `VIRTIO_BLK_F_SEG_MAX`. Without the second, Linux uses one segment per request.

**Fix:** `virtio/blk.xo` offers both bits. `max_segments` is 126.

`fio` in the same Debian image, 2 GiB file, 3 s per run, three rounds of each build in turn:

| Job | One segment | 126 segments |
|---|---|---|
| direct 1 MiB read, depth 8 | 1.9 to 2.6 GB/s | 6.9 to 7.4 GB/s |
| cached 1 MiB read | 6.2 GB/s | 6.0 to 6.3 GB/s |
| cached 1 MiB write and fsync | 203 to 226 MB/s | 207 to 219 MB/s |
| random 4 KiB read, depth 32 | 36k to 55k IOPS | 55k to 58k IOPS |
| random 4 KiB write, depth 32 | 42k to 53k IOPS | 53k to 56k IOPS |

A config field of a virtio device means nothing without its feature bit.
