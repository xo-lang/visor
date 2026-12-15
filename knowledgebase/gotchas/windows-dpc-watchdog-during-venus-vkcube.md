# Windows bugcheck 0x133 DPC_WATCHDOG_VIOLATION during long Venus vkcube runs

Observed 2026-12-13 and 2026-12-15 (owner's second Mac, Visor v0.3.66 to v0.3.68, viogpu3d v0.6, with the experimental IMMEDIATE-mode Venus ICD, since removed).

## Symptom
Windows blue-screens with `0x133`, parameter 1 = `1`, about 2 minutes into an open-ended `vkcube` run.
Parameter 1 = `1` is the cumulative watchdog: one CPU spent more than `0x1E00` ticks in total at
DISPATCH_LEVEL (DPCs or ISRs) without dropping below it. TDR cannot catch this because it is a CPU-side watchdog.
A bounded 90 s IMMEDIATE run on the same setup did not crash.

## Status: cause unconfirmed
Leading hypothesis: a kernel-mode driver (most likely `viogpu3d.sys`, which also disables GPU preemption
system-wide) spins at DISPATCH_LEVEL waiting for a host response (ctrlq or fence) while the host's GPU
path is slow or stalled. Not yet confirmed from the dump.

## How to confirm
1. Copy the dump out (elevated): `copy C:\Windows\Minidump\*.dmp %USERPROFILE%\Desktop\`.
2. Install WinDbg (`winget install Microsoft.WinDbg`) and run `!analyze -v` on the dump; note the
   faulting module and stack (`viogpu3d`, `dxgkrnl`, `storport`, `ndis`, ...).
3. Correlate with the Visor host log (stderr) for the same minute: GPU ctrl/fence stall or watchdog lines.
