# macOS `hv_gic_create` Redistributor Region Is 32 MiB

Status: Observed 2026-12-12

## Symptom

QEMU's classic `virt` board places the GICv3 redistributor region at `0x080a_0000` (right below `0x0900_0000` PL011 UART, only ~15.4 MiB wide). On macOS `Hypervisor.framework`, `hv_gic_get_redistributor_region_size()` returns **33,554,432 bytes (32 MiB, `0x0200_0000`)** (supporting up to 256 × 128 KiB redistributors).

## Cause

Placing `redist_base` at `0x080a_0000` causes the GICv3 redistributor region (`0x080a_0000 .. 0x0a0a_0000`) to overlap the `0x0900_0000` peripheral MMIO window (PL011 UART, RTC, vTPM).

## Fix / Workaround

Place the GICv3 redistributor region at **`0x0a00_0000 .. 0x0bff_ffff`** (32 MiB, 64 KiB aligned), keeping `0x0800_0000` (GICD, 64 KiB), `0x0802_0000` (GIC MSI, 64 KiB), and `0x0900_0000 .. 0x09ff_ffff` (UART/RTC/vTPM/misc MMIO) completely disjoint.
