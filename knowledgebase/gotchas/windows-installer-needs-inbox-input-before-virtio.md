# Windows 11 ARM64 Setup Needs Inbox Input Before `virtio-win` Drivers Are Loaded

Status: Anticipated (2026-12-12)

## Symptom

Booting a fresh Windows 11 ARM64 installation ISO with only `virtio-input` and `virtio-scsi` leaves the installer unresponsive to keyboard/mouse and showing no target disks.

## Cause

Windows 11 ARM64 installation media does not include Red Hat's `virtio-win` drivers in-box. Until the user (or an unattended `autounattend.xml`) loads drivers from `virtio-win`, only Microsoft's built-in inbox device drivers (UEFI GOP display, xHCI USB HID, NVMe/AHCI) work.

## Fix / Workaround

1. Expose a minimal **xHCI USB controller** with a USB HID keyboard and absolute tablet pointer so Windows Setup is immediately controllable with zero third-party drivers.
2. Attach the `virtio-win` ISO as a second virtual CD-ROM (or slipstream `vioscsi`/`viogpudo`/`netkvm`/`balloon`/`viofs`/`viosock` into the install media / `autounattend.xml`) so storage and full VirtIO drivers install cleanly during Setup.
