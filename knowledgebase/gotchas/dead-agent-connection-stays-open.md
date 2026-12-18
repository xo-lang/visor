# A killed guest agent's connection can stay open

**Observed 2026-12-17** (Windows 11 ARM64, visor-agent over vsock, ADR 0017 revision)

`Stop-Process -Force` on visor-agent did not close its host connection: Stats kept `agent_connected: true` with the dead agent's pid for as long as we watched (over 10 s), and the replacement agent arrived as a new session on the same transport. Anything that trusted cached agent state was wrong in that window:

- `WaitReady` returned at once with the dead process's caps (fixed: it now needs a frame received after it was asked).
- A `GuestExec` whose command killed the agent waited its full 300 s timeout (fixed: the new agent's handshake Ping fails the old session's requests).

Rules for host code: treat the agent's handshake `Ping` as the start of a new session, and never answer a readiness question from state older than the question. Stats' `agent_idle_ms` shows the staleness (`agent_connected` alone does not).
