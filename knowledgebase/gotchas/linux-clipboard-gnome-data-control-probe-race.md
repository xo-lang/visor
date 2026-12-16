# GNOME guest -> Mac clipboard silently dead after login

**Status:** Observed 2026-12-15 (Debian 13, NixOS 26.05; fixed in the Xo clipboard bridge)

## Symptom

Mac -> guest paste works, guest -> Mac copy never arrives. Restarting `visor-agent` from a terminal makes it work, so it looks random.

## Cause

GNOME's mutter does not implement the wlroots/ext data-control protocol, so `wl-paste --watch` exits at once with "Watch mode requires a compositor that supports the wlroots data-control protocol". The old Python helper probed it by checking that `wl-paste --watch true` was still running after 150 ms. During login the system is busy and wl-paste had not failed yet, so the helper chose the watch. The watch then exited every second forever and the helper never fell back to polling the X11 clipboard. Writes still worked through `wl-copy`, which hid the problem.

## Fix

`guest/agent-linux/clip.xo` runs `timeout 2 wl-paste --watch true` and takes data control only on exit code 124 (still watching after 2 s). A watch that ends within 3 s twice in a row demotes to X11 polling. On GNOME the agent logs `visor-agent: clipboard via x11-poll`. KDE and COSMIC log `wayland-watch`.

## Related traps

- Rocky/AlmaLinux/RHEL 10 ship `wl-clipboard` and `xclip` only in EPEL. Without them the clipboard is dead both ways; the installer now enables EPEL. A single unavailable package also failed the old combined `dnf install python3 wl-clipboard xclip`.
- `systemd-ssh-proxy vsock/2 PORT` looks like a stdio vsock proxy but passes the socket fd over stdout (`Failed to send socket via STDOUT: Socket operation on non-socket`). `systemd-socket-proxyd` 257 rejects `vsock:2:5500` ("Failed to resolve host"). Neither replaces the python3 bridge.
