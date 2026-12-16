# 0014: Device-State Snapshots and In-Process Snapshot Restore

**Status:** Accepted (2026-12-15)

## Context

`--save-snapshot`, the GUI Save/Restore Snapshot menu, and `storage/snapshot.xo` captured guest RAM, vCPU registers and `hv_gic_state`, but no device state. Restoring that into a running machine left virtqueue indices, MSI-X vectors, PCI BARs, xHCI rings and GPU resources out of step with the restored RAM, so the guest could not continue. `DESIGN.md` already claimed device state was serialized, and the MCP `vm_snapshot_save` / `vm_snapshot_restore` tools sent control commands the VMM did not implement.

Working through a real Linux kernel also showed that the vCPU part was incomplete:
- `encode_vcpus` faulted on any register at or above `2^63` (every kernel virtual address).
- SIMD/FP `Q0`-`Q31`, PAC keys, and `CONTEXTIDR`/`CNTKCTL`/`PAR`/`AMAIR`/`AFSR`/`MDSCR`/`CSSELR` were not saved.
- The virtual-timer offset was not saved.
- The GIC CPU-interface `ICC_*_EL1` registers were not saved, and `hv_gic_set_state` explicitly leaves those to the VMM. Without them, a restored guest sat in WFI forever with every interrupt masked.

## Decision

1. **Snapshot layout.** A snapshot directory holds:
   - `ram.vsnap` (sparse non-zero pages);
   - `vcpus.bin` v2 (GPRs, EL1 system registers, PAC keys where the framework allows writing them back, `Q0`-`Q31`, the guest `CNTVCT_EL0`, and `ICC_*_EL1`; v1 files still decode);
   - `gic.bin` (`hv_gic_state`);
   - `devices.json`;
   - `disk.img` (an APFS CoW clone).
2. **Device state through `derive Json`.**
   - Plain-data device structs derive `Json` directly: `VirtioTransport`/`VirtQueue`, blk, net, input, rng, scsi, snd, `VirtioGpuIo`, `XhciController` and its slot/endpoint/BOT/UAC1 state, PL011, PL031, `PcieBus`, MSI-X, TPM CRB.
   - Structs that hold `Map`/`Set` or host handles expose `save_state`/`load_state` with an explicit state struct: `GpuState`, `VsockState`, `BalloonState`, `PFlashState`, `FwCfgState`, `SoftTpmState`.
   - `vmm/devsnap.xo` assembles them into one versioned `DeviceSnapshot` (`DEVSNAP_VERSION = 1`).
3. **Quiesce before capture.**
   - Freeze vCPUs, then set `MachineDeps.snap_hold` so the network-receive and USB audio tasks stop writing guest memory.
   - Wait for in-flight virtio-blk requests (the new `VirtioBlk.inflight` counter) and pending and vblank GPU fences to drain.
   - Capture each device under its own lock, one at a time. No nested lock order is needed, because nothing else can mutate guest-visible state.
4. **Restore by rebuilding the machine in the same process.**
   - `RestoreSnapshot` (control socket, MCP, GUI menu) validates the snapshot and stops the machine with a restore request. `boot_uefi`'s reboot loop then re-creates it with `restore_snapshot_dir`, in the same window and control socket.
   - The boot-time restore path does the work in order: put back `disk.img` before the disk is opened; load RAM, vCPUs, the GIC and then the ICC registers; apply `devices.json` once every device model exists and before any vCPU or device task runs.
   - Host-only state is rebuilt rather than restored:
     - GPU 2D resources get fresh host surfaces, refilled from their guest-RAM backing.
     - BAR0 fast-path slots and SPI line levels are re-derived.
     - xHCI MFINDEX is re-anchored to the host clock.
     - Live vsock connections get an RST so the guest agent reconnects.
     - NAT flows start empty.
5. **Refuse instead of producing a snapshot that cannot resume.** `devsnap_unsupported` rejects VMs with:
   - virtio-gpu 3D (VirGL/Venus/Neptune), whose state lives in host Metal objects;
   - virtio-fs, whose open host handles would have to be re-opened;
   - virtio-snd.

   The error comes back over the control socket and MCP, and the VM keeps running.
6. **Guest time resumes where it stopped.** On restore the vtimer offset is set to `now - saved CNTVCT`, so the guest sees a pause rather than a backwards or forward jump.

## Consequences

- Linux VMs without 3D or virtio-fs can be snapshotted live and restored any number of times, live or into a fresh process (`--restore-snapshot`). This was verified on Alpine `linux-virt` (kernel 7.3.7) with blk, net (DHCP and ping), vsock, virtio-input, xHCI HID, 2D GPU (pixel-identical framebuffer), rng and balloon, across two live restores and one fresh-process restore.
- Windows 11 with Neptune/Venus 3D and Fedora with VirGL/Zink are refused for now.
- `devices.json` is JSON with base64 `Bytes`. A 1024x768 2D framebuffer adds a few MB. That is fine for now; switch to a binary sidecar if snapshots of large GUIs become slow.
- Any new device field is snapshotted automatically when its struct derives `Json`. A field holding a host handle must either move into an explicit state struct or be rebuilt in `load_state`.
- Restoring a snapshot replaces the VM's disk image with the snapshot's `disk.img` clone. The snapshot keeps its own copy, so it can be restored again.

## Phases

- **Phase 2:**
  - virtio-fs: save the inode-to-path table and re-open handles by path on load.
  - virtio-snd: restart streams.
  - NAT: send RST/FIN to guest TCP flows instead of letting them time out.
- **Phase 3:** 3D GPU. Snapshot with the 3D contexts torn down, and present a virtio-gpu device reset (Linux: DRM device lost; Windows: WDDM TDR) on restore so the guest driver rebuilds its own resources, rather than trying to serialize host Metal state.

## Alternatives

- **In-place device swap on a live machine.** Rejected: the open disk fd, NAT flows, vsock peers, GPU surfaces and worker-task locals would all need individual surgery. Rebuilding the machine reuses the boot path, which already works.
- **Serializing virglrenderer/DXMT/KosmicKrisp state.** Not feasible: that state lives in Metal objects owned by third-party libraries.
- **Guest hibernation (S4) instead of VMM snapshots.** It needs guest cooperation and ACPI S4 support, and it cannot pause and resume an arbitrary running state for automation.

**Update 2026-12-16:** the Linux agent's virtio-console port (ADR 0016) is snapshotted as device state, including whether the agent has spoken on it, so the host keeps routing agent traffic to the port after a restore. Verified on Alpine `linux-virt` across two live restores and a fresh-process restore.
