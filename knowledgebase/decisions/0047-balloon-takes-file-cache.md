# ADR 0047: Under pressure the balloon takes file cache

**Status:** Accepted (2026-12-28), limits for guests over 8 GiB changed by [ADR 0048](0048-smaller-balloon-limits-for-large-guests.md). Extends [ADR 0029](0029-virtio-balloon-free-page-reporting.md).

## Context

When macOS reports memory pressure, Visor asked every guest for a quarter of its RAM (Warn) or half (Critical). Since ADR 0029 a Linux guest returns free memory by itself, and it fills the balloon from free memory first. A guest with more free memory than the target therefore gave the Mac nothing. Its file cache stayed, and macOS wrote it to swap.

Observed 2026-12-28 on three 28 GiB sandboxes: an idle one had 20.2 GiB free and 7 GiB of file cache, and 5.1 GiB of its memory was in the Mac's swap.

## Decision

- Offer `VIRTIO_BALLOON_F_STATS_VQ` to Linux guests. The host holds the guest's statistics buffer and hands it back when it wants new numbers. Queues that are not negotiated leave no gap, so the reporting queue is number 3 with statistics and 2 without.
- For a guest that negotiated statistics and free page reporting, `BalloonPolicy.step` (`vmm/balloon_policy.xo`) runs a short squeeze: ask for the numbers, set the target to free memory plus half of the cache (Warn) or all of it (Critical), and set it back to 0 when the balloon is full, has not grown for 2 s, or after 30 s.
- A sixteenth of the RAM, at least 512 MiB, stays available to programs. A squeeze that would gain less than 1/32 of the RAM does not start. Between two squeezes are 60 s at Warn and 15 s at Critical.
- The balloon does not stay full: the cache is gone once it was reached, and the free memory in it was the Mac's already.
- Other guests (Windows, kernels without these features) and manual targets work as before.
- The balloon's pages are a bitmap (`PageSet`), and host pages next to each other go back in one call.

## Consequences

- Verified live with a simulated pressure level (Linux 7.3.7, 3.1 GiB of cache). 8 GiB guest at Warn: 3.2 GiB held before and after with the old policy, 1.6 GiB with the new one. 28 GiB guest: 3.2 GiB to 1.9 GiB.
- A squeeze has to go through all free memory first: about 11 s and one CPU for 25 GiB. With the hash set used before it was 20 s, and the set kept about 700 MiB on the host.
- The guest reads files again that it still needed.
- Programs that allocate during a squeeze compete with it for up to a few seconds. Checked with a guest that allocated 1.8 GiB in a loop: no failed allocation, no OOM kill, data unchanged.
- A snapshot from an older Visor resumes with the features its guest negotiated, so that guest keeps the fixed share until it restarts. Checked with a snapshot from v0.3.92, with a new one, and with one taken under pressure.

## Alternatives

- **A larger fixed share:** without the guest's numbers it is either too small for an idle guest or takes working memory from a busy one.
- **Dropping caches through an agent:** needs root and an agent in every guest, and drops all of it.
- **Keeping the balloon full while the pressure lasts:** gains nothing over a short squeeze and leaves the guest without free memory.
- **Statistics for Windows too:** its driver has not been tried with that queue, and it does not return free memory by itself, so the fixed share works there.
