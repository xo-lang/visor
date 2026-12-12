# Gotchas

One file per gotcha: symptom, cause, and fix or workaround. Mark each entry as `Observed YYYY-MM-DD` (actually hit during development) or `Anticipated` (known in advance from platform specs/research, not yet hit in Visor).

- [virtio10-subsystem-id-ge-0x40.md](virtio10-subsystem-id-ge-0x40.md): Observed 2026-12-12: EDK2 `Virtio10Dxe` rejects modern VirtIO-PCI devices unless PCI Subsystem Device ID (`0x2E`) is ≥ `0x40` (use `0x1100` like QEMU).
- [fdt-pcie-interrupt-map-gicv3-parent-addr.md](fdt-pcie-interrupt-map-gicv3-parent-addr.md): Observed 2026-12-12: PCIe `interrupt-map` entries targeting GICv3 (`#address-cells = 2`) must include two zero parent-address cells after `phandle_gic`.
- [var-interface-param-ssa-bug.md](var-interface-param-ssa-bug.md): Observed 2026-12-12 (`xo 0.60.0`): passing a concrete `var` struct to a `var` interface parameter fails SSA verification (`XO1510`); use non-`var` interface parameters with interior `Mutex`/handle mutability.
- [edk2-armvirt-fdt-at-ram-base.md](edk2-armvirt-fdt-at-ram-base.md): Observed 2026-12-12: `edk2-aarch64-code.fd` expects its FDT at `0x4000_0000`, CFI PFlash01 at `0x0400_0000`, and sleeps in-kernel on `WFI` under `hv_gic_create`.
- [gicv3-redistributor-region-32mib.md](gicv3-redistributor-region-32mib.md): Observed 2026-12-12: `hv_gic_get_redistributor_region_size()` is 32 MiB (`0x0200_0000`), so placing it at QEMU's `0x080a_0000` overlaps `0x0900_0000` MMIO; place redistributors at `0x0a00_0000`.
- [actlr-el1-only-bit1-writable.md](actlr-el1-only-bit1-writable.md): Observed 2026-12-12: `hv_vcpu_set_sys_reg(HV_SYS_REG_ACTLR_EL1, ...)` only allows bit 1 (`EnTSO`); any other bit returns `HV_BAD_ARGUMENT` (`0xfae94003`).
- [entitlement-required-for-hypervisor-framework.md](entitlement-required-for-hypervisor-framework.md): Observed 2026-12-12: `hv_vm_create` requires `com.apple.security.hypervisor`; ad-hoc `codesign -s -` with `entitlements.plist` works locally with no root.
- [hv-gic-create-order-and-mpidr.md](hv-gic-create-order-and-mpidr.md): Anticipated: `hv_gic_create` must be called after `hv_vm_create` and before any `hv_vcpu_create`, with `MPIDR_EL1` affinity routing and MSI ranges configured up front.
- [virtio-win-audio-driver-signing.md](virtio-win-audio-driver-signing.md): Anticipated: Upstream Microsoft-signed `virtio-win` ISOs lack a WHQL-signed `virtio-snd` driver for Windows 11 ARM64; use inbox HDA/USB audio or WASAPI-over-vsock instead of unsigned `viosnd.sys`.
- [windows-installer-needs-inbox-input-before-virtio.md](windows-installer-needs-inbox-input-before-virtio.md): Anticipated: Windows 11 ARM64 Setup cannot use `virtio-input` or `virtio-scsi` until drivers are loaded; expose minimal inbox xHCI USB keyboard/pointer and attach `virtio-win` ISO during install.
