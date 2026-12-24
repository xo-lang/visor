# Windows sometimes hangs at the boot spinner when the Mac is short on memory

**Observed 2026-12-24** (Visor v0.3.83, Windows 11 guest with the virtio-win balloon driver, 4 CPUs)

**Symptom:** a boot or restart stops at the spinner. `Stats` shows that `exits`, `blk_zc` and `display_seq` stand still, while the VM process uses one whole CPU. Pausing and resuming does not help. The disk is fine: the next start works.

**Cause:** an interrupt storm. When macOS reports memory pressure, Visor asked the guest for memory (balloon target 25 or 50% of its RAM) right away, also while it booted. The Windows balloon driver gives memory back as soon as it starts (`EvtDeviceD0Entry`), before its interrupt is connected. It uses the level-triggered INTx line, not MSI-X. The device raised the line for the finished request, Windows connected the interrupt, and the handler of the driver framework (`Wdf01000`) does not take interrupts of a device that is still starting. So nobody read the ISR register, and the line stayed high: more than 5 million interrupts in the captured case.

**Fix:** the device shows the guest a target only after its driver has run for 10 s (`settle` in `virtio/balloon.xo`), and starts again when the driver resets the device. Test in `virtio/virtio_test.xo`.

**How it was found:** `SaveSnapshot` works on a hung guest without a shared folder. `vcpus.bin` and `ram.vsnap` hold the registers and the memory; with the page tables and Microsoft's public kernel symbols they give the call stack of each CPU, and the Windows interrupt object names the interrupt (38, slot 4). `spi_high` and `isr_status` in `devices.json` confirmed the line.

**To reproduce with v0.3.83:** set `"balloon_target_mb": 2048` in the VM's `config.json`, which asks for memory at every boot without any pressure. It is a race: v0.3.83 hung in 2 of 34 boots of fresh copies, and `display_seq` stood still at 317 each time. With the fix, 0 of 80 hung, and the guest still gave back the 2 GiB.

**For new devices:** do not raise a level-triggered line because of something the host wants before the driver has settled.
