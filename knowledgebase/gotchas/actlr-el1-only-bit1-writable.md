# `HV_SYS_REG_ACTLR_EL1` Only Allows Bit 1 (`EnTSO`)

Status: Observed 2026-12-12

## Symptom

Calling `hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_ACTLR_EL1, val)` with any bit other than bit 1 set (for example `~0`) fails with `HV_BAD_ARGUMENT` (`0xfae94003`) and leaves `ACTLR_EL1` unchanged.

## Cause

In macOS 15+ `Hypervisor.framework` (`hv_vcpu_types.h`), `HV_SYS_REG_ACTLR_EL1` (`0xc081`) explicitly permits getting/setting only bit 1 (`ACTLR_EL1.EnTSO`).

## Fix / Workaround

Mask writes to bit 1 (`0x0` or `0x2`) when saving/restoring `ACTLR_EL1` in VM snapshot restore or vCPU initialization.
