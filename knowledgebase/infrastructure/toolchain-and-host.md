# Toolchain, Host Requirements & External Artifacts

## Verified Host Environment (2026-12-12)

- **Host OS:** macOS 27.2 (`arm64`, Apple Silicon) — supports macOS 15+ `Hypervisor.framework` hardware GICv3 (`hv_gic_create`).
- **Xo Toolchain:** `xo 0.60.0 darwin/arm64` (native arm64 backend + `--backend=llvm` + `windows/arm64` cross-compilation).
- **Apple Frameworks:** `Hypervisor.framework`, `AppKit`, `Metal`, `QuartzCore` (`CAMetalLayer`), `CoreAudio`, and optionally `vmnet.framework` (Stage 3).
- **C / Objective-C Compiler:** Apple `clang` (via Xcode / Command Line Tools) for building thin shims in `hv/`, `tpm/`, and `ui/`.

## Codesigning & Entitlements

Every macOS executable that calls `Hypervisor.framework` must be signed with `entitlements.plist` (`com.apple.security.hypervisor`):

```sh
codesign --entitlements entitlements.plist --force -s - ./bin/visor
```

Local development uses ad-hoc signing (`-s -`). Distribution builds (if ever shipped outside local dev) will require a Developer ID certificate + notarization.

## External Artifacts (Stored in Gitignored `work/` or `~/.cache/visor/`)

Never commit these binaries into Git:
1. **EDK2 ARM64 UEFI Firmware:** `QEMU_EFI.fd` / `AAVMF_CODE.fd` (read-only code flash) + per-VM writable `VARS.fd` (NVRAM + Secure Boot keys).
2. **`libtpms`:** C library providing TPM 2.0 emulation for the CRB vTPM device (installable via Homebrew or built from source as a static archive).
3. **`virtio-win` ISO:** Official Fedora/Red Hat ISO containing Microsoft-signed ARM64 drivers (`w11/ARM64`: `viogpudo`, `vioscsi`, `viostor`, `netkvm`, `balloon`, `viofs`, `viosock`, `vioinput`).
4. **Windows 11 ARM64 ISO:** User-supplied official Microsoft Windows 11 ARM64 installation media.
