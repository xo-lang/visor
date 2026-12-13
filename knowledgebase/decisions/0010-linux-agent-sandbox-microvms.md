# ADR 0010: Hardware-Isolated Linux ARM64 Agent Sandboxes (`visor sandbox`)

- **Status:** Accepted (2026-12-13)
- **Context:** Running autonomous AI coding agents or untrusted build/test scripts directly on macOS exposes the host filesystem (`~/.ssh`, Keychain, browser sessions, unrelated repos) and unconstrained internet egress. macOS lacks Linux namespaces/cgroups, while Visor already provides hardware ARM64 virtualization (`Hypervisor.framework`), direct Linux kernel boot, VirtIO-FS capability-scoped folder sharing, APFS CoW cloning, and a pure-Xo userspace NAT router with domain allow/deny policy.

## Decision

1. **Dedicated Airgap-Safe Guest RPC Channel (`PL011` UART1 + `visor-sandboxd`):**
   - Cross-compile a statically linked `linux/arm64` guest daemon (`guest/sandboxd/main.xo` → `bin/visor-sandboxd`) from pure Xo with zero libc dependencies, so one binary runs identically on Debian (glibc), Alpine (musl), Ubuntu, Fedora, BusyBox, or any custom ARM64 Linux rootfs.
   - Communicate via `VSRPC:<json>\n` frames with base64-encoded `stdout`/`stderr`/`stdin` payloads (`guest/sandboxproto/proto.xo`) over a dedicated second PL011 UART (`0x09040000`, GIC SPI 50, `/dev/ttyAMA1`, only emitted in FDT when `enable_uart1: true`). Because PL011 is built into every ARM64 Linux kernel and independent of networking, `visor sandbox exec` works 100% airgapped (`--net none`) and achieves ~15 ms round-trip latency on persistent sandboxes.

2. **Pure-Xo CPIO `newc` Initramfs Overlay Injection (`vmm/cpio.xo`):**
   - Concatenate an in-memory gzipped SVR4 `070701` (`newc`) CPIO overlay containing `/usr/local/bin/visor-sandboxd` and `/visor-sandbox-init` directly onto the initrd in guest RAM (no root privileges, no `mke2fs`/`debugfs`, no mutation of cached base images).
   - `/visor-sandbox-init` (`rdinit=/visor-sandbox-init`) loads `virtio_blk`, `virtio_scsi`, `virtio_net`, `ext4`, `isofs`, `fuse`, and `virtiofs`, mounts either an ext4 rootfs disk (`debian` or any custom ARM64 disk image) or Alpine's ISO tmpfs, mounts `/workspace` via `virtiofs`, configures `10.0.2.15/24` + `10.0.2.2` DNS in 1 ms when networking is enabled, and `switch_root`s into the guest to launch `visor-sandboxd`.

3. **Security Defaults & Lifecycle Modes (`vmm/sandbox.xo`):**
   - **Default image:** `debian` (Debian 12 glibc ARM64 for Node/Python/Go/Rust/CLI agent compatibility), with `alpine` (Alpine 3.25 musl, ~1 s boot) and any custom ARM64 disk image / kernel+initrd supported (`--image <debian|alpine|PATH>`). Cached once under `~/Visor/sandboxes/images/`.
   - **Airgapped by default (`--net none`):** Zero network interface (`eth0` absent) unless the user opts into `--net-allow <domains>` (enables filtered NAT) or `--net nat`. Fixed `net/nat.xo` so IPs resolved from allowed domains in `allow_hosts` are recorded in `NatSwitch.resolved_allowed_ips` (while still enforcing `deny_hosts` and Xo's `host_net.only(...)` capability confinement).
   - **Workspace isolation:** Live VirtIO-FS mount of `--dir` (default `$PWD`) at `/workspace` (RW or `--ro`), plus `--copy` for an instant APFS `cp -cR` CoW disposable workspace copy leaving the host repo untouched.
   - **Dual lifecycle:** Ephemeral one-shot (`visor sandbox [flags] -- <cmd>` with exact exit code propagation, or interactive shell with no `<cmd>`) and persistent named sandboxes (`visor sandbox start|exec|shell|list|stop|rm`).

## Consequences

- Agents run inside a real hardware VM boundary with ~1 s ephemeral cold boot and ~15 ms persistent `exec` latency, zero host credential exposure, and verifiable domain-level egress control.
- All three OS targets (`darwin/arm64` host VMM, `windows/arm64` desktop agent, `linux/arm64` static sandbox daemon) build from one Xo repository via `./scripts/build.sh`.
