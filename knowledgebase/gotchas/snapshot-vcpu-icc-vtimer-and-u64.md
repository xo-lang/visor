# Restored Guests Hang in WFI: `hv_gic_state` Excludes ICC Registers; vCPU Snapshot Gaps

**Status:** Observed 2026-12-15

## Symptom

- `SaveSnapshot` on a running Alpine Linux guest crashed Visor right after writing `ram.vsnap`:
  `fault: 18446603338395082752 is out of range for Int at storage/snapshot.xo:124` (in `encode_vcpus`).
- After fixing that, the restored guest never ran again:
  - 0 VM exits;
  - no serial echo;
  - `sample` showed vCPU 0 inside `Hv::Vcpu::run_once` → `handle_exception_exit`, which is WFI handled in the kernel, waiting for an interrupt that never arrived.

## Cause

1. **Register encoding.** `encode_vcpus` wrote each `UInt64` register as `Int(g)`. Every kernel virtual address (`0xffff_...`) is above `Int`'s range. The only earlier user, the built-in `snapshot-probe`, runs at low addresses, so this never showed up.
2. **GIC CPU interface.** `hv_gic_state_create` / `hv_gic_set_state` cover the distributor and redistributors, but not the per-vCPU GIC CPU interface. The SDK header says: *"The rest of the virtual machine including GIC CPU registers must also be restored compatibly with the gic_state."* A new vCPU starts with `ICC_PMR_EL1 = 0` and the group enables off, so every interrupt is masked and the guest WFIs forever.
3. **Other gaps.** Also missing, and each one breaks a real guest even when the above are fixed:
   - SIMD/FP `Q0`-`Q31`: user tasks' FP state is live in registers at snapshot time.
   - PAC keys.
   - `CONTEXTIDR`, `CNTKCTL`, `PAR`, `AMAIR`, `AFSR0/1`, `MDSCR`, `CSSELR`.
   - The vtimer offset: in a new process the guest counter would not continue from where it was saved.

## Fix

- `storage/snapshot.xo` `vcpus.bin` v2 (see [ADR 0014](../decisions/0014-device-state-snapshots.md)):
  - registers are written as two 32-bit halves;
  - adds `Q0`-`Q31` and the extra EL1 system registers;
  - adds PAC keys, kept only if `set_sys_reg` accepts them back;
  - adds the guest `CNTVCT_EL0`, from `mach_absolute_time() - hv_vcpu_get_vtimer_offset`, restored by setting the offset to `now - saved`;
  - adds `ICC_SRE/CTLR/PMR/BPR0/BPR1/AP0R0/AP1R0/IGRPEN0/IGRPEN1_EL1`, restored after `hv_gic_set_state`.
- New shim ops in `hv/visor_hv.c` (`VCPU_OP_{GET,SET}_VTIMER_OFFSET`, `VCPU_OP_{GET,SET}_ICC_REG`) run on the pinned vCPU thread, because `hv_vcpu_*` and `hv_gic_*_icc_reg` must be called from the thread that owns the vCPU.
- Regression test: `storage/snapshot_test.xo` round-trips kernel-range registers, SIMD, the ICC fields and the guest counter.

## Notes

- Debugging trick: when a restored guest shows 0 exits, `sample <pid>` on the vCPU thread tells the cases apart. `handle_exception_exit` frames mean WFI handled in the kernel (interrupts masked or none pending); a bare `hv_trap` means the guest is spinning.
