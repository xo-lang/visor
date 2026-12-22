# Windows 11 shows a black screen after some boots and ignores the power button

**Observed 2026-12-21** (clones of a Windows 11 ARM64 bundle, `--headless --no-audio`; v0.3.75 and the build with ADR 0032 to 0034)

**Symptom:** a minute after the start the 1440x900 screen is black (a 5.8 KB PNG) and the ACPI power button does nothing for 45 s. It looked like a random boot hang: 6 of 16 boots after an earlier power-off, on both builds.

**Cause:** not a hang. A shutdown sometimes uses Fast Startup: Windows writes its kernel to `hiberfil.sys` (header `HIBR`; the power-off takes longer) and the next boot resumes it. After that resume the display stays asleep until there is input, and Windows ignores its power button while the display sleeps. Four clones of one hibernated disk all came up black; disk and network were active in them.

**Fix:** a pointer move wakes the display (`{"cmd":"MouseMove","x":9000,"y":9000}`, then a second one elsewhere). `Shutdown` on the control port, and so `visor vm stop`, does that before each press of the button for Windows guests: 3 of 3 clones with a sleeping display then powered off by themselves, in 8, 39 and 55 s. `PowerButton` stays the bare button.

**Do not** cut the power to get out of it: clones whose power was cut while Windows started went to Startup Repair. To turn Fast Startup off in a guest: `powercfg /h off` as administrator.
