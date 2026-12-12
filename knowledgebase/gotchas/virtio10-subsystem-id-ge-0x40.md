# Modern VirtIO-PCI Requires Subsystem Device ID ≥ `0x40` for EDK2 `Virtio10Dxe`

Status: Observed 2026-12-12

## Symptom

EDK2's `PciBusDxe` enumerated our `virtio-blk` PCIe device (`1AF4:1042`) and assigned BAR0 (`0x1000_0000`), but `Virtio10Dxe` refused to bind it (`#D = -` in `Shell> drivers`) without touching BAR0.

## Cause

Per OASIS VirtIO 1.2 Section 4.1.2.1 and EDK2 `OvmfPkg/Virtio10Dxe/Virtio10.c` (`Virtio10BindingSupported`), non-transitional VirtIO 1.0+ PCI devices must advertise `SubsystemDeviceID >= 0x40` (QEMU uses `0x1100`). Setting `SubsystemDeviceID` to the small VirtIO device ID (e.g., `0x0002`) causes `Virtio10Dxe` to reject the device.

## Fix / Workaround

Always set PCI Subsystem Device ID (`0x2E`) to `0x1100` (matching QEMU) in `board/pcie.xo`'s `add_virtio_pci()`.
