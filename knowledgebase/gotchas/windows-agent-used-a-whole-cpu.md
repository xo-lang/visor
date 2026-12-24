# The Windows agent uses a whole CPU all the time

**Observed 2026-12-23** (agents built with Xo 0.66.0; Windows 11 guest, 4 CPUs)

**Symptom:** `visor-agent.exe` uses 96 to 100% of one CPU, mostly kernel time spread over three or four threads, from its start, with nothing to do.

**Cause:** in Xo's Windows runtime, not in the agent. `Child.read` on a quiet child looks at the pipe again every 1 ms (`std/native/llrt/proc.xo`, `step_wait`). The event loop turns a wait under 1 ms into no wait at all (`poll.xo`, `wait_events`), so each of those milliseconds is spent asking the completion port again and again. The agent always has such a read: the output of its clipboard helper. Stack samples of the threads show `np_poll` and `GetQueuedCompletionStatusEx`, with status `0xC00000D9` (the pipe is empty) left in a register.

**Fix in Visor:** `read_pipe` in `guest/agentops/ops.xo` reads with a deadline of 2 ms and sleeps when there is nothing: 60 ms for the clipboard helper, 10 ms for the output of commands and for the vsock bridge. Guests need `visor vm update-agent VM`.

**Measuring it:** not with `vm exec`: with an older agent the measuring command's own pipe makes the agent spin. Start a detached process that writes the result to a file.

**When Xo fixes its runtime** (0.66.1 does not): replace `read_pipe` by plain reads and check the agent's CPU time.
