# Windows 11 - 3D stops at the boot spinner when started headless with an extra --cdrom

**Observed 2026-12-17** (ephemeral clone of "Windows 11 - 3D", `--headless --no-audio --cdrom visor-guest-tools.iso`)

After `Windows Boot Manager` started, the guest sat on the spinner for over 6 minutes: 9 GPU flushes, `net_rx` rising slowly, no agent. The same clone started without `--cdrom` reached the sign-in screen in under 100 s (596 flushes). Cause not yet isolated; candidates are the CD-ROM changing the boot device list (a BCD or boot-order prompt drawn on a scanout headless cannot see), or a virtio-scsi + 3D interaction.

Next experiment: `visor run "Windows 11 - 3D" --ephemeral --name t --headless --no-audio --no-gpu-3d --cdrom <iso>` (3D off) and the same with `--gui`, comparing Stats `gpu_flushes` and a screenshot at 120 s.
