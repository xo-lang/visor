# 0015: Linux agent clipboard in Xo, TCP compat bridge as the python3-free transport

**Status:** Accepted (2026-12-15)

## Context

The Linux guest agent (`guest/agent-linux`) ran two Python programs: a vsock bridge (Xo's `std/net` has no `AF_VSOCK`) and a clipboard helper. A clipboard test on six distros found guest -> Mac copy broken on GNOME (Debian 13, NixOS) after a fresh login: the helper's 150 ms `wl-paste --watch` probe raced the login and picked a watch that GNOME's mutter cannot serve (no data-control protocol), so nothing was ever reported. Guests without `python3` (NixOS by default) had no agent connection at all.

Native vsock from Xo was investigated and is not reachable today:

- `use c` with a vsock shim builds only on a Linux host (Xo does not cross-link C from macOS) and links glibc dynamically, which breaks the static agent on NixOS.
- `systemd-ssh-proxy vsock/2 PORT` hands the connected fd back over stdout with `SCM_RIGHTS` (OpenSSH `ProxyUseFdpass`), so it is not a stdio relay.
- `systemd-socket-proxyd` (systemd 257) cannot target a vsock address.
- `use go` was removed from Xo (0.55), and `std/native/llrt/sock` is not importable outside std.

## Decision

1. Move the clipboard helper into the agent, in Xo (`guest/agent-linux/clip.xo`). It picks `wayland-watch` only when `timeout 2 wl-paste --watch true` exits 124 (still watching, so data control works), otherwise polls the X11 clipboard (mutter bridges Xwayland and Wayland), otherwise writes with `wl-copy`. A watch that exits within 3 s twice in a row is demoted to X11 polling, and a session or tool that appears later is picked up within 2 s.
2. Keep vsock through the python3 bridge when `python3` exists; otherwise dial the host's TCP compat bridge at `10.0.2.2:5500` (pure Xo).
3. Run the TCP compat bridge for every guest by default (it was Windows only). `VISOR_AGENT_TCP_COMPAT=0` turns it off.
4. The installer enables EPEL on RHEL-family systems for `wl-clipboard` and `xclip` (`VISOR_NO_EPEL=1` skips it) and installs dnf packages one at a time.

## Consequences

- Clipboard works both ways on Debian 13, openSUSE Tumbleweed, Rocky 10.3, Pop!_OS 24.04 (COSMIC), Kali (Xfce/X11) and NixOS 26.05 after a real reboot and login.
- Without python3 the agent needs the VM network (NAT). A VM with no network and no python3 still has no agent.
- The TCP bridge is reachable from any process in the guest, as vsock is; it adds no new trust boundary.

## Alternatives

- A virtio-console (virtio-serial) port for the agent: pure Xo on both sides and no network needed. Larger device work; the next step if no-network VMs without python3 matter.
- `AF_VSOCK` in Xo's `std/net` (`vsock:CID:PORT`): the clean long-term fix (xo-language-gaps item 10).
- A static Go or C helper binary: adds a build toolchain and a language boundary for one socket call.

**Update 2026-12-16:** both alternatives landed. ADR 0016 added the virtio-console port, and Xo 0.63.0's `vsock:CID:PORT` dial replaced the python3 bridge, so the agent needs no python3 at all.
