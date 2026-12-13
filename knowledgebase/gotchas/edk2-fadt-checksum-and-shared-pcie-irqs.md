# Real Linux ARM64 Boot Gotchas: FADT Checksum, Shared PCIe INTx SPIs, and Dual Input Routing

Status: Observed 2026-12-12 (Alpine Linux 3.25.0 `aarch64`, Kernel `7.3.7-1-virt`, EDK2 `edk2-stable202408`)

## 1. EDK2 `ADD_CHECKSUM` Rejects Pre-Checksummed `FADT` (`FACP`)
- **Symptom:** EDK2 installed `APIC`, `GTDT`, `MCFG`, `SPCR`, and `TPM2`, yet Linux logged `ACPI: Failed to get FADT table, AE_NOT_FOUND` and panicked in `nr_free_zone_pages` after failing to fall back to DT.
- **Cause:** `board/acpi.xo` called `finalize_table()` on `FADT` (writing a non-zero checksum at offset `+9`) AND emitted a QEMU `loader_add_checksum` command after patching `X_DSDT`. EDK2's `CalculateCheckSum8` overwrites byte `+9` with `0 - sum(table)` assuming byte `+9` starts at `0`; starting non-zero leaves the final byte sum equal to `-old_sum != 0`.
- **Fix:** Leave `FADT[9] = 0` before `loader_add_checksum` (same as `XSDT` and `RSDP`), with regression test in `board/board_test.xo`.

## 2. Shared PCIe INTx SPIs (`35..38`) Must Be Wired-OR
- **Symptom:** Linux booted into OpenRC userspace (`7.3.7-1-virt`) and stalled at `* Mounting modloop ... * Verifying modloop` while `virtio-gpu` cursor flushes kept running.
- **Cause:** 11 PCIe devices share the 4 GICv3 INTx SPIs (`35..38` via `slot & 3`). Calling `hv.gic_set_spi(spi, dev.irq_level())` independently per device let one device's ISR clear de-assert the SPI while another device on the same SPI (e.g., `virtio-scsi` sharing SPI `38` with `virtio-vsock` and `virtio-snd`) still had a pending interrupt. Additionally, `virtio-scsi` advertised `max_sectors = 2048` (4 MiB on 2048B CD-ROMs) while `DISK_IO_BUF_CAP` was 1 MiB.
- **Fix:** Replaced per-device SPI flags with wired-OR `sync_pcie_irqs()` across SPIs `35..38` in `vmm/machine.xo`, raised `DISK_IO_BUF_CAP` to `4 MiB` (`hv/visor_hv.c`), and set `virtio-scsi` `max_sectors = 512`.
- **Update (2026-12-13, ADR 0008):** Upgraded PCIe INTx routing from 4 shared SPIs (`35..38`) to 15 dedicated unshared GIC SPIs (`35..49` for slots `1..15`, well below the GICv2m MSI frame at `64..127`) across `board/pcie.xo`, `board/fdt.xo` (`interrupt-map-mask = [0xf800, 0, 0, 0]`), and `board/acpi.xo` (`_PRT`). Replaced `irq_mu` with per-slot edge-filtered `Atomic[Bool]` called inside each slot's own mutex, eliminating both shared-IRQ guest ISR storms and cross-device IRQ lock contention.

## 3. Dual `virtio-input` + `xHCI` Key/Mouse Routing & Evdev Translation
- **Symptom:** Typing `root` via autonomous control server appeared as `rroooott` on Linux `tty1`, and raw macOS keycodes did not match Linux evdev `KEY_*` codes on `virtio-input`.
- **Cause:** Both `virtio-input` (`Visor Keyboard`/`Visor Tablet`) and `xHCI` USB HID (`Visor USB Keyboard`/`Visor USB Tablet`) bind simultaneously in Linux; pushing each event to both devices delivered every keypress twice.
- **Fix:** Added `mac_keycode_to_evdev()` in `virtio/input.xo` and routed keyboard/pointer events exclusively to `virtio-input` once `queues[0].ready` is true, falling back to `xHCI` USB HID during UEFI/GRUB/Windows Setup before `vioinput` loads.
