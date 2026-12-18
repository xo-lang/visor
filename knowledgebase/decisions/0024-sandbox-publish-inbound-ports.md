# ADR 0024: `--publish` to Reach Sandbox Ports from the Mac

- **Status:** Accepted (2026-12-17)
- **Context:** An agent that starts a dev server, a docs preview or an API in a sandbox had no way to show it to the user. The NAT only relayed connections the guest started (plus `--host-forward`, guest to Mac). The usual workaround (`sandbox exec -- curl`) does not help a browser.

## Decision

1. **`--publish [HOST_IP:]HOST_PORT:GUEST_PORT`** (or `-p`, or a single `PORT` for both; repeatable or comma-separated) on `visor sandbox`, `sandbox start` and `visor mcp`.
   - The Mac listens on `127.0.0.1:HOST_PORT` unless an IPv4 address is given.
   - `0.0.0.0` exposes the sandbox to the LAN and must be typed explicitly.
2. **The NAT opens the connection into the guest** (`NatSwitch.open_inbound`).
   - For each accepted connection it sends a SYN from the gateway `10.0.2.2` (an ephemeral port from 49152) to the guest. On the guest's SYN-ACK it ACKs and emits `TcpInboundReady`.
   - From then on the flow is an ordinary established flow: same windowing, retransmit and relay code (`HostNat.pump_tcp`, factored out of the outbound path).
   - A guest RST closes the Mac connection; a guest that does not answer within 5 s gets a RST and the connection is closed.
   - No guest daemon change is needed, and traffic stays on virtio-net.
3. **The target is the guest's `127.0.0.1`.**
   - The sandbox init sets `net.ipv4.conf.{all,eth0}.route_localnet=1`, so Linux accepts the gateway's packets addressed to 127.0.0.1 and answers them over eth0.
   - Servers bound to `localhost`, the default for Vite, Next.js, `python -m http.server --bind 127.0.0.1` and many others, are therefore reachable as well as ones on `0.0.0.0`.
   - Only the NAT can put packets on that link, so this exposes nothing else.
4. **Host-side connection types.** Accepted connections are std `ServerConn`, dialed ones `Conn`, so the relay holds a `PeerConn` enum. `ServerConn` has no `close_write`, so the guest's FIN closes the Mac connection fully (see `xo-language-gaps.md`).
5. **Networking.** Publishing turns the sandbox's NIC on in host-only mode when it had no network (as `--host-forward` does): nothing outside is reachable unless `--net`/`--net-allow` say so.
6. **Startup errors.** A port that cannot be bound fails the boot. The sandbox process now writes `<instance>/serve-error`, which `spawn_sandbox_daemon` watches, so the error is shown immediately (it used to show up as "did not publish RPC endpoint within 45s").

## Consequences

- Verified 2026-12-17:
  - **Alpine** (`nc` servers): a server on `0.0.0.0:8000` and one on `127.0.0.1:8001` both answered `curl` through their published ports.
  - **Throughput:** a 200 MiB transfer came back byte-identical (same MD5) in 0.32 s, about 625 MB/s.
  - **Debian** (`python3 -m http.server`): 100 sequential and 100 parallel requests succeeded on each of the two ports, 400 of 400.
  - **Refused and busy ports:** a port with no listener gave curl an empty reply at once. A host port already in use failed the start in 0.6 s with "address already in use".
  - **Binding:** `lsof` showed the listener on `127.0.0.1` only.
  - **Unit tests:** `net/nat_test.xo` covers the handshake, stray ACKs, data in both directions, guest RST, abort, and spec parsing.
- busybox `nc -lk` re-listens between connections and drops some requests that arrive in that gap. That is the server's doing, not the relay's.
- Not yet available for full VMs (`visor run`): `UefiConfig.publish` exists, but only sandboxes set it. A VM would use `publish_to_loopback: false` (target its LAN address) unless its guest sets `route_localnet`.
- UDP is not published.

## Alternatives

- **Tunnel through `visor-sandboxd`** (the guest dials back out for each connection). Needs guest code and a token handshake, and only works in sandboxes.
- **Relay over the UART RPC.** Too slow for page loads.
- **Target the guest's LAN address only.** Simpler, but every localhost-bound dev server would look broken.
