# Agents from before Visor 0.3.71 run exec with options silently dropped

**Observed 2026-12-17** (pre-ADR 0017 Windows agents)

The old `ExecReq` had only `cmd` and `args`. The new optional fields decode as unknown keys on an old agent and are ignored, so `cwd` and `env` were dropped (the command ran in `System32`), `stdin` delivered nothing, and `timeout_ms` was not enforced (a 3 s timeout ran 13 s and ended "no reply from the agent" instead of exit 124). The oldest builds (Dec 12) also have no `--allow-exec` check. Optional protocol fields keep old peers decoding, but they cannot make an old peer honour them.

Visor now refuses exec and file transfer on any agent that answers without an `AgentHello` and points at `visor vm update-agent`, which replaces it using only plain program+args exec. Base64 chunks for that path must be multiples of 3 bytes: they are encoded one by one and concatenated, and padding in the middle breaks `FromBase64String` and `base64 -d`.
