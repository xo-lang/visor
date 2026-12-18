# ADR 0023: MCP File Tools and Background Jobs

- **Status:** Accepted (2026-12-17)
- **Context:** Feedback from agents using `visor mcp`:
  - Writing a source file through `sandbox_exec` meant escaping it into a shell heredoc. Binary data could not be written at all.
  - Reading a large file returned it whole or not at all.
  - A long build or a dev server either held a `sandbox_exec` call open until its timeout (10 min max) or had to be hand-rolled with `nohup ... &` and polled with `cat`.
  - The idle timeout from ADR 0018 would stop a sandbox whose only activity was such a background process.

## Decision

1. **Five MCP tools, all on top of the existing exec RPC** (`vmm/sandbox_jobs.xo`), so no new `visor-sandboxd` operation and no agent update are needed, and they work on any image that has `sh`, `base64`, `tail`, `head` and `setsid`:
   - `sandbox_write_file {path, content, encoding?, mode?}`: the content goes in as stdin, written with `cat`, or `base64 -d` for binary. Parent folders are created; `mode` must be octal digits.
   - `sandbox_read_file {path, offset?, max_bytes?, encoding?}`: returns the whole file's size and one piece (default 256 KiB, at most 512 KiB, so base64 stays under the 1 MiB capture cap).
   - `sandbox_job_start {command, cwd?}`:
     - Runs the command under `setsid` (its own process group) with stdout+stderr to `/tmp/visor-jobs/<id>.out`, and returns the id at once.
     - The id is `<unix seconds>-<shell pid>`, and only digits and `-` are accepted back.
   - `sandbox_job_status {job_id?, tail_bytes?}`: state, exit code, output size and the output tail; without an id, lists every job.
   - `sandbox_job_stop {job_id}`: SIGTERM to the process group, then SIGKILL after 2 s.
2. Paths and commands are passed as `sh -c` **arguments** (`"$1"`), never pasted into the script, so nothing the agent sends is parsed as shell by Visor. The agent can run any shell it likes anyway, so this protects correctness rather than a boundary.
3. **Jobs count as use.** When the idle watchdog finds the sandbox idle, it first lists jobs. If any is running, it holds the stop and checks again 15 s later. A sandbox therefore stops between 6 s and about 21 s (with `--idle-timeout 6s`) after its last job ends. The owner lease is unaffected: closing the MCP client still stops everything.
4. Jobs live in the guest's `/tmp`. On Alpine (root in RAM) a restart clears them; on Debian the files outlast a restart but the processes do not, and `job_status` then reports `exited` with exit code -1.

## Consequences

- Verified 2026-12-17 on Alpine and Debian through `visor mcp`:
  - A script containing quotes and `$HOME` was written with mode 755 and ran.
  - 768 bytes of binary data went through base64 and came back byte-identical from offset 10.
  - A missing file and a relative path were refused.
  - A job printed ticks, which `job_status` tailed, and it ended with exit 7.
  - A second job (`sleep 300 & sleep 300`) was stopped with no `sleep` left.
  - `../x` was refused as a job id.
  - An 18 s job kept a sandbox with a 6 s idle timeout alive. A 10 s job's sandbox stopped as idle about 25 s after the job ended (with the earlier 60 s recheck that was 70 s; it is now 15 s).
- No CLI equivalent was added. `visor sandbox exec` already streams, and `put`/`get`-style CLI copies are a later item.

## Alternatives

- **New guest RPC operations (file-put/get, job table in `visor-sandboxd`).** Faster and binary-clean, but needs a guest daemon update and versioning. Worth doing if exec overhead shows up.
- **Write through the virtio-fs share.** Works only under `/workspace`, and not at all with `--no-dir`.
- **Let `sandbox_exec` return early with a handle.** That mixes two contracts in one tool, and agents handle separate tools better.
