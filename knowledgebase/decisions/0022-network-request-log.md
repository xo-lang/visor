# ADR 0022: Network Request Log for Sandboxes

- **Status:** Accepted (2026-12-17)
- **Context:** With `--net-allow`, a refused request looked like an ordinary network error inside the guest ("bad address", "connection refused"). Neither the user nor the agent could tell a policy block from a real outage, which host was missing from the allowlist, or what the agent had contacted at all.

## Decision

1. **Events from the NAT itself.**
   - `net.NatSwitch` stays a pure state machine. Where it refuses something, it returns a `NatAction.Log(NetEvent)`:
     - a DNS name refused by policy;
     - a TCP SYN to an address not permitted, or to an unforwarded gateway port;
     - a UDP datagram to a refused address.
   - `HostNat` adds what only it sees:
     - DNS answers (allowed with the address, refused because every address is denied, or failed);
     - each TCP dial (allowed or failed with the error);
     - each new UDP flow.
   - Each event carries the guest's looked-up name when the address came from an allowed lookup.
2. **The reason is the rule.**
   - `NatPolicy.host_denial_reason` and `NatSwitch.ip_denial_reason` name what refused the request:
     - `not in --net-allow`
     - `matches --net-deny X`
     - `not resolved from a --net-allow name` (a bare IP under an allowlist)
     - `only --host-forward ports are reachable`
     - `no --host-forward for this port`
   - They mirror `permits_host` and `permits_dst_ip`, and unit tests pin both.
3. **Never on the data path.**
   - Events go into a 1024-entry channel with `try_send`; when the channel is full, events are dropped.
   - A writer task (`vmm.start_net_log_writer`) appends JSON lines to the file given as `UefiConfig.net_log_path`.
   - It merges repeats of the same request within 5 s (SYN and DNS retries) and rotates to `.1` past 4 MiB.
   - Sandboxes write `<instance>/net.log`. Other VMs write none unless a caller sets the path.
4. **Reading it.**
   - `visor sandbox net-log NAME [--denied] [-n N] [-f] [--json]`.
   - The MCP tool `sandbox_net_log` (always available, read-only) returns the same entries plus the active `net_allow`. An agent can then report "pypi.org is not allowed" instead of retrying.
   - The policy itself is still set only on the host.
5. Only metadata is logged: names, addresses, ports and verdicts. Request contents, URLs and TLS SNI are not.

## Consequences

- Verified 2026-12-17, Alpine sandbox with `--net-allow example.com`:
  - The log showed `example.com` resolved and connected.
  - Two lookups of `pypi.org` were refused, five seconds apart (`not in --net-allow`).
  - A bare `1.1.1.1:80` was refused (`not resolved from a --net-allow name`).
  - An unknown subdomain was refused.
  - Over MCP, `sandbox_net_log` with `denied_only` returned the `pypi.org` entry.
- With no allowlist (`--net nat`) the log is a record of everything the agent contacted.
- Times are UTC with a `Z`.
- `sandbox_reset` and `sandbox rm` delete the log with the instance.
- HTTP URLs and paths are not visible. A future HTTP proxy for the credential feature could add them.

## Alternatives

- **pcap of the virtio-net traffic.** Complete, but large, hard to read, and contains payloads.
- **Log inside the guest.** The agent controls the guest, so the record would not be trustworthy.
- **Log every packet.** Too noisy; connections and lookups are the unit people reason about.
