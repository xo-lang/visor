# Windows 11 ARM64 Bring-Up: PMUVer, `ramfb`, 47-Bit EL1 Page Walk, `LDP`/`STP`, and `USBXHCI.SYS`

- **Status:** `Observed 2026-12-12` (Windows 11 Client ARM64 ISO Build `26300.9457` / Windows PE `10.0.26100.9457` on Apple Silicon macOS `Hypervisor.framework`)

## 1. `bootaa64.efi` Undefined Instruction on `MRS X8, PMCR_EL0`

- **Symptom:** `bootaa64.efi` took `ESR_EL1 = 0x02000000` (Undefined instruction) on `MRS X8, PMCR_EL0` (`0xd53b9c08`) and spun in its exception handler.
- **Root Cause:** Apple `Hypervisor.framework` defaults `ID_AA64DFR0_EL1.PMUVer` (bits `[11:8]`) to `0` (`0x10305006`), causing EL1 PMU register accesses to trap as UNDEF. Windows `bootaa64.efi` reads `PMCR_EL0` unconditionally during early initialization.
- **Fix:** On vCPU creation (`vmm/machine.xo`), set `ID_AA64DFR0_EL1.PMUVer = 1` (`0x10305106`, base ARMv8.0 PMUv3) via `hv_vcpu_set_sys_reg(HV_SYS_REG_ID_AA64DFR0_EL1, ...)`. Avoid `PMUVer >= 5` (`0x500`/`0x600`, PMUv3p4/p5), because Linux 7.0 reads `PMMIR_EL1` when `PMUVer >= 5` and triggers an unimplemented `FIXME: "Implement, system register is PMMIR_EL1"` `SIGTRAP` inside Apple `Hypervisor.framework`.

## 2. `bootaa64.efi` Null Framebuffer Write with `VirtioGpuDxe` (`PixelBltOnly`)

- **Symptom:** After passing `PMCR_EL0`, `bootaa64.efi` faulted with `ESR_EL1 = 0x96000047`, `FAR_EL1 = 0x0` inside a `memcpy(dst=0x0, src=..., len=0x1000)` loop.
- **Root Cause:** EDK2's `VirtioGpuDxe` exposes GOP `PixelBltOnly` with `FrameBufferBase = 0`. Windows `bootaa64.efi` and Windows `BasicDisplay.sys` expect a linear GOP framebuffer in guest RAM.
- **Fix:** Implemented QEMU `etc/ramfb` (`fw_cfg` `DMA_WRITE` + 28-byte big-endian `RAMFBCfg` `XRGB8888`) in `board/fwcfg.xo` and `vmm/machine.xo`, plus `--no-gpu`. EDK2's built-in `QemuRamfbDxe` allocates a real linear framebuffer (`800x600` / `1024x768`), which unblocks `bootaa64.efi` and renders Windows 11 Setup directly to PNG screenshots and the Metal GUI before `viogpudo.sys` is installed.

## 3. Windows `ntoskrnl.exe` / `tpm.sys` `ISV=0` Abort at 47-Bit `TTBR1` VA + `LDP`

- **Symptom:** All 4 vCPUs booted into `ntoskrnl.exe` (`PC=0xfffff80...`), then hit an `ISV=0` Data Abort on TPM CRB (`PA=0x09030058`) at a virtual EL1 PC executing `0x29432141` (`LDP W1, W8, [X10, #0x18]`).
- **Root Cause:**
  1. `read_guest_insn` previously assumed physical PCs; with MMU enabled (`SCTLR_EL1.M == 1`), `PC` must be translated through guest EL1 page tables.
  2. Windows ARM64 configures `TCR_EL1` with `T1SZ = 17` (**47-bit VA**), giving a 256-entry (2 KiB) L0 table at `TTBR1_EL1` (`0x40146800`). Masking the starting level with 9 bits (`0x1ff`) instead of `ia_bits - shift` (8 bits, `0xff`) over-indexed into the next page.
  3. `decode_ldst_insn` only handled single-register `LDR`/`STR` and had a bug where overwriting `da = dec.abort` set `da.isv = true` before choosing between `ex.srt_val` and `cpu.get_reg(da.srt)`.
- **Fix:** Added pure-Xo ARM64 EL1 page-table walker (`vmm/mmu.xo`) with start-level `ia_bits - shift` masking, added `LDP`/`STP`/`LDPSW`/`LDNP`/`STNP`, `LDAR`/`STLR`, `LDAPR`, and register-offset `LDR`/`STR` to `vmm/esr.xo` + `vmm/machine.xo`, and preserved `hw_isv` for register reads.

## 4. Windows `USBXHCI.SYS` Enumeration (`BSR=1` and `TRB_EVENT_DATA`)

- **Symptom:** Windows 11 Setup rendered cleanly, but mouse clicks and `Shift+F10` keyboard input were ignored while `USBXHCI.SYS` timed out on `GET_DESCRIPTOR(DEVICE, 64)` and retried `ENABLE_SLOT`/`ADDRESS_DEVICE`/`STOP_EP`/`DISABLE_SLOT`.
- **Root Cause:**
  1. `USBXHCI.SYS` always sends `ADDRESS_DEVICE` with `BSR=1` first to read the device descriptor at address 0; Visor previously skipped populating the output context when `BSR=1`, leaving `SlotState=Disabled`.
  2. Unlike EDK2 and Linux, `USBXHCI.SYS` chains a `TRB_EVENT_DATA` (`type=7`, `IOC=1`) after `TRB_DATA`/`TRB_STATUS` (EP0) and `TRB_NORMAL` (EP1 IN) rather than setting `IOC=1` directly on those TRBs, and expects Transfer Events with `ED=1` (bit 2) and Event Data Transfer Length Accumulator (EDTLA) = bytes transferred.
