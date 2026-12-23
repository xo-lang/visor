# Binary input for a command in a desktop VM arrived damaged

**Observed 2026-12-23** (Visor v0.3.82, Windows 11 guest; Linux desktop guests take the same path)

**Symptom:** `visor vm exec VM --stdin-file FILE` gave the command 1,858,376 bytes for a file of 1,000,000 random bytes, the same wrong bytes each time, and no error. Text files arrived right.

**Cause:** `cmd/visor/vmops.xo` put the file into the JSON request with `to_str_lossy`, which replaces every byte that is not valid UTF-8 with U+FFFD (three bytes).

**Fix:** input that is not valid UTF-8 goes as base64 in `stdin_b64` of `GuestExec` (`exec_stdin_json` in `vmm/control.xo`). `Stats` has `"exec_stdin_b64":true`, and `vm exec` refuses binary input for a running VM without it, because an older Visor would ignore the field and run the command with no input.

**Still text only:** the `stdout` and `stderr` of the reply. Write binary output to a file in the guest and copy it with `visor vm get`.
