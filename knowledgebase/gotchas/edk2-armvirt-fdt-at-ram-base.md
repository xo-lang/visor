# EDK2 `ArmVirtQemu` Boot Expectations (FDT at `0x4000_0000` & In-Kernel WFI)

Status: Observed 2026-12-12

## Symptom / Observation

When booting Homebrew's `edk2-aarch64-code.fd` (`edk2-stable202408`) + `edk2-arm-vars.fd`:
1. `ArmVirtQemu` reads its Flattened Device Tree (FDT) from the fixed base of guest RAM (`0x4000_0000`), not an arbitrary address in `X0`.
2. Flash 0 (`0x0000_0000`, 64 MiB) must be mapped `MEM_RX` (read+exec), while Flash 1 (`0x0400_0000`, 64 MiB) needs CFI PFlash01 emulation (`board/pflash.xo`) so UEFI variable storage initializes without stalling.
3. With `hv_gic_create`, guest `WFI` sleeps directly inside Apple's kernel hypervisor rather than exiting to userspace—the entire 5-second UEFI shell countdown generated only ~5,100 exits (mostly timer ticks) with near-zero host CPU.

## Fix / Workaround

- Always write the FDT to offset `0` of guest RAM (`0x4000_0000`) and keep `X0 = 0x4000_0000`.
- Because `WFI` sleeps in-kernel, any future interactive stdin/input thread must assert the corresponding GIC SPI (`hv_gic_set_spi`) or call `hv_vcpus_exit` to wake a sleeping vCPU immediately.
