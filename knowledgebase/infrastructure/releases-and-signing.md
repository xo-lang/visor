# Releases, Packaging, and macOS Code Signing

End-to-end procedure for building, packaging, signing, notarizing, and publishing **Visor** releases on Apple Silicon (`darwin/arm64`), aligned with `xo-lang/xo`'s signing conventions.

## 1. Pre-Release Checklist

Before cutting a `vX.Y.Z` release:

1. Ensure `main` is clean and up to date (`git status`, `git pull`).
2. Verify zero leaked host paths or secrets:
   ```sh
   ! git grep -nE '/[U]sers/|~[/]xo-lead'
   ```
3. Run the full local test suite on bare-metal Apple Silicon (covers unit tests, builds, EL1/SMP/snapshot/NAT probes, sparse/CoW disks, `.visorvm` CRUD, `dtc` FDT check, and 4-vCPU UEFI boot):
   ```sh
   ./scripts/test.sh
   ```
4. Confirm GitHub Actions CI (`.github/workflows/ci.yml`) is green on `main`.

## 2. Relocatable Packaging Architecture

`scripts/build.sh` compiles `hv/visor_hv.c`, `hv/visor_virgl.c` and `hv/visor_cfs.c` (confined share file access, ADR 0020) into `libvisorhv.dylib`, and links local dev builds against absolute `$root/hv/libvisorhv.dylib` and `$root/ui/libvisorui.dylib` paths for fast iteration.

For distribution, `scripts/package-app.sh` builds a self-contained `Visor.app` bundle:

```text
Visor.app/
└── Contents/
    ├── Info.plist                     # CFBundleIdentifier=dev.xolang.visor, .visorvm UTI
    ├── MacOS/
    │   ├── visor                      # Main Visor binary (com.apple.security.hypervisor)
    │   └── visor-ui                   # Main-thread AppKit/Metal display & Manager UI helper
    ├── Frameworks/
    │   ├── libvisorhv.dylib           # Hypervisor.framework shim
    │   └── libvisorui.dylib           # AppKit/Metal/CoreAudio shim
    └── Resources/
        ├── Visor.icns                 # Apple HIG app icon
        ├── visor-agent.exe            # Cross-compiled windows/arm64 guest agent
        └── visor-sandboxd             # Cross-compiled linux/arm64 static sandbox daemon
```

- `scripts/build.sh` sets `MACOSX_DEPLOYMENT_TARGET=15.0` (`-mmacosx-version-min=15.0`) so all Mach-O binaries target **macOS 15.0+** (Sequoia, Tahoe, Golden Gate, etc.) regardless of the build host's macOS version, and `package-app.sh` aborts if any binary has `minos != 15.0`.
- `install_name_tool` rewrites `visor`'s dylib references to `@executable_path/../Frameworks/libvisorhv.dylib` and `@executable_path/../Frameworks/libvisorui.dylib`, and `package-app.sh` verifies that `otool -L` contains zero references to the build workspace.
- `scripts/release.sh` also emits `visor-<tag>-darwin-arm64.tar.gz` with `bin/visor`, `bin/visor-ui`, `bin/visor-agent.exe`, and `Frameworks/libvisor*.dylib`. Because `bin/visor` resolves `@executable_path/../Frameworks/` identically to `Visor.app/Contents/MacOS/visor`, the same signed `visor-ui` and dylibs work in both archives. `bin/visor` is the exception: as the app's main executable its signature binds Visor.app's Info.plist, so `release.sh` re-signs the tarball copy on its own, notarizes the CLI binaries in a second submission, and refuses to continue unless `bin/visor version` runs from the staging folder (see gotcha `cli-tarball-visor-killed-outside-bundle.md`).
- Before building, `release.sh` checks that `VISOR_VERSION` in `vmm/version.xo` equals the tag (without the `v`) and stops otherwise. That constant is what a dev build or an install without Info.plist/VERSION reports, MCP `serverInfo` included; bump it in the commit you release (see gotcha `symlinked-visor-reports-stale-version.md`).

## 3. Signing Order & Entitlements (`scripts/sign-macos.sh`)

Apple requires inside-out signing with Hardened Runtime (`--options runtime`) and a secure timestamp (`--timestamp`):

1. `Visor.app/Contents/Frameworks/libvisorhv.dylib`
2. `Visor.app/Contents/Frameworks/libvisorui.dylib`
3. `Visor.app/Contents/MacOS/visor-ui`
4. `Visor.app/Contents/MacOS/visor` with `--entitlements entitlements.plist` (`com.apple.security.hypervisor`)
5. `Visor.app` bundle with `--entitlements entitlements.plist`

Every artifact is verified immediately with `codesign --verify --strict --verbose=2` (and `--deep --strict` on `Visor.app`).

> **Note:** `com.apple.security.hypervisor` is a standard Apple Silicon entitlement compatible with Hardened Runtime, Developer ID signing, and Apple Notarization without special entitlement approval (because Visor uses pure-Xo userspace NAT rather than `vmnet.framework`; see ADR 0006).

## 4. Cutting a Local Signed & Notarized Release

