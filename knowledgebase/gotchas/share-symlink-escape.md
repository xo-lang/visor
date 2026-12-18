# A symbolic link in a shared folder let the guest read and write outside it

**Observed 2026-12-17.** Fixed by ADR 0020.

Shares were served through std's `os.fs.sub(dir)`. It looks like a capability boundary, but it only rejects `..` in the text of a path; the OS follows symbolic links. With `share/abs-link -> /some/outside/file`:

- `cat /workspace/abs-link` in the guest printed the outside file.
- `echo PWNED > /workspace/abs-link` overwrote it.
- `mv abs-link f.txt` followed by a write to `f.txt` did the same, so a per-path check before each operation would not have been enough.
- A link to a folder (`rel-dir -> ../outside`) showed up as a small file and could not be traversed. That was luck, not design.

This affected every virtio-fs share (`visor sandbox --dir`, `--copy` clones, which keep links, and `visor run --share-dir`) and the WebDAV share for Windows guests. Links arrive with cloned repositories, dotfiles and build trees.

**Rule:** never give a guest a path-based std `Fs` over host files. Use `vmm.ConfinedFsBackend`, which resolves under a root descriptor with `O_NOFOLLOW_ANY` and `*at` calls.

**Check:** `vmm/confined_fs_test.xo` (`xo test --real ./vmm`), or a sandbox on a folder holding a link to an outside file: the guest sees a link it cannot follow out of the share.
