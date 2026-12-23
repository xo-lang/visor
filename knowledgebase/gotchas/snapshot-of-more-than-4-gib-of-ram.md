# A snapshot of a guest using more than 4 GiB of RAM ended the VM

**Observed 2026-12-23** (clone of a Windows 11 ARM64 bundle with 8192 MiB; v0.3.75 hung at the same point with 12.8 GB resident, later builds crashed)

**Symptom:** `SaveSnapshot` got no reply and the VM process was gone. The log showed only `XO-F010: Mutex.with on a mutex poisoned by a fault inside an earlier Mutex.with` at `net/nat.xo`, which has nothing to do with snapshots. The same guest with 4096 MiB worked.

**Cause:** the RAM image was built in one `Bytes`, and those end at 4 GiB (`fault: Str or Bytes longer than 4 GiB`). While that fault unwound, `defer { nat_router.close() }` ran a `Mutex.with`, which then counted as poisoned, and the report named the task that met it next instead of the first fault.

**Fix:** `storage/snapshot.xo` writes and reads the image in pieces of 8 MiB. The file format is the same, so older snapshots still load. Verified live: 433,736 pages (6.8 GB) saved and restored, and Windows shut down cleanly after it.

**When you see XO-F010 on a VM that just died:** the named mutex is probably only the first one the cleanup touched. Look at what the main loop was doing.