This is the standard release workflow (matching `xo-lang/xo`), run on an Apple Silicon Mac with your **Developer ID Application** certificate and `notarytool` profile (`xo-notary`) installed in Keychain.

> **Important:** Always include **`--notarize`** on the very first `--publish` of any public GitHub release. Publishing a Developer ID signed zip without notarization triggers macOS Gatekeeper (`"Apple could not verify 'Visor' is free of malware..."`), and replacing an already-published asset later can be shadowed by browser/CDN caching.

```sh
# Find your installed Developer ID Application identity:
security find-identity -v -p codesigning

# Standard public release: Developer ID signed + Apple Notarized + stapled + published
# (One-time setup: xcrun notarytool store-credentials xo-notary)
XO_SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" \
XO_NOTARY_PROFILE="xo-notary" \
  ./scripts/release.sh vX.Y.Z --sign --notarize --publish

# Local-only test build (signed, not published):
XO_SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" \
  ./scripts/release.sh vX.Y.Z --sign
```

Alternatively, `--notarize` also accepts App Store Connect API credentials via environment variables (`APPLE_API_KEY` path to `.p8`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`) instead of `XO_NOTARY_PROFILE`.

### Release Artifacts Produced (`build/release-<tag>/`)

- `Visor-<tag>-darwin-arm64.zip` — Signed, Apple-notarized, and stapled `Visor.app` bundle.
- `visor-<tag>-darwin-arm64.tar.gz` — Relocatable CLI tarball with matching signed binaries.
- `SHA256SUMS` — SHA-256 checksums for both archives.

## 5. Post-Release Verification

Before or immediately after publishing:

```sh
# Verify signatures, Hardened Runtime, timestamp, notarization staple, and Gatekeeper:
codesign --verify --deep --strict --verbose=2 build/release-vX.Y.Z/Visor.app
codesign -dv --entitlements - build/release-vX.Y.Z/Visor.app/Contents/MacOS/visor
xcrun stapler validate build/release-vX.Y.Z/Visor.app
spctl --assess --type execute --verbose=4 build/release-vX.Y.Z/Visor.app
syspolicy_check distribution build/release-vX.Y.Z/Visor.app

# Verify macOS 15.0 deployment target across all Mach-O binaries:
for b in build/release-vX.Y.Z/Visor.app/Contents/MacOS/visor \
         build/release-vX.Y.Z/Visor.app/Contents/MacOS/visor-ui \
         build/release-vX.Y.Z/Visor.app/Contents/Frameworks/libvisorhv.dylib \
         build/release-vX.Y.Z/Visor.app/Contents/Frameworks/libvisorui.dylib; do
  otool -l "$b" | awk '/LC_BUILD_VERSION/,/sdk/ {if ($1 == "minos") print FILENAME, $2}'
done

# Verify live Hypervisor.framework execution from the packaged bundle:
build/release-vX.Y.Z/Visor.app/Contents/MacOS/visor probe

# Verify checksums and published GitHub release assets:
(cd build/release-vX.Y.Z && shasum -a 256 -c SHA256SUMS)
gh release view vX.Y.Z
```

## 6. GitHub Actions CI & Automated Tag Releases

- **CI (`.github/workflows/ci.yml`):** Runs `./scripts/test-linux.sh` on GitHub's `ubuntu-24.04-arm` for every push to `main` and every PR: the three guest builds and the unit tests. `vmm`, `storage`, `mcp` and `cmd/visor` link two Mac libraries, so `scripts/linux-stubs.sh` builds stand-ins from their headers, whose functions end the program with a message.
- **Mac (`.github/workflows/mac.yml`):** Started by hand. Installs `xo`, runs `./scripts/build.sh`, all unit tests, the FDT check with `dtc`, `net-probe`, disk and `.visorvm` commands and `scripts/package-app.sh`. On 2026-12-23 GitHub had no free ARM Mac for 6 of 7 attempts (`macos-15` and `macos-26`), so no PR waits for it. *(GitHub's Macs cannot start VMs: `hv_vm_create` probes run locally via `./scripts/test.sh`.)*
- **Mac check (`scripts/mac-check.sh`):** Runs `scripts/test.sh` with live VMs for the newest commit on `main`, on a maintainer's Mac, in its own clone. With `--post` it reports the result on the commit as the status `mac`. The Mac fetches the code itself and is not a GitHub runner: the repository is public, and a runner could be given code from a pull request from a fork.
- **Release workflow (`.github/workflows/release.yml`):** Triggered on `v*` tags or `workflow_dispatch`.
  - **Local-release safety guard:** If the GitHub Release for `vX.Y.Z` already exists (for example, published locally via `./scripts/release.sh --sign --publish`), the workflow skips uploading so CI never overwrites locally signed assets.
  - **Optional CI signing & notarization:** If you configure the repository/org secrets `XO_SIGN_IDENTITY`, `APPLE_CERT_P12_BASE64`, `APPLE_CERT_PASSWORD` (and optionally `APPLE_API_KEY_P8_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER`), pushing a `v*` tag imports the `.p12` into a temporary keychain, signs/notarizes/staples `Visor.app`, deletes the temporary keychain in `if: always()`, and publishes the GitHub Release automatically.
