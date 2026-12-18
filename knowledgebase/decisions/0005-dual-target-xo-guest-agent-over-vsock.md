# 0005: Dual-Target Shared Xo Guest Agent over `virtio-vsock`

Status: Accepted (2026-12-12). Host-to-guest command execution amended by [ADR 0017](0017-guest-exec-control-and-file-transfer.md) (2026-12-17): gated per VM on the Mac, installers start the agent with `--allow-exec`.

## Context

A daily-driver desktop VM needs tight macOS ↔ Windows integration: bidirectional clipboard sync, automatic display resolution/DPI changes when resizing the Mac window, shared folder ergonomics, opening URLs on the host, drag-and-drop, and optional host-to-guest command execution.

## Decision

Implement both the macOS host integration handler and the Windows 11 ARM64 guest agent from **one shared Xo codebase** (`guest/agent/`), compiled natively for `darwin/arm64` and `windows/arm64`, communicating over **`virtio-vsock`** (using the signed `viosock` driver from `virtio-win`).

## Consequences

- One typed wire protocol and framing implementation shared across both OSes—zero protocol drift.
- No TCP/IP firewall or NAT configuration required for host↔guest desktop features (`vsock` works even when the guest has networking disabled).
- Also directly exercises Xo's `windows/arm64` cross-compilation target and Windows OS APIs.

## Alternatives

- **Separate C++/C# Windows service + Xo/Obj-C Mac client:** Duplicates protocol code and adds a second toolchain (MSVC/.NET) just for desktop glue.
- **TCP over virtual NIC:** Depends on guest network stack/firewall state and exposes host integration over IP.
