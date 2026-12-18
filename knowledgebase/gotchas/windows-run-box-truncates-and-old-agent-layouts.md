# The Win+R box truncates long commands; older guests keep the agent in C:\Visor

**Observed 2026-12-17** (Windows 11 ARM64 ephemeral clone, ADR 0017 end-to-end run)

- **Run box limit:** the Run dialog keeps only about 260 characters. A longer `TypeText` command is cut off and runs as a different, usually broken, command with no error. `TypeText` reports `delivered:true` because the keys were delivered. Use `visor vm exec` once the agent answers; type into the Run box only to bootstrap, and keep it short (download a script, then run it).
- **Old layout:** VMs set up before the guest-tools installer existed start the agent from `HKCU\...\Run\VisorAgent` = `wscript.exe //B C:\Visor\start-agent.vbs`, with the binary at `C:\Visor\visor-agent.exe` and no `--allow-exec`. A script that assumes `C:\ProgramData\Visor` stops the old agent and then fails to start the new one. Look up the Run key first (`reg query HKCU\Software\Microsoft\Windows\CurrentVersion\Run`).
- **Old agents run exec anyway:** the Dec-13 agent predates the `--allow-exec` policy and answers `ExecReq` without it. Visor now refuses exec on agents with no `AgentHello` (see [old-agent-ignores-exec-options.md](old-agent-ignores-exec-options.md)).
- **Upgrading:** use `visor vm update-agent VM`. It handles this layout (replaces `C:\Visor\visor-agent.exe`, rewrites `start-agent.vbs` to pass `--allow-exec`) and runs its script detached, because stopping the agent ends the exec that started it.
