# A command sent while a sandbox started never answered

**Status:** Observed 2026-12-28 (v0.3.93; v0.3.92 does the same).

## Symptom

`visor sandbox exec NAME -- CMD`, called while `visor sandbox start NAME` or a service was still starting the sandbox, sometimes hung forever: 6 of 72 commands sent every 80 ms from the start. The same command worked a moment later.

## Cause

The Mac's side takes connections as soon as the VM process runs. Only `wait_ready`, which `sandbox start` uses, waited for the guest; an `exec` went straight to the guest's port. What arrives there before `visor-sandboxd` has opened the port is lost, and no answer ever comes.

## Fix

Every request except `shutdown` waits for the daemon's `ready` event. Meanwhile the client gets an empty line now and then, which all clients skip: when that cannot be written, the client is gone and its command is dropped, so that a command somebody interrupted does not run once the guest is up.

A guest restored from a snapshot counts as ready at once: its daemon was running already and does not announce itself again.
