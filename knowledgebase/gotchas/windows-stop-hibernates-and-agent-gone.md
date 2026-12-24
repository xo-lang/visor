# After `visor vm stop` and a new start, the Windows agent does not connect

**Observed 2026-12-23** (Visor v0.3.82 and the build after it, Xo 0.66.0, Windows 11 guest on its default power settings)

**Symptom:** the start after a `vm stop` shows a black screen and then the lock screen, and `vm wait` times out, also after signing in. Programs from before the stop still run.

**Cause:** the ACPI power button does what Windows is set to do with it. In this guest that is "Sleep", and with no S3 in a VM Windows hibernates: the whole session comes back at the next start (event log: Kernel-Power 42 "entering sleep", Kernel-Boot 27 boot type 0x2). What was seen after that, in three copies:

1. **The agent was gone** (one copy). When the guest is not off after 40 s, `Shutdown` asks the agent too. The agent asked Windows to shut down and exited at once, and its helper also quit on `WM_QUERYENDSESSION`, which Windows can still call off. The Run entry works only at a new sign-in, not when a session is unlocked.
2. **The agent kept a dead connection** (two copies). It kept its TCP connection to the host open, 7 minutes after the start. An agent with nothing to say never sends, so it never learns that the host is a new process. (It also used a whole CPU. That has nothing to do with hibernating: [windows-agent-used-a-whole-cpu](windows-agent-used-a-whole-cpu.md).)
3. **The host's reset was not valid.** The new host process does not know the guest's old connections. It answered data on them with a reset with sequence number 0, which an open connection ignores.

**Fixed:**

- `vm stop` asks the agent for a real shutdown first, so Windows does not hibernate, and it does not cut the power while Windows installs updates ([ADR 0039](../decisions/0039-windows-power-off-waits-for-updates.md)).
- 1: the agent stays until `WM_ENDSESSION` with wParam set.
- 2 and 3: the agent sends a frame every 10 s, and the host answers data on a connection it does not know with a reset that the guest accepts (`net/nat.xo`, test in `net/nat_test.xo`). A guest that hibernated through its power button had its agent back 38 s after the next start, the same process as before.

Guests need `visor vm update-agent VM`.

**A trap while fixing it:** when Windows ends the session, the agent's connection can stay open on the host with nobody at the other end. The first version of ADR 0039 took "connected" for "Windows is still up" and cut the power after 120 s, during a shutdown. It asks for an answer now (`agent_answers`).

**A second one (2026-12-24, v0.3.83):** with an agent from before v0.3.83 and a program that refuses to close (a terminal window), `vm stop` waited for as long as the disk was in use now and then, up to 2 hours. Windows had called the shutdown off, but the old agent had quit, so nobody answered. `vm stop` presses the power button after 2 minutes now. A black screen in this state is only a sleeping display: move the pointer to see it.
