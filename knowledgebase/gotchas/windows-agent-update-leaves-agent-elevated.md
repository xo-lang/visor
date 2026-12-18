# After Update-Visor-Agent.cmd the Windows agent runs elevated

**Anticipated** (from reading the script, 2026-12-17; not yet observed in a run)

`Update-Visor-Agent.cmd` self-elevates (UAC) so it can replace `C:\ProgramData\Visor\visor-agent.exe`, then starts the new agent from that elevated process. Until the next sign-in the agent, and every `visor vm exec` command, runs with the administrator token instead of the desktop user's filtered token. Files written by `vm put` are then owned by Administrators.

- Check: `visor vm exec VM --shell "whoami /groups | findstr /i Mandatory"` (High Mandatory Level means elevated).
- Fix: sign out and back in, or restart the VM; the Run-key launcher starts the agent unelevated.
- Fix in the script (next step): start the agent through `explorer.exe` or a scheduled task with `/RL LIMITED` instead of from the elevated shell.
