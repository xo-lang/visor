# Toolchain, Host Requirements & External Artifacts

## Verified Host Environment (2026-12-12)

- **Host OS:** macOS 27.2 (`arm64`, Apple Silicon) — supports macOS 15+ `Hypervisor.framework` hardware GICv3 (`hv_gic_create`).
- **Xo Toolchain:** `xo 0.66.2 darwin/arm64` (native arm64 backend + `--backend=llvm` + `windows/arm64` cross-compilation).
- **Minimum Xo for building (2026-12-24):** `xo 0.66.2`: before it, the Windows agent keeps a CPU busy while a command runs. Before 0.66.0, from 0.62.0 on, older releases can crash with SIGBUS on `List.clear()` or `List.truncate()` of an empty list. Releases 0.64.1 to 0.65.2 cannot build `cmd/visor` with the native backend, and those before 0.63.0 lack std/net's `vsock:` dial for the Linux agent. `scripts/build.sh` refuses anything older; CI installs 0.66.1. Verified with the published release (`SHA256SUMS` checked): `scripts/test.sh` and the `--real` unit suites pass.
- **Apple Frameworks:** `Hypervisor.framework`, `AppKit`, `Metal`, `QuartzCore` (`CAMetalLayer`), `CoreAudio`, and optionally `vmnet.framework` (Stage 3).
- **C / Objective-C Compiler:** Apple `clang` (via Xcode / Command Line Tools) for building thin shims in `hv/`, `tpm/`, and `ui/`.

## Build & Test Commands

```sh
./scripts/build.sh   # Builds hv/libvisorhv.dylib, ui/libvisorui.dylib, bin/visor, and bin/visor-agent.exe
./scripts/test.sh    # Runs xo test, visor probe/smp-probe/snapshot-probe, dtc FDT check, and EDK2 UEFI boot
./scripts/test-3d-isolated.sh       # Host-only 3D tiers 1-3 (KosmicKrisp, DXMT, ANGLE, D3D12, virglrenderer, xo test ./virtio)
./scripts/test-cts.sh               # Sampled Khronos Vulkan 1.4 + GLES 3.0 CTS (~45 s)
./scripts/test-cts.sh --precision   # Full fp precision + float_controls Vulkan CTS (~14,200 cases); run after shader-compiler patches
```


Automated guest tests launch VMs with `visor run <bundle> --no-audio` so guests do not play sound on the host.

Tests whose `test` block has a `uses (...)` clause (real processes, files, clocks) are **skipped** by plain `xo test`; `scripts/test.sh` runs `xo test --real ./guest/agentops ./vmm` for them (guest exec/put/get, the `GuestOps` tracker, ephemeral clones). Without `--real` the summary shows them as skipped, not failed.

Headless guest automation (ADR 0017): start a throwaway copy with `visor run "<VM>" --ephemeral --name <tmp> --headless --no-audio --allow-guest-exec`, then `visor vm wait <tmp>`, `visor vm exec <tmp> --shell '...'`, `visor vm put|get`, and `visor vm stop <tmp>` (the clone is deleted on exit or Ctrl-C; `visor vm prune` removes leftovers from a crash). The guest agent must be ADR 0017 or newer for put/get.

## Codesigning & Entitlements

`xo build --entitlement=com.apple.security.hypervisor` embeds `com.apple.security.hypervisor` directly in its ad-hoc macOS signature (verified working with no root on macOS 27.2). `scripts/build.sh` uses this automatically.

For standalone non-Xo binaries, sign manually with `codesign --entitlements entitlements.plist --force -s - <binary>`. Distribution builds (if ever shipped outside local dev) will require a Developer ID certificate + notarization.

## External Artifacts (Stored in Gitignored `work/` or `~/.cache/visor/`)

Never commit these binaries into Git:
1. **EDK2 ARM64 UEFI Firmware:** `QEMU_EFI.fd` / `AAVMF_CODE.fd` (read-only code flash) + per-VM writable `VARS.fd` (NVRAM + Secure Boot keys).
2. **`libtpms`:** C library providing TPM 2.0 emulation for the CRB vTPM device (installable via Homebrew or built from source as a static archive).
3. **`virtio-win` ISO:** Official Fedora/Red Hat ISO containing Microsoft-signed ARM64 drivers (`w11/ARM64`: `viogpudo`, `vioscsi`, `viostor`, `netkvm`, `balloon`, `viofs`, `viosock`, `vioinput`).
4. **Windows 11 ARM64 ISO:** User-supplied official Microsoft Windows 11 ARM64 installation media.
