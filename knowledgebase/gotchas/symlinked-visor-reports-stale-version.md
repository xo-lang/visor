# A symlinked `visor` reported a stale version

**Observed 2026-12-17.**

`detect_install_location` looked at `os.env.program()`, which is the path the binary was started through. With `visor` symlinked onto PATH (`/usr/local/bin/visor -> /Applications/Visor.app/Contents/MacOS/visor`), the path did not end in `.app/Contents/MacOS/visor` and there was no `../VERSION`, so the version fell back to the compiled-in `VISOR_VERSION`. That constant had not been bumped since 0.3.16, so `visor version` and the MCP `serverInfo.version` said `0.3.16` on a 0.3.72 install (user feedback saw a similar wrong value). The same path also decided where `visor update` installs, where `visor-agent.exe`/`visor-agent-linux` are looked up and which binary's Team ID the updater compares.

**Fix:** `resolved_program_path` follows symlinks (relative targets joined onto the link's folder, at most 16 hops) and every lookup that used `os.env.program()` goes through it. `scripts/release.sh` now refuses to release when `vmm/version.xo` does not match the tag, and a unit test keeps the constant at or above 0.3.72.

**Check:** `ln -s ../Visor.app/Contents/MacOS/visor bin/visor` in a scratch folder next to a bundle whose Info.plist says 9.9.9: `bin/visor version` prints `Visor v9.9.9`.
