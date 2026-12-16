# Infrastructure

How Visor is structured, built, signed, tested, and optimized on macOS Apple Silicon—plus tracked Xo language gaps discovered while building it.

- [repo-layout.md](repo-layout.md): Planned directory layout, module boundaries, and stage ownership.
- [toolchain-and-host.md](toolchain-and-host.md): Host OS/toolchain requirements, codesigning/entitlements, and external firmware/driver artifacts.
- [apple-silicon-tso-and-hv-probe.md](apple-silicon-tso-and-hv-probe.md): Verified 2026-12-12 `Hypervisor.framework` probe results (ad-hoc signing, 4K granule, and per-vCPU hardware TSO via `ACTLR_EL1` bit 1).
- [memory-and-power-strategy.md](memory-and-power-strategy.md): Sparse RAM, `virtio-balloon` + `madvise` reclamation, zero-CPU idle auto-freeze (`--idle-freeze-ms`), and snapshot/restore (`storage/snapshot.xo` + `hv_gic_state_*`).
- [releases-and-signing.md](releases-and-signing.md): End-to-end release checklist, relocatable `Visor.app` + CLI tarball packaging, Developer ID signing & notarization (`scripts/sign-macos.sh`, `scripts/release.sh`), and GitHub Actions CI/Release workflows.
- [sandbox-benchmarks.md](sandbox-benchmarks.md): Reproducible 3-run sandbox cold-boot, `exec` round-trip, live ISO direct-boot, `v0.2.0` binary size, and `.xo` codebase share measurements.
- [linux-guest-distro-matrix.md](linux-guest-distro-matrix.md): Six reference Linux guests (Debian, openSUSE, Rocky, Pop!_OS, Kali, NixOS) and what works on each: OpenGL/Vulkan driver, agent, virtiofs, DropFile.
- [xo-language-gaps.md](xo-language-gaps.md): Living log of Xo language, stdlib, FFI, and compiler gaps/requests discovered while building Visor.
