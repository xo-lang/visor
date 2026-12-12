# Passing a Concrete `var` Struct to a `var` Interface Parameter Fails with `XO1510`

Status: Observed 2026-12-12 (`xo 0.60.0 darwin/arm64`)

## Symptom

Passing a mutable concrete struct (`var disk = mem_disk_new(...)`) to a function taking a `var` interface parameter (`var disk: BlockBackend`) passes typechecking but fails SSA verification (even with `XO_BACKEND_CACHE=off`):

```text
error XO1510: ... call VirtioBlk.mmio_write ... argument 4 has type MemDisk, want xo.iface[BlockBackend]
```

## Cause

Xo `0.60.0`'s SSA lowering does not insert the concrete-to-interface boxing/unboxing wrapper around `var` interface arguments (only non-`var` interface arguments box automatically).

## Fix / Workaround

Make interface parameters non-`var` (`disk: BlockBackend`) and put interior mutability behind a `Mutex[T]` (for in-memory fakes like `MemDisk`) or an OS handle (`Int` fd / C shim handle for `FileDisk`). Also logged in `knowledgebase/infrastructure/xo-language-gaps.md` for a compiler fix in `xo-lang/xo`.
