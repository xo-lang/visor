# A data disk without an ext4 signature was formatted

**Observed 2026-12-21** (code review, then live with a file that held other data)

**Symptom:** `--data-disk PATH` on an existing file that is not ext4 (an encrypted volume, another file system, a damaged disk) would have run `mkfs` on it.

**Cause:** the test was "has no ext4 magic", which is true for everything that is not ext4.

**Fix:** a data disk is formatted only if its first 1 MiB is all zeros; otherwise the start says what is wrong and leaves the file alone. For the same reason `vhv_disk_create_sparse` opens with `O_EXCL`, and `vm create`, the Manager and `--disk-gb` refuse a disk that exists.
