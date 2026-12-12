# 0004: 2D Retina Desktop Scope (No 3D DirectX Gaming Acceleration)

Status: Accepted (2026-12-12)

## Context

The primary use case is a fast, memory-efficient Windows 11 desktop on macOS for productivity, dev tools, browsers, and everyday Windows apps—not 3D gaming or GPU-heavy CAD.

## Decision

Target a **high-refresh (60–120 Hz) 2D HiDPI/Retina desktop** using:
- **`virtio-gpu` 2D** in the VMM,
- Red Hat's Microsoft-signed **`viogpudo`** WDDM display-only ARM64 driver inside Windows, and
- Zero-copy dirty-rect blitting into a macOS Metal **`CAMetalLayer`** on the host.

Explicitly treat **3D DirectX 11/12 → Metal GPU virtualization** as out of scope.

## Consequences

- Eliminates the need to write, maintain, and EV/WHQL-sign a custom Windows WDDM kernel + user-mode DirectX driver and shader compiler (a multi-year project that is VMware Fusion's and Parallels' main complexity).
- Keeps guest and host GPU memory usage tiny when macOS is the primary OS.
- Users who need 3D DirectX gaming or CAD should use VMware Fusion or Parallels.

## Alternatives

- **Custom WDDM DirectX → Metal driver:** Multi-year effort, requires WDK + Microsoft WHQL signing (or disabling Driver Signature Enforcement), not needed for the target workload.
- **Software rendering without `viogpudo` (UEFI GOP framebuffer only):** Stuck at fixed boot resolution with poor scaling and slow redraws.
