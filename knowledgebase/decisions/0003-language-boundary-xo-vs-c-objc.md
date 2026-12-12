# 0003: Language Boundary — Xo Core with Minimal C / Objective-C Shims

Status: Accepted (2026-12-12)

## Context

Visor should use **Xo** as much as possible—both for safety/maintainability and to stress-test Xo on real systems programming—**but only where Xo is genuinely better than C, C++, or Objective-C equivalents**.

## Decision

Split the codebase cleanly along ABI boundaries:

1. **Xo (~85–88% of codebase, built with `--backend=llvm` for hot paths):**
   - VMM vCPU supervisor, VM-exit dispatch, SMP coordination, and timers (`vmm/`)
   - Virtual board, GPA layout, FDT/ACPI table generation, PCIe ECAM, PL011 (`board/`)
   - vTPM 2.0 CRB register/MMIO state machine (`tpm/`)
   - VirtIO-PCI transport and all VirtIO device emulators (`virtio/`)
   - Sparse/CoW storage, ballooning/reclamation policy, auto-freeze, and snapshot/restore (`storage/`, `vmm/`)
   - Host + Windows ARM64 guest desktop agent (`guest/agent/`)
2. **Thin C shims (~5%, linked via `use c`):**
   - `hv/`: flat wrapper around `Hypervisor.framework` (`hv_vm_*`, `hv_vcpu_*`, `hv_gic_*`).
   - `tpm/`: flat wrapper around `libtpms`.
3. **Thin Objective-C shim (~7%, linked via `use c`):**
   - `ui/`: `AppKit` (`NSWindow`, `NSEvent`, HiDPI scale), `CAMetalLayer` scanout blit, and `CoreAudio` output.
4. **Reuse existing battle-tested binaries/drivers:**
   - EDK2 ARM64 UEFI firmware (`QEMU_EFI.fd` / `AAVMF`), `libtpms`, and Red Hat's Microsoft-signed `virtio-win` ARM64 drivers.

## Consequences

- Avoids C/C++ memory-safety and concurrency bugs in the VMM's largest attack surface (virtqueue parsing, MMIO decoding, ACPI/PCIe state, storage, IPC) without Go's GC pauses or `cgo` call overhead.
- Avoids fighting Apple's Objective-C runtime (`AppKit`/`Metal`) from Xo where Obj-C is strictly cleaner.
- Surfaces real Xo systems-programming gaps cleanly in `knowledgebase/infrastructure/xo-language-gaps.md` so language improvements can be planned intentionally.

## Alternatives

- **All C/C++ or Rust:** Loses Xo dogfooding and misses the chance to test and strengthen Xo on real systems workloads.
- **100% Xo including raw Cocoa `objc_msgSend` bindings:** High maintenance burden with no advantage over ~500 lines of clean Objective-C.
