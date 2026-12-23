# After `visor vm stop` and a new start, the Windows agent does not connect

**Observed 2026-12-23** (Visor v0.3.82 and the build after it, Xo 0.66.0, Windows 11 guest on its default power settings)

**Symptom:** the start after a `vm stop` shows a black screen and then the lock screen, and `vm wait` times out, also after signing in. Programs from before the stop still run.

**Cause:** the ACPI power button does what Windows is set to do with it. In this guest that is "Sleep", and with no S3 in a VM Windows hibernates: the whole session comes back at the next start (event log: Kernel-Power 42 "entering sleep", Kernel-Boot 27 boot type 0x2). What was seen after that, in three copies:

1. **The agent was gone** (one copy). When the guest is not off after 40 s, `Shutdown` asks the agent too. The agent asked Windows to shut down and exited at once, and its helper also quit on `WM_QUERYENDSESSION`, which Windows can still call off. The Run entry works only at a new sign-in, not when a session is unlocked.
2. **The agent ran but did nothing** (two copies). In the one that was measured it used 96% of a CPU and kept its old TCP connection to the host open, 7 minutes after the start. The cause is not known; it is in the agent or in Xo's Windows runtime.
3. **The host's reset was not valid.** The new host process does not know the guest's old connections. It answered data on them with a reset with sequence number 0, which an open connection ignores.

**Fixed:** 1 (the agent stays until `WM_ENDSESSION` with wParam set; guests need `visor vm update-agent VM`; not yet seen working in a guest that hibernated in the middle of a shutdown) and 3 (`net/nat.xo`, test in `net/nat_test.xo`).

**Still open:** 2. Until then restart Windows from its Start menu, or end `visor-agent.exe` and run its launcher.

**Also open:** a real shutdown installs waiting Windows updates first. That took about 10 minutes in one copy; in another the power was cut during the updates, because `Shutdown` ends the wait after its grace (120 s by default, 80 s in that test).
