# Agent Guidelines (`xo-lang/visor`)

Read this file first at the start of every session, then check [DESIGN.md](DESIGN.md), [TROUBLESHOOTING.md](TROUBLESHOOTING.md), and [knowledgebase/README.md](knowledgebase/README.md).

## 1. Keep `knowledgebase/` Up to Date (Required)

`knowledgebase/` is the durable memory of this project. **Every meaningful engineering change must update `knowledgebase/` in the same commit:**

- **`knowledgebase/decisions/`** — Add a numbered ADR (`NNNN-short-kebab-title.md`) and update `knowledgebase/decisions/README.md` whenever you make or revise an architectural, device-model, ABI, storage, networking, or language-boundary decision. Include: `Status`, `Context`, `Decision`, `Consequences`, and `Alternatives`.
- **`knowledgebase/gotchas/`** — Add one markdown file per trap (`short-kebab-title.md`) and update `knowledgebase/gotchas/README.md` whenever something breaks unexpectedly, behaves subtly differently from docs, or is easy to get wrong (macOS `Hypervisor.framework` quirks, EDK2/ACPI/GICv3 traps, Windows 11 ARM64 boot/driver surprises, Xo C-FFI/LLVM/codesign issues). Mark each entry `Observed YYYY-MM-DD` or `Anticipated` (and flip `Anticipated` to `Observed` or remove/update once verified in real runs).
- **`knowledgebase/infrastructure/`** — Update `knowledgebase/infrastructure/README.md` and its topic docs whenever build commands, codesigning/entitlements, external firmware/driver dependencies, repo layout, test workflows, or CI change.
- **Xo Language Feedback (`knowledgebase/infrastructure/xo-language-gaps.md`)** — Visor also serves as a real-world systems stress test for **Xo** itself. Whenever you hit a missing language feature, stdlib gap, FFI ergonomic wall, or compiler/codegen bottleneck in Xo, record it in `xo-language-gaps.md` (symptom, current workaround, proposed Xo addition) rather than silently working around it so language additions can be planned cleanly.

Do **not** defer knowledgebase updates to a later commit. If you discover a gotcha while debugging, write it down before moving on.

## 2. Language Boundary Discipline

Follow [ADR 0003](knowledgebase/decisions/0003-language-boundary-xo-vs-c-objc.md):
- Write VMM logic, virtual devices, memory/snapshot management, storage, and host/guest agents in **Xo**.
- Use **C** or **Objective-C** only for thin shims directly touching Apple frameworks (`Hypervisor.framework`, `AppKit`, `Metal`, `CoreAudio`, `vmnet`) or C libraries (`libtpms`), linked via `use c`.
- Keep C/Objective-C shims flat, minimal, and free of business logic. Before adding non-Xo code, ask whether Xo is genuinely worse for that specific boundary.

## 3. Build, Codesign & Verification

- Every macOS binary calling `Hypervisor.framework` must be signed with `entitlements.plist` (`com.apple.security.hypervisor`).
- Prefer `--backend=llvm` for performance-critical VMM benchmarks and release builds; run unit/device tests with `xo test` before committing.
- Whenever you fix a bug in MMIO decoding, VirtIO ring handling, ACPI table generation, PCIe ECAM, or guest-agent framing, **add a targeted regression test** in the same commit.
- Never claim a guest boot, benchmark, or memory number without running and verifying it directly.
- **GitHub Releases (`scripts/release.sh`):** Always include a curated `## What's New in Visor vX.Y.Z` section (via `--notes-file` / `--notes`) plus the `**Full Changelog**` link when publishing a release; never publish a release with only an empty auto-generated compare link.

## 4. Repository & Security Hygiene

- **Never commit large binary artifacts or copyrighted OS media:** Windows ISOs, EDK2 binaries, `virtio-win` ISOs, disk images (`*.raw`, `*.img`, `*.qcow2`), NVRAM vars (`*.fd`), and VM snapshots belong in gitignored `work/` or `~/.cache/visor/`.
- **Never commit secrets, machine-specific absolute paths, personal usernames, or signing identities** into tracked files or commit messages.
- Keep `main` history linear; never force-push `main`.
- **Spelling:** In prose, write **Xo** (capitalized) and **Visor** (capitalized). Use lowercase `xo` / `visor` for CLI commands, file paths, and identifiers (`xo-lang/visor`, `xo.mod`, `visor run`).
