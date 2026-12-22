# Copies between guest and Mac reported success on short or failed writes

**Observed 2026-12-21** (code review, then reproduced in unit tests)

**Symptom:** a file dropped into a guest, fetched from it, or saved through the Mac Share folder could be cut short or empty although the copy was reported as done. A file of the same name was already gone by then.

**Causes and fixes:**

- The agents and the host ignored errors from writing a chunk, and renamed the `.visor-part` file over the target without comparing its size. Now a write error or a size that does not match fails the copy and keeps the old target (`guest/proto` `transfer_problem`, `guest/agentops` `finish_put`, `vmm/guest_ops.xo`).
- The WebDAV share wrote straight into the target, stopped at 32 MiB, and read a body without a length as empty. `PUT` now writes beside the target and renames when every byte arrived; no length is 411, a short body 400.
- The share used names percent-encoded, so `a b.txt` became `a%20b.txt`. Names are decoded once on the way in and encoded in listings.
- NAT uploads: the guest's data was acknowledged before the Mac's socket had taken it, so a slow server lost what did not fit. The receive window now follows the socket.
- virtio-fs: `RENAME2` ignored `NOREPLACE` and `EXCHANGE`, and files in a renamed folder kept their old paths.
