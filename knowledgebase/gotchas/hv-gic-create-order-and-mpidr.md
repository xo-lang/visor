# `hv_gic_create` Call Order, `MPIDR_EL1` Affinity, and MSI Config

Status: Anticipated (2026-12-12)

## Symptom

`hv_gic_create` returns an error, secondary vCPUs fail to receive interrupts, or PCIe VirtIO MSI-X interrupts never fire.

## Cause

Apple's in-kernel GICv3 API (`hv_gic_create`, macOS 15+) enforces strict initialization constraints:
1. Must be called **after** `hv_vm_create` and **before** any `hv_vcpu_create`.
2. At most one GICv3 instance per VM.
3. GICv3 uses affinity routing, so every vCPU's `MPIDR_EL1` register must match the ACPI `MADT` GICC MPIDR entries.
4. MSI support is only enabled when both the MSI region base address and MSI interrupt range are set on `hv_gic_config_t` prior to `hv_gic_create`.

## Fix / Workaround

In `hv/` and `vmm/`:
1. Call `hv_vm_create` → configure `hv_gic_config_t` (distributor base, redistributor base, MSI base + SPI/LPI range) → call `hv_gic_create` → map RAM → create vCPUs.
2. Generate `MADT` GICC entries directly from the exact vCPU `MPIDR_EL1` values assigned in `vmm/` so ACPI and `Hypervisor.framework` can never diverge.
