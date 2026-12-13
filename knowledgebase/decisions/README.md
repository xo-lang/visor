# Decisions (ADRs)

Numbered Architecture Decision Records. Add a new `NNNN-short-kebab-title.md` and index it here whenever a significant architectural or design choice is made.

- [0001-name-visor.md](0001-name-visor.md): Accepted (2026-12-12): Name the repository `xo-lang/visor`, CLI `visor`, and macOS app `Visor.app`.
- [0002-hypervisor-framework-over-virtualization-framework.md](0002-hypervisor-framework-over-virtualization-framework.md): Accepted (2026-12-12): Use macOS `Hypervisor.framework` (+ `hv_gic_create`) rather than `Virtualization.framework` or software CPU emulation.
- [0003-language-boundary-xo-vs-c-objc.md](0003-language-boundary-xo-vs-c-objc.md): Accepted (2026-12-12): Write VMM core, devices, memory management, and agents in Xo (~85–88%); keep C/Objective-C strictly to thin Apple ABI and C-library shims.
- [0004-2d-retina-desktop-scope-no-3d-gaming.md](0004-2d-retina-desktop-scope-no-3d-gaming.md): Accepted (2026-12-12): Target a fast 2D Retina desktop (`virtio-gpu` + Metal `CAMetalLayer`); explicitly exclude 3D DirectX gaming/CAD drivers.
- [0005-dual-target-xo-guest-agent-over-vsock.md](0005-dual-target-xo-guest-agent-over-vsock.md): Accepted (2026-12-12): Build the host and Windows ARM64 guest integration agent from one shared Xo codebase over `virtio-vsock`.
- [0006-userspace-nat-over-vmnet.md](0006-userspace-nat-over-vmnet.md): Accepted (2026-12-12): Terminate `virtio-net` frames in a pure-Xo user-space NAT/DHCP/DNS/TCP router (`net/nat.xo`) rather than `vmnet.framework` (avoids restricted `com.apple.vm.networking` entitlement).
- [0007-virtio-snd-and-coreaudio-audio-path.md](0007-virtio-snd-and-coreaudio-audio-path.md): Accepted (2026-12-12): Implement Modern VirtIO-SND (PCI `00:0B.0`) in pure Xo backed by a thin non-blocking CoreAudio `AudioQueue` output shim (`AudioToolbox`).
- [0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md](0008-per-device-concurrency-zero-copy-metal-and-unshared-spis.md): Accepted (2026-12-13): Split global VMM bus lock into per-device mutexes with async VirtIO-BLK and event-driven input/GPU fibers, zero-copy unified-memory Metal scanout + hardware cursor, dedicated unshared PCIe GIC SPIs (`35..49`), and VirtIO-NET `CSUM`/`HOST_TSO4` offloads.
