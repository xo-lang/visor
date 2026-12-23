# ADR 0033: Power-Off, Pause and Snapshot Consistency

- **Status:** Accepted (2026-12-21)

## Context

`Shutdown` on the control port, `visor vm stop`, Ctrl-C and the Manager's Stop all ended the VM process at once: the manual said "gracefully", the guest saw a power cut. `sandbox stop` cut the power after 2 s, also while the guest was in `sync`. A paused VM ran again as soon as any device had news for it (a network packet, a key press), also in the middle of a snapshot. A snapshot could miss the result of the last device access of a vCPU, and one of a VM with a data disk restored old memory next to a newer disk.

## Decision

1. **`Shutdown`** asks the guest (its agent, the power key, or the ACPI power button), asks again every 15 s (a guest that is starting up misses the first), and cuts the power after `grace_ms` (default 120 s: Windows took up to 55 s when it wrote its Fast Startup image). For Windows the pointer is moved 1.5 s before the button, because Windows ignores the button while its display sleeps, and a connected agent is asked too when the button did nothing for 40 s. A paused guest is resumed first.
2. **`ForceOff`** (new) cuts the power at once; `visor vm stop --force` uses it. `visor vm stop` waits until the VM is off.
3. **`sandbox stop`** waits 30 s for the guest, then uses `ForceOff`, and fails if the process still runs, so that nothing deletes or images a disk in use.
4. **One gate for the vCPUs (`VcpuGate`):** idle, paused and snapshot are separate reasons to stand still. A device event clears only `idle`.
5. **A snapshot** waits until every vCPU has parked, with the result of its last exit written into its registers, and until the devices were idle for 10 looks in a row. Network frames that arrive meanwhile wait. It is written to `DIR.partial` and renamed, so a failure keeps the older one. Restore clears the memory pages the snapshot left out as zero.
6. A VM with a **data disk** cannot be snapshotted (refused with the reason) until the data disk is part of the snapshot. *Superseded by [ADR 0035](0035-data-disks-in-snapshots.md): it is part of it now.*
7. A vCPU that turns itself off (`CPU_OFF`) can be turned on again.

## Consequences

- Stopping takes as long as the guest needs: seconds for a sandbox and for Windows at its desktop, about 30 s for a Fedora clone at its sign-in screen.
- A script that used `Shutdown` as a power cut should send `ForceOff`.

## Alternatives

- Keep `Shutdown` as the power cut and add a new graceful command: every caller and the manual already meant the graceful one.
