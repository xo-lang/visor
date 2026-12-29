# "deadlock: every task is blocked" after the VM has stopped

**Observed 2026-12-29** (Visor v0.3.94, Xo 0.66.2, Windows 11 guest)

**Symptom:** the VM stops as it should (`visor: stopped (PSCI SYSTEM_OFF)`), and then Visor ends with `fault: XO-F001: deadlock: every task is blocked` and exit code 70. `blocked:` names a task of `vmm/control.xo` that waits in `relay_windows_exec`. A command was sent to the guest around the time it stopped.

**Cause:** `os.tasks.spawn` starts a foreground task, and an Xo program waits for all of those before it ends. The task that passes a command's output on was one, but the connection's handler, which closes its queue, is a background task. Those are cancelled when `main` is done, so nobody closed the queue any more.

A second gap led there: a command that came after the VM loop had ended stayed in the control server's queue and never got an answer.

**Fix:** the relay is a background task (`relay_windows_exec_start` in `vmm/sandbox_host.xo`), and `ControlServer.close` answers what is left in the queue with "vm stopped".

**For new code:** a task that waits for something a background task does has to be a background task too.

**Testing it:** `xo test` does not wait for foreground tasks of `os.tasks`, so a test there passes with the bug. `tests/exec-at-stop` is a program of its own, run by `scripts/test.sh`.
