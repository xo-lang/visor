# `defer` Placed After `vcpu` Loop Misattributes Defers to Imported `hv/hv.xo` (`XO1201`)

Status: Observed 2026-12-12 (`xo 0.60.0 darwin/arm64` and `--backend=llvm`)

## Symptom

When `boot_uefi` in `vmm/machine.xo` placed `defer { for c in cpus { ... } }` (or even `defer { destroy_cpus(cpus) }`) **after** the `for id in 0..ncpus` loop and immediately before `cpus[0].set_reg(...)`, both `xo check --support`, the native `arm64` backend, and `--backend=llvm` failed with 13 `XO1201` diagnostics misattributed to `hv/hv.xo` (lines 629..757, even though `hv/hv.xo` has only 349 lines):

```text
hv/hv.xo:629:11: error XO1201: not available on the native backends (arm64, amd64, LLVM) yet: this call (support is planned)
...
hv/hv.xo:689:11: error XO1201: not available on the native backends (arm64, amd64, LLVM) yet: the name `blk_disk_opt` here (support is planned)
...
hv/hv.xo:753:9: error XO1201: not available on the native backends (arm64, amd64, LLVM) yet: this `for` iteration (support is planned)
```

## Cause

During SSA lowering (`compiler/ssa/build.xo`), when the unwind landing for `[..., defer_cpus]` was first generated at `cpus[0].set_reg(...)`, `Builder.s.file` / `b.at_file` resolved to `hv/hv.xo` instead of `vmm/machine.xo`, causing `var_of`, `call_in`, and `nat_of` inside all active `defer` blocks to fail lookup and report `XO1201`.

## Fix / Workaround

Move `defer { destroy_cpus(cpus) }` immediately after `var cpus: List[hv.Vcpu] = []` (before the `for id in 0..ncpus` loop) and keep the loop inside helper `destroy_cpus(cpus: List[hv.Vcpu])`. Placing `defer` before the creation loop also ensures partial vCPU allocations are destroyed if a later `vcpu_create_pinned()` or `set_sys_reg()` fails.
