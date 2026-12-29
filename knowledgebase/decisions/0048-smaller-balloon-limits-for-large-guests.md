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
- Visor held 2.6 GB before and 1.1 to 1.3 GB after. This needs the fix in [released-guest-pages-stay-dirty.md](../gotchas/released-guest-pages-stay-dirty.md): without it, macOS swapped the released pages when it was really short of memory, and up to 2.5 GB stayed. The guest's kernel zeroes each page that goes into the balloon (`init_on_alloc`), which is what made those pages dirty.
- A squeeze of 25 GiB costs 9 to 13 s of CPU time, and about 2 s more with that fix. With a guest that read 1.7 GB again every 4 s, a minute at Critical was 3 squeezes and 26 s of CPU time without the 5 minute wait, and 1 squeeze and 12 s with it.
- A program that wrote 8 GB while the balloon was nearly full took 2.4 s instead of 2.0 s, the same as with the old limits. No failed allocation, no OOM kill.

## Alternatives

- **A reserve of 512 MiB:** the guest held about as much afterwards as with 1024 MiB.
- **No wait for small gains:** see the CPU time above.
- **Filling the balloon in steps** (512 to 4096 MiB): made no difference to what the guest held or to the CPU time, in four pairs of runs without that fix, and needed up to 4 s more. The balloon's pages already go back in batches of 1 MiB.
- **`init_on_alloc=0` for sandboxes:** fills the balloon in 3 to 5 s instead of 7 to 11 s, but switches off a protection of the guest's kernel, and with the fix it is not needed to get the memory back.
