# ADR 0020: Confined Guest Shares (No Symbolic Link Is Followed on the Host)

- **Status:** Accepted (2026-12-17)
- **Context:** virtio-fs and the WebDAV share served the host folder through std's `os.fs.sub(dir)`. That only rejects `..` in the text of a path; the OS still follows symbolic links. A link in the shared folder that points outside it was therefore a way out, for reading and for writing. Verified 2026-12-17 with v0.3.72: with `share/abs-link -> outside/secret.txt`, `cat /workspace/abs-link` in a sandbox printed the outside file, and `echo PWNED > /workspace/abs-link` overwrote it. Such links arrive with a cloned repository, a dotfiles folder or a `--copy` clone, which keeps them. A guest could also rename an existing link over a file it had just been allowed to open, so checking paths in Xo before each call cannot close the hole. Separately, the guest saw every file as 0666 and every folder as 0777, `chmod` did nothing, and creating a link failed with ENOSYS, which breaks `./configure`, `node_modules/.bin` and `ln -s`.

## Decision

1. **Confined calls in C** (`hv/visor_cfs.c`, about 250 lines). This is the thin libc boundary that ADR 0003 allows, because std has no way to say "do not follow links" (see `xo-language-gaps.md`).
   - The share root is opened once as a directory descriptor.
   - Every operation opens the path's parent folder with `openat(root, parent, O_DIRECTORY | O_NOFOLLOW_ANY)`, which fails if any component is a link, then acts on the last name with an `*at` call that does not follow a link there: `O_NOFOLLOW`, `AT_SYMLINK_NOFOLLOW`, `unlinkat`, `renameat`, `readlinkat`, `symlinkat`, `fchmodat`.
   - `open` accepts regular files only, so a FIFO or a device in the share cannot block or leak.
   - C also rejects `..`, `.` and absolute paths, as a second wall behind Xo's own check.
2. **`vmm.ConfinedFsBackend`** implements `virtio.FsBackend` on those calls; the old `HostFsBackend` is removed. File contents still go through std `File`: the confined descriptor is reopened as `/dev/fd/N`, which on macOS is `dup(N)`, so the `File` is the checked file, not a path. The WebDAV share (`vmm/host_services.xo`) uses the same backend; it leaves links out of listings and answers 404 for them, because WebDAV cannot represent a link.
3. **Links reach the guest as links.**
   - The device reports `S_IFLNK` and `DT_LNK`, answers `FUSE_READLINK` and implements `FUSE_SYMLINK`. The guest kernel resolves links inside the guest, so an absolute target points into the guest's own filesystem, and relative links within the share work as before.
   - Links the guest creates are safe for the same reason: the host never follows any link.
4. **Execute bits.**
   - Files are shown as 0666 (0444 read-only) plus the host's execute bits.
   - `SETATTR` with a mode changes only the execute bits on the host. The guest believes the file is 0666, so `chmod +x` arrives as 0777; that must not make the host file world-writable.

## Consequences

- Verified 2026-12-17 in an Alpine sandbox:
  - **Blocked:** reading or writing an absolute link to an outside file, traversing a relative link to an outside folder, and renaming the link over a regular file and then writing. The outside file stayed unchanged.
  - **Now work:** in-share relative links, `ln -s`, `chmod +x` (the script runs; the host mode goes from 0644 to 0755), and nested mkdir, rename and remove.
  - **Tests:** unit tests in `vmm/confined_fs_test.xo` (`--real`) cover each case, plus the WebDAV handler; `virtio_test.xo` checks the attribute encoding.
- **Throughput:** across alternating runs, a 512 MiB sequential write measured 574 to 766 MB/s on this build and 626 to 758 MB/s on v0.3.72. Reads measured 2.1 to 2.2 GB/s on both, and creating or reading 2000 small files took 1.0 to 1.3 s on both. A single-component path uses the root descriptor directly, with no extra `dup`.
- **Build:** the shim is compiled with `-Winfinite-recursion`. A slip that made `put_parent` call itself spun every nested-path operation, and `-Wall` did not catch it; the `--real` tests did, through `scripts/test.sh`'s CPU-time limit.
- A link in the share that points outside it is now dangling in the guest. That is the intended behaviour, but it can surprise someone who relied on it; they should share the target folder itself instead.
- macOS 11 or later is required for `O_NOFOLLOW_ANY`; Visor already targets macOS 15.

## Alternatives

- **Check each path component in Xo before the call.** A guest rename between the check and the open still wins.
- **Resolve with `realpath` and compare prefixes.** Same race, and it breaks shares reached through a link such as `/tmp`.
- **Refuse every link (no `FUSE_READLINK`).** Safe but breaks in-repo links (`node_modules/.bin`, monorepo packages).
- **Do it in std (`Fs.sub` with Go `os.Root` semantics).** This is the right long-term home and is proposed in `xo-language-gaps.md`; the shim can go once std has it.
