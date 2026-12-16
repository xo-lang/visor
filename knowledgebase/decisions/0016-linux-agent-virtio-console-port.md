# ADR 0016: virtio-console port as the Linux agent's first transport

**Status:** Accepted (2026-12-15)

## Context

ADR 0015 left one gap: the Linux agent reaches vsock only through a python3 bridge (Xo's std/net has no `AF_VSOCK` in the released toolchain), and its fallback is the TCP compat bridge at `10.0.2.2:5500`, which needs the VM network. A guest with no python3 (NixOS by default, minimal installs) and no network had no agent at all.

## Decision

- Add a pure-Xo VirtIO console device (`virtio/console.xo`, device ID 3, PCI 00:0d.0) in multiport mode with one port named `org.visor.agent.0`. It answers `DEVICE_READY` with `DEVICE_ADD`, `PORT_READY` with `PORT_NAME` then `PORT_OPEN` (host always connected), tracks the guest's `PORT_OPEN`, and never sends `CONSOLE_PORT`, so it never becomes `hvc0`.
- Attach it only for Linux guests (`guest_os == "linux"` or a direct kernel boot) and only when the host agent is enabled, so Windows VMs see no new PCI device.
- The machine loop pumps agent frames between `AgentChannel.console_tx_ch` and the device (backpressure at 256 KiB of undelivered bytes) and decodes guest bytes with a `FrameStream` that restarts when the port's session counter changes (guest reopen or device reset).
- Host -> guest routing follows the transport the guest last spoke on: console while it is open and was used last, then the existing vsock/TCP rule.
- The agent dial order becomes: console port (`/dev/virtio-ports/org.visor.agent.0`, one `open_rw` handle; the driver allows a single open), vsock through python3, TCP compat bridge.
- The installer writes `/etc/udev/rules.d/70-visor-agent.rules` (`TAG+="uaccess"`) so the desktop user, not only root, can open the port.
- Device snapshots carry the console state as an optional field, so snapshots taken before this change still restore.

## Consequences

- Verified 2026-12-15 on Debian 13: the agent holds `/dev/vport9p0`, no python bridge or TCP socket; with `nmcli networking off`, clipboard passed both ways and DropFile delivered.
- NixOS cannot take the installer's udev rule (store-managed `/etc/udev`); the manual's `configuration.nix` block adds it with `services.udev.extraRules`.
- One more PCI slot (13) is used on Linux guests.

## Alternatives

- Native `AF_VSOCK` in Xo: implemented on the Xo branch `vsock-dial` (Xo ADR 0824, `os.net.dial("vsock:CID:PORT")`) and verified from a Visor guest against host CID 2, but Visor builds with the released Xo, so the agent can switch only after an Xo release. The console port stays useful regardless, since it needs no vsock module.
- A static helper binary in C: rejected under ADR 0003 (a C program for logic Xo can do).
- Opening the port mode 0666: rejected; any local user could drive the host agent.
