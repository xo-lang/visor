# ADR 0032: What a Guest's Network Can Reach on the Mac

- **Status:** Accepted (2026-12-21)

## Context

The NAT opens the guest's connections with the Mac's own sockets. `127.0.0.1` seen from there is the Mac: a guest with `--net nat` that sent a packet to `127.0.0.1` through the gateway, or that resolved an allowed name to a loopback address, reached every service on the Mac's loopback, including Visor's own unauthenticated control ports. It also reached every machine the Mac reaches (home router, NAS, VPN). An unknown `--net` value was shown as "airgapped" but gave a full NAT, and an empty `--net-allow ""` meant no filter.

## Decision

1. **Never reachable, for any guest and any mode:** `0.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`, and `224.0.0.0` and up. The way to a Mac service is `--host-forward`.
2. **Private networks** (`10/8`, `172.16/12`, `192.168/16`, `100.64/10`) are closed to **sandboxes** and open to desktop VMs, whose user expects their printer and NAS. `--net-lan` opens them for a sandbox; an address or CIDR in `--net-allow` opens just that one.
3. The check is on the address that is dialed. The name is resolved once, the answer checked, and that address used, so a name cannot resolve to something else a moment later. DNS answers with a closed address are refused too.
4. **Fail closed:** an unknown network mode is an error (exit 2 in the CLI, a refused start for a saved config), and so is an empty `--net-allow` or `--net-deny`.
5. **Control port (`--control-addr`):** the connection ends at the first line that is not a JSON object. A web page can make a browser POST to a loopback port, and the body could be a command; the HTTP request line now ends it. The sandbox RPC port already ended there.

## Consequences

- A sandbox made with `--net nat` before this change loses access to private networks when it next starts with the new version. Make it again with `--net-lan` if it needs them.
- Another program of the same Mac user can still use the control port. It can also read the VM's disk, so a token would not keep it out.

## Alternatives

- A token or a Unix socket for the control port: breaks the documented `--control-addr` JSON API (ADR 0017) for scripts, and protects only against what already runs as the user.
- Closing private networks for desktop VMs too: breaks file servers and printers for people who did not ask for a sandbox.
