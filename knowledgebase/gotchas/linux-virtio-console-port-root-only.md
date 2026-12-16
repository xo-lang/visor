# virtio-console ports are root-only, single-open, and need the host to say "open"

**Observed 2026-12-15** (Debian 13, Visor agent console port, ADR 0016)

- **Root-only node:** `/dev/vportNpM` is `crw------- root root`. The agent runs as the desktop user, so `open` fails without a rule. Fix: `/etc/udev/rules.d/70-visor-agent.rules` with `SUBSYSTEM=="virtio-ports", ATTR{name}=="org.visor.agent.0", TAG+="uaccess"`. The file must sort before `73-seat-late.rules` or the ACL is never applied. Check with `getfacl -p /dev/vport*p0` (want `user:<you>:rw-`). NixOS: put the same line in `services.udev.extraRules`.
- **Single open:** the Linux driver returns `EBUSY` to a second `open`, so the agent keeps one `open_rw` handle and reads and writes it from two tasks (Xo's `open_rw` file has no read buffer and no lock, so this is safe).
- **Host connected:** until the device sends `VIRTIO_CONSOLE_PORT_OPEN value=1`, guest reads return end-of-file and writes wait. The device sends it right after `PORT_NAME`.
- **Port name without NUL:** the driver appends the terminator itself; the device sends the name bytes only.
- **Node number moves:** the port showed up as `vport9p0`, not `vport0p0`; always use the `/dev/virtio-ports/<name>` link.
- **NixOS `extraRules` sorts late but still works at login:** `services.udev.extraRules` lands in `/etc/udev/rules.d/99-local.rules`, after `73-seat-late.rules`. Observed 2026-12-16 on NixOS 26.05: after a reboot the port still had `user:<you>:rw-`, because logind applies ACLs to every `uaccess`-tagged device when the session starts. A port that appears after login (driver reload) would need a re-login on NixOS.
