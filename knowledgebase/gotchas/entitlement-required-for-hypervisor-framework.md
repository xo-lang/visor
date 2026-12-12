# `Hypervisor.framework` Requires the `com.apple.security.hypervisor` Entitlement

Status: Observed 2026-12-12 (ad-hoc signing verified working with no root on macOS 27.2)

## Symptom

Calling `hv_vm_create` fails immediately with `HV_DENIED` on macOS, even when running as a normal local developer build or `xo test` binary.

## Cause

macOS enforces the `com.apple.security.hypervisor` entitlement on every executable that calls `Hypervisor.framework`. Unsigned binaries (including freshly linked `xo build` or `xo test` outputs) do not carry it.

## Fix / Workaround

`xo build` natively supports macOS entitlements in its ad-hoc signature (`--entitlement=KEY`):

```sh
xo build --entitlement=com.apple.security.hypervisor -o ./bin/visor ./cmd/visor
```

For standalone non-Xo test binaries, sign manually with `codesign --entitlements entitlements.plist --force -s - <binary>`. Keep `scripts/build.sh` as the single entry point so developers and agents never run an unsigned binary against `Hypervisor.framework`.
