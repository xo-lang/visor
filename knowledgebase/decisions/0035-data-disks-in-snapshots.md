# ADR 0035: Data Disks in Snapshots

- **Status:** Accepted (2026-12-23). Replaces point 6 of [ADR 0033](0033-power-off-pause-and-snapshot-consistency.md).

## Context

A guest's memory holds parts of its file systems. Restoring it next to a disk that has moved on damages them, so ADR 0033 refused to snapshot a VM with a data disk. A data disk differs from the root disk: it is the user's, at a path they chose, and outlives the VM.

## Decision

1. **Saving** waits for the data disk's requests too, stores its device state (`data_blk` in `devices.json`) and clones it to `data-disk.img`. If a clone fails, the snapshot fails and the older one stays.
2. **Restoring** puts a clone of `data-disk.img` at the data disk's path. The disk that was there is renamed to `PATH.before-restore-<seconds since 1970>` and never deleted by Visor. Symbolic links are followed, so the real file is replaced. Each clone is complete before the old disk is touched.
3. **A snapshot resumes only in a VM with the same disks.** This is checked before the running VM stops and before any disk is replaced.
4. **`devices.json` has version 2 when there is a data disk,** so a Visor that does not know `data-disk.img` refuses it. Without one it stays version 1.
5. **`sandbox start --snapshot` with `--data-disk` is refused,** and a template's `sandbox-ready.snap` is not used with one: each start would set the data disk back.
6. **Clones between volumes** copy in 8 MiB pieces and keep holes; before, the whole disk was read into one `Bytes`, which ends at 4 GiB. The guest stands still during that copy, which reads the full size of the disk.

## Consequences

- Copies named `.before-restore-*` add up until the user deletes them. On APFS they share unchanged blocks with the disk.
- Snapshots of a data disk on another volume than the snapshot folder take as long as reading the disk.

## Alternatives

- Replace the data disk without keeping it, as for the root disk: a restore would silently delete work the user keeps on that disk on purpose.
- Keep refusing: sandboxes with a `/work` disk are the ones with the most state to save.