- **Fix:** Updated `usb/xhci.xo` to populate output contexts for `BSR=1` (`SlotState=Default`, `DevAddr=0`, `EP0=Running`), handle `TRB_EVENT_DATA` on both EP0 and EP1 IN with `ED=1` and EDTLA, handle `TRB_RESET_DEV`/`TRB_STOP_EP`/`TRB_RESET_EP`/`TRB_CONFIG_EP (DC=1)`, return `CC_SHORT_PACKET` on short Interrupt IN transfers, and report `bcdUSB=0x0110` for Full-Speed HID devices.

## 5. Inbox Windows PE Media Mounting (xHCI USB Mass Storage BOT)

- **Symptom:** Windows 11 Setup stopped at **"Install driver to show hardware"** (`A media driver your computer needs is missing`) because Windows PE (`boot.wim`) lacks inbox `vioscsi.sys`/`viostor.sys` drivers to read VirtIO-SCSI CD-ROMs once `ntoskrnl.exe` takes over.
- **Fix:** Implemented pure-Xo USB Mass Storage Bulk-Only Transport (`usb/msc.xo`) on xHCI High-Speed Ports 3–4 (`--cdrom` and `--virtio-iso`) supporting full SCSI MMC CD-ROM commands (`INQUIRY` + VPD 0x00/0x80, `READ CAPACITY(10/16)`, `READ(10/12/16)`, `READ TOC`, `GET CONFIGURATION`, `GET EVENT STATUS NOTIFICATION`, `READ DISC/TRACK INFORMATION`, `MODE SENSE(6/10)`) over multi-TRB chained `TRB_EVENT_DATA` Bulk OUT/IN transfers. Windows PE's inbox `usbstor.sys` + `cdrom.sys` immediately mount both ISOs (`D:\` and `E:\`) and Setup jumps straight to **Select language settings**, where Microsoft-signed `viostor.inf` and `netkvm.inf` load cleanly from `E:\`.

## 6. Windows 11 Hardware Requirements (TPM 2.0 CRB `INTF_ID` + Secure Boot Firmware)

- **Symptom:** After selecting Windows 11 Home/Pro, Setup reported *"This PC doesn't currently meet Windows 11 system requirements: TPM 2.0 & Secure Boot"*.
- **Root Cause:**
  1. `tpm/crb.xo` advertised `TPM_INTERFACE_ID_0 = 0x000202b1` (invalid `InterfaceVersion = 0xb`, `CapCRB = 0`) instead of `0x00025a11` (`InterfaceVersion = 1`, `CapCRB = 1`, `CapDataXferSizeSupport = 3`), and `tpm/soft_tpm2.xo` ignored `GetCapability` `propertyCount`/`moreData` and lacked full fixed/variable `TPM_PT_*` tables.
  2. Homebrew's `/opt/homebrew/share/qemu/edk2-aarch64-code.fd` is built without `SECURE_BOOT_ENABLE`.
- **Fix:**
  1. Fixed `TPM_INTERFACE_ID_0 = 0x00025a11` and added full `TPM_CAP_TPM_PROPERTIES`/`TPM_CAP_ALGS`/`TPM_CAP_COMMANDS` + `propertyCount`/`moreData` handling in `tpm/soft_tpm2.xo` (`tpm_cmds = 20`, passing Windows 11's TPM 2.0 check cleanly).
  2. Tested with Debian 13's open-source `qemu-efi-aarch64` Secure Boot firmware (`AAVMF_CODE.ms.fd` + `AAVMF_VARS.ms.fd` with Microsoft UEFI CA keys) and added CFI PFlash NVRAM write-back persistence (`board/pflash.xo` + `vmm/machine.xo`).
  3. **Result:** Windows 11 ARM64 Setup passed **all** hardware checks with zero bypasses, showed `Disk 0 Unallocated Space (64.0 GB)`, formatted GPT/ESP/NTFS, and reached **`Installing Windows 11 — 17% complete`** (`2.5 GiB` written to `work/win11-disk.img` over `104,699` xHCI transfers in 32 seconds).

## 7. Seamless `etc/ramfb` to `viogpudo.sys` (`virtio-gpu` 2D) Display Handoff

- **Symptom:** When both `etc/ramfb` and `virtio-gpu` are enabled during Windows 11 boot, EDK2's `VirtioGpuDxe` initializes `virtio-gpu` (reset #1) and attaches a scanout resource before `bootmgfw.efi` draws to `etc/ramfb`. Preferring `virtio-gpu` unconditionally caused screenshots and GUI frames during boot/BasicDisplay to show stale UEFI `VirtioGpuDxe` output instead of `ramfb`.
- **Fix:** Track `reset_count` in `virtio/gpu.xo` (incrementing and clearing `scanout_res_id`/`resources` on VirtIO status reset `0x14 == 0`). In `vmm/machine.xo`, prefer `etc/ramfb` while `gpu.reset_count < 2` (UEFI + Windows Boot Manager + `BasicDisplay.sys`), and switch to `virtio-gpu` automatically once `gpu.reset_count >= 2 && gpu.scanout_res_id != 0` (when the guest OS driver `viogpudo.sys` or Linux `virtio-gpu` resets the device and takes over scanout 0).
- **Result:** Live Windows 11 Pro ARM64 (`10.0.26300.9457`) boots cleanly on `800x600` `ramfb`, then seamlessly hands off to Microsoft-signed `viogpudo.sys` (`virtio-gpu` 2D `1024x768`, pixel-accurate BGRA8 Desktop with live Windows Spotlight wallpaper, Weather widget, Taskbar, and clean `PSCI SYSTEM_OFF` shutdown).
