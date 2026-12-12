# 0002: Use `Hypervisor.framework` (+ `hv_gic_create`) over `Virtualization.framework` or Software Emulation

Status: Accepted (2026-12-12)

## Context

We want a full desktop Windows 11 ARM64 experience on macOS (Apple Silicon) that runs at native CPU speed, stays memory-efficient when macOS is the primary OS, and handles Windows 11 compliance (UEFI, Secure Boot, TPM 2.0) cleanly.

## Decision

Build Visor on Apple's low-level **`Hypervisor.framework`** (including macOS 15+'s hardware-backed in-kernel GICv3 via `hv_gic_create`) with our own Xo VMM, EDK2 ARM64 UEFI, `libtpms` vTPM 2.0, and VirtIO-PCI devices.

## Consequences

- **Native CPU speed (~95–99%)** on Apple Silicon with SMP, hardware MMU, NEON/FP, and in-kernel GICv3 interrupts (no software GICv3 emulator needed).
- **Full Windows 11 compliance:** We can expose a real vTPM 2.0 CRB device (`libtpms`) and Secure Boot NVRAM variables so unmodified Windows 11 ARM64 installs and updates cleanly.
- **Full memory & power control:** Sparse `mmap` guest RAM, custom `virtio-balloon` + `madvise` reclamation, zero-CPU idle vCPU freeze, and custom VM memory snapshot/restore.
- **Higher initial engineering cost** than wrapping `Virtualization.framework`: we must implement PCIe ECAM, ACPI table generation, VirtIO-PCI transport/devices, and minimal xHCI input in Xo.

## Alternatives

- **`go-linux` / `unkernel`-style software emulation:** Impossible for closed-source `ntoskrnl.exe` (both technically and legally), and software CPU/MMU emulation is far too slow for a desktop OS.
- **Apple `Virtualization.framework` (`VZVirtualMachine`):** Much less code upfront, but provides no public vTPM 2.0 device for Windows 11 (requiring installer hacks and breaking TPM-dependent features) and gives limited control over custom memory reclamation and VM snapshotting.
