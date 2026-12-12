# 0006: Pure-Xo User-Space NAT Stack over `vmnet.framework`

Status: Accepted (2026-12-12)

## Context

Windows 11 ARM64 needs network connectivity (`virtio-net`, Device ID 1) for Windows Update, browser access, SMB/RDP, and general desktop use, while giving Visor strict policy control (offline/airgap mode, host allowlists/denylists, no unintended LAN snooping).

## Decision

Implement a pure-Xo user-space virtual router and NAT engine (`net/nat.xo`) wired to `virtio/net.xo` using Xo's standard `std/net` / `std/udp` sockets rather than Apple's `vmnet.framework`.

## Consequences

- **Works with ad-hoc `codesign -s -` signing:** Unlike `com.apple.vm.networking` (a restricted Apple entitlement required for `vmnet.framework` in shared/NAT modes without root), unprivileged `std/net` + `std/udp` sockets work locally out-of-the-box for any open-source developer building Visor.
- **Built-in virtual gateway services (`10.0.2.2/24`):** Visor provides deterministic DHCP (`10.0.2.15`), ARP, ICMP echo/UDP, DNS proxy (`10.0.2.3`), and user-space TCP proxy cleanly in Xo.
- **Explicit egress policy:** Because Visor terminates guest L3/L4 flows in Xo before opening host sockets, `--net none`, domain/CIDR allow/deny rules, and packet telemetry are straightforward to enforce.
- **Tradeoff:** Raw L2 bridged mode and kernel ICMP sockets without user-space handling are out of scope unless a future optional root/privileged helper is added.

## Alternatives

- **Apple `vmnet.framework`:** Requires Apple's restricted `com.apple.vm.networking` provisioning profile (cannot be self-signed with `codesign -s -`) or running the entire VM as `root`. Rejected for Visor's zero-friction local developer build.
- **TUN/TAP kernel extension / `utun`:** Requires root privileges and host routing setup. Rejected.
