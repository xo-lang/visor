# 0001: Name the project Visor (`xo-lang/visor`)

Status: Accepted (2026-12-12)

## Context

We need a short, memorable repository, CLI, and macOS application name under `xo-lang/` that fits existing short repo names (`xo-lang/xo`, `xo-lang/llm`, `xo-lang/ui`) and leaves room to support both Windows ARM64 and Linux ARM64 guests over time.

## Decision

- Repository: `xo-lang/visor`
- Module path: `github.com/xo-lang/visor`
- CLI binary: `visor`
- macOS desktop app: `Visor.app`
- Prose spelling: **Visor** (capitalized); lowercase `visor` for CLI/paths/identifiers.

## Consequences

- Clean, short CLI commands (`visor run`, `visor create`, `visor snapshot`).
- Signals "hypervisor / window into another OS" without hardcoding "Windows" into the repo name.

## Alternatives

- `xo-lang/vm`, `xo-lang/vmm`: clear but generic as a desktop app name.
- `xo-lang/winvm`: too narrow if Linux guests are added later.
- `xo-lang/pane`, `xo-lang/sill`, `xo-lang/glaze`: good desktop metaphors, less immediately evocative of a hypervisor.
