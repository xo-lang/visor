# `visor vm update-agent` Failed in Linux Guests Without `pkill`

**Observed 2026-12-24** (Visor v0.3.90 and older, a Debian 12 cloud image)

**Symptom:** `visor vm update-agent` ended with "no new agent answered within 120000 ms". The guest's `visor-agent-update.log` said `pkill: not found` and then "new agent started".

**Cause:** the update script stopped the old agent with `pkill`, which is part of procps; small images do not have it. The old agent kept its lock, so the new one ended at once.

**Fix:** without `pkill` the script looks for the user's `visor-agent` processes in `/proc`.

**Note for tests:** a systemd service for the agent needs `ExitType=cgroup`, as desktop sessions set it. Without that systemd ends the update script, and the power-off command, together with the old agent.
