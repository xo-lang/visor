# Switching to a non-root user differs between Alpine and Debian

**Observed 2026-12-17.** Found while adding `--user` (ADR 0026).

- **Debian's `adduser` takes no busybox flags and still exits 0.** `adduser -D -u 1000 ...` printed "Option d is ambiguous" and its usage text, then returned 0, so a fallback written as `adduser ... || useradd ...` never ran and the user was never created. Try `useradd` first (missing on Alpine, so it fails properly) and fall back to busybox `adduser`.
- **util-linux `su -c` starts a new session.** With `su -s /bin/sh -c 'exec "$@"' -- agent sh bash -i`, an interactive `sandbox shell` printed "cannot set terminal process group (-1)" and "no job control in this shell". util-linux `setpriv --reuid --regid --init-groups` changes ids in place and keeps the session; it does not set HOME/USER, so set them with `env`.
- **busybox `setpriv` has no `--reuid`.** Alpine has a `setpriv` applet that only handles capabilities and `--nnp`, so testing `command -v setpriv` picks the wrong tool there. Test for the option: `setpriv --help 2>&1 | grep -q -- --reuid`. busybox `su -c` keeps the session, so the `su` fallback keeps job control on Alpine.
- **virtio-fs reported every file as uid 0.** A non-root user could write in `/workspace` but `chmod` failed with "Operation not permitted" (only the owner may chmod), and git rejects a repository owned by another user. The device now reports the sandbox user's uid, and `/etc/gitconfig` sets `safe.directory = *`.
