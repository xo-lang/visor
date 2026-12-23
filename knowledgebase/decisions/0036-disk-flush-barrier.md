# ADR 0036: A Guest's Disk Flush Is a Write Barrier

- **Status:** Accepted (2026-12-23)

## Context

A guest flushes its disk so that what it wrote before is stored before what it writes next. Visor answered with `fsync`. On macOS that hands the data to the drive but leaves it in the drive's cache, which may store it in any order. A power loss could leave a journal entry without the data it describes, which damages the guest's file system.

## Decision

`vhv_disk_flush` uses `fcntl(F_BARRIERFSYNC)`, and `fsync` where the file system does not have it.

Measured on 2026-12-23 on the internal APFS drive of an Apple Silicon Mac, one random 4 KiB write and one flush, 3 rounds of 600, median per round:

| Call | Median |
|---|---|
| `fsync` | 0.05 to 0.07 ms |
| `F_BARRIERFSYNC` | 0.23 to 0.69 ms |
| `F_FULLFSYNC` | 3.9 ms |

In a Debian sandbox, 3000 writes of 4 KiB with a flush each (`dd oflag=dsync`) took 2.2 to 2.3 s with `fsync` and 4.1 to 5.1 s with the barrier (two runs each, other VMs running).

## Consequences

- Work in a guest that flushes after every small write takes about twice as long. Large reads and writes do not change.
- After a power loss of the Mac, a guest's disk is in a state it could have had, but the last moments of writes the guest was told are stored can be missing. A crash of Visor or of the guest loses nothing.
- The order holds within one disk image.

## Alternatives

- `F_FULLFSYNC`: nothing acknowledged is lost, at about 60 times the cost of `fsync`; package installs and databases in a guest flush thousands of times. It could become an option for a VM.
- Keep `fsync`: fastest, but the order is not kept.
