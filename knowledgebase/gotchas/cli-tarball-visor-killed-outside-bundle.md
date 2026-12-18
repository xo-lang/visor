# The CLI tarball's visor was killed at launch (exit 137)

**Observed 2026-12-17** (v0.3.60 through v0.3.72 CLI tarballs; fixed in `scripts/release.sh`)

`release.sh` copied `Visor.app/Contents/MacOS/visor` into `visor-<tag>-darwin-arm64.tar.gz`. Because `visor` is the bundle's main executable (`CFBundleExecutable`), `codesign` binds `Visor.app/Contents/Info.plist` into its signature. Outside the bundle `codesign --verify` reports `invalid Info.plist (plist or signature have been modified)` and the kernel kills the process at exec (SIGKILL, exit 137, no output). `visor-ui` and the dylibs were unaffected (not the main executable). The release doc's claim that the same signed binaries work in both archives was wrong for `visor`.

Fix: `release.sh` re-signs the tarball's `bin/visor` on its own (Developer ID, hardened runtime, timestamp, `entitlements.plist`), notarizes the CLI binaries in a separate submission (a new cdhash is not covered by the app's ticket), and fails the release unless the staged `bin/visor version` runs.

Check a published tarball: `tar xzf visor-<tag>-darwin-arm64.tar.gz && ./visor-<tag>-darwin-arm64/bin/visor version` (exit 137 means the bug).

**Quarantine (observed 2026-12-17, macOS 27.2):** a tarball downloaded by a browser carries `com.apple.quarantine`, and running its `bin/visor` from Terminal blocks in `_dyld_start` until the user answers the first-launch prompt. The stapled, notarized `Visor.app/Contents/MacOS/visor` behaves the same, so this is macOS behaviour, not a signing fault. `spctl -a -vv -t install bin/visor` reports "Notarized Developer ID" (a bare Mach-O cannot be stapled, so the ticket is fetched online; right after submission it said "Unnotarized" for a few minutes). Downloads with `gh release download` or `curl` are not quarantined; otherwise run `xattr -dr com.apple.quarantine visor-<tag>-darwin-arm64` once.
