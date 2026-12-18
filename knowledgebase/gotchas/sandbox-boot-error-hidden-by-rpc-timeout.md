# A sandbox that failed to boot was reported as an RPC timeout 45 s later

**Observed 2026-12-17.**

`spawn_sandbox_daemon` starts `visor sandbox _serve` with piped stdio and waits for `sandbox.run.json` to name the RPC address. When `boot_vm` failed early (seen with a `--publish` port already in use), the child printed the real error to a pipe nobody read and exited. The parent kept polling until its 45 s deadline, then reported "sandbox did not publish RPC endpoint within 45s".

**Fix:** the sandbox process writes any error from `serve_sandbox_instance` (config, credential proxy setup, `boot_vm`) to `<instance>/serve-error`. The parent clears that file before spawning and checks it on every poll, so it reports "sandbox failed to start: ... address already in use" within a second.

**Rule:** a parent that waits on a child for a ready signal must also watch for its failure. Xo's std `Child` has no non-blocking wait (`xo-language-gaps.md`), so a file the child writes is the simplest signal.
