# ADR 0046: The Linux agent can start at boot

**Status:** Accepted (2026-12-25). Extends [ADR 0016](0016-linux-agent-virtio-console-port.md) and [ADR 0017](0017-guest-exec-control-and-file-transfer.md).

## Context

The Linux agent starts from the desktop's autostart folder. Until someone logs in, `visor vm exec`, `put`, `get`, `wait` and `update-agent` find no agent: a VM at its login screen or a server without a desktop cannot be driven from the Mac.

The agent also cannot simply run twice. The console port has one opener, the host talks to one agent, and a lock in the user's home folder allows one agent per user.

## Decision

- `sudo VISOR_AGENT_AT_BOOT=1 bash install-visor-tools.sh` installs `visor-agent.service` in place of the autostart entry. It is off by default. A later run of the installer keeps the choice, and `0` goes back.
- **One agent, before and after login.** There is no handover, so commands keep running when someone logs in or out.
- **It runs as the installing user**, not as root: `vm exec` means the same with and without the service.
- **It follows the session** (`guest/agent-linux/session.xo`). logind says whether the user has a graphical session, and `systemctl --user show-environment` gives the variables the desktop exported. The clipboard bridge and the commands from the Mac use these. The agent looks when the names in `/run/user/UID` change (checked every 2 s), and every 10 s while the user is logged in. An X socket alone proves nothing: the login screen has one.
- The udev rule makes that user the owner of the console port. `uaccess` works only for someone who is logged in.
- `KillMode=process`: the script of `visor vm update-agent` is a child of the agent it replaces. The script sees `VISOR_AGENT_SERVICE=1`, leaves the autostart folder alone, and lets systemd start the new agent. The unit prefers the build in `~/.local/share/visor`, where `update-agent` puts it; the installer removes that copy.
- The installer and uninstaller find running agents in `/proc`, because small servers have no `pkill`.

## Consequences

- With guest exec allowed on the Mac, commands run as that user without a login in the guest. The installer and the manual say so.
- `visor vm wait` no longer means that a desktop is up on such a VM.
- A home folder that is only unlocked at login (systemd-homed, an encrypted home) is not there yet at boot: commands may fail until then, and the agent's own files are out of reach.
- Verified 2026-12-25 on Debian 12, without a desktop and with LightDM: reboot without a login, a command running through a login, X11 login, logout, second login, a Wayland session (sway), copies in both directions, `update-agent` twice, power off.
- Verified 2026-12-28 on Fedora 45 with SELinux enforcing (no denials) and GNOME on Wayland: installation, login screen, a command running through the login, copies in both directions, `update-agent` in both start modes, switching modes, reboot, power off, uninstall. The service and the commands it runs are in the `initrc_t` domain there, not in the user's `unconfined_t`.
- Verified 2026-12-28 on Fedora 45 with GNOME (GDM) and KDE Plasma (SDDM) on Wayland: login, a command running through a logout, second login, windows and clipboard tools in each session, all with the same agent process; `update-agent` in the KDE session in both start modes. Alpine 3.25 (busybox, no systemd): installation with the desktop entry, `update-agent` twice, `put` and `get`, power off through the power button. The Mac's clipboard was not part of these runs (headless VMs).

## Alternatives

- **A root service for commands beside the desktop agent:** `vm exec` would run as root or need a way to choose the user, and the host would have to route between two agents.
- **A boot agent that ends when the desktop agent starts:** its running commands would lose their connection at every login.
- **A systemd user service with lingering:** starts at boot too, but keeps the user's whole systemd instance running, and on desktops the session's own units start in it as well.
- **On by default:** gives the Mac access to a guest at its login screen without anyone having asked for it.
