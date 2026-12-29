# ADR 0048: Smaller balloon limits for large guests

**Status:** Accepted (2026-12-28). Changes the limits of [ADR 0047](0047-balloon-takes-file-cache.md).

## Context

ADR 0047 leaves a sixteenth of the RAM available to programs and does not start a squeeze that gains less than 1/32 of it. For a 28 GiB guest these are 1792 MiB and 896 MiB, so nothing happened below about 2.7 GB of file cache. Observed 2026-12-28 under real pressure: an idle 28 GiB sandbox kept its 2.5 GB of cache.

## Decision

In `BalloonPolicy.squeeze_pages` (`vmm/balloon_policy.xo`):

- The reserve is a sixteenth of the RAM, at least 512 MiB and at most 1024 MiB.
- A squeeze has to gain 1/32 of the RAM, at least 128 MiB and at most 256 MiB.
- A gain below 1/32 of the RAM is taken at most once in 5 minutes, counted from the last squeeze that inflated the balloon. A larger gain keeps the pauses of ADR 0047.

Guests up to 8 GiB keep their limits.

## Consequences

- Verified live with a simulated pressure level, 28 GiB guest (Linux 7.3.7) with 2.5 GB of cache. Before: no squeeze. Now the guest drops 1.3 to 1.5 GB of cache at Warn and at Critical. A cache of about 1.3 GB or less stays.
- What the Mac gets back varies: Visor held 2.6 GB before, and between 1.2 and 2.5 GB after. The worst values came while macOS was swapping: about 1.3 GB that Visor had released (`Reclaimable` in `footprint`) was then counted as swapped memory of the VM. The cause is not known. It has to do with the guest's kernel zeroing each page it allocates (`init_on_alloc`, on by default in this kernel), also the free ones that go into the balloon: with `init_on_alloc=0` it was 1.1 to 1.2 GB in all three runs, and the balloon was full after 3 to 5 s instead of 7 to 11 s.
- A squeeze of 25 GiB costs 9 to 13 s of CPU time. With a guest that read 1.7 GB again every 4 s, a minute at Critical was 3 squeezes and 26 s of CPU time without the 5 minute wait, and 1 squeeze and 12 s with it.
- A program that wrote 8 GB while the balloon was nearly full took 2.4 s instead of 2.0 s, the same as with the old limits. No failed allocation, no OOM kill.

## Alternatives

- **A reserve of 512 MiB:** the guest held about as much afterwards as with 1024 MiB.
- **No wait for small gains:** see the CPU time above.
- **Filling the balloon in steps** (512 to 4096 MiB): tried in four pairs of runs, each next to one without steps. The guest held the same afterwards (2.3 to 2.5 GB with and without while macOS was swapping, 1.2 to 1.3 GB otherwise), used the same CPU time, and needed up to 4 s more. The balloon's pages already go back in batches of 1 MiB.
- **`init_on_alloc=0` for sandboxes:** helps more than the limits, but switches off a protection of the guest's kernel. Not decided.
