# A command could get part of its input twice

**Observed 2026-12-23** (Visor v0.3.80, Xo 0.65.3)

**Symptom:** of 300,000 bytes given to a command in a sandbox, 365,536 arrived: a block of 64 KiB was there twice. It happened only now and then, and the exit code was 0. Every version with `exec` input was affected, for inputs larger than a pipe holds (64 KiB).

**Cause:** data given with `cmd.stdin(data)` is written by whichever task waits for the child's output (`feed` in Xo's `std/native/llrt/proc.xo`), without a lock. `visor-sandboxd` and the desktop agent read stdout and stderr in two tasks, so both could write the same block. Outside of Visor, a small program that does the same got a wrong copy in 5 to 32 of 100 runs, on macOS and on Linux; with one reader it never did.

**Fix:** `guest/sandboxd/main.xo` and `guest/agentops/ops.xo` write the input with `child.write` in a task of its own and then close it. The test in `guest/agentops/ops_test.xo` fails with `cmd.stdin`.

**When you write code that runs commands:** do not use `cmd.stdin(data)` together with `spawn` and two reading tasks with Xo older than 0.66.1, which fixes it (one task at a time feeds the input there). `run`, `output` and one reading task were always fine. `scripts/build.sh` still accepts 0.66.0, so the code keeps its own writing task.
