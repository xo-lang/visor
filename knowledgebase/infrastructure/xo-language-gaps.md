# Xo Language, Stdlib & Compiler Gaps Tracked by Visor

Visor doubles as a real-world systems-programming stress test for **Xo** (`xo-lang/xo`). Whenever building Visor exposes a missing language feature, stdlib gap, C-FFI ergonomic issue, or compiler/codegen bottleneck, record it here instead of silently hacking around it so additions to Xo can be planned cleanly.

## Format

For each item, record:
- **Area:** Language / Stdlib / C-FFI / Compiler-LLVM / Cross-Compile (`windows/arm64`)
- **Status:** `Watchlist` (anticipated area to test) | `Observed YYYY-MM-DD` (confirmed while building Visor) | `Planned` | `Landed in xo vX.Y`
- **Symptom / Need:** What Visor needed to express or achieve.
- **Current Workaround:** How Visor handles it today.
- **Proposed Xo Improvement:** Clean, general addition to Xo (not Visor-specific).

---

## Initial Watchlist (Areas Visor Will Stress-Test First)

0. **Hex/base format specifiers on unsigned integers (`Observed 2026-12-12`, Xo `#2093`):**
   - *Area:* Language (`XO0180`)
   - *Tracking:* `xo-lang/xo` task `#2093` (Proposed ADR pending Visor OK)
   - *Symptom / Need:* String interpolation `"0x${pa:x}"` on `UInt64` / `UInt32` fails with `XO0180: a base, sign or zero padding formats an Int; UInt64 may not fit one`. VMM code constantly formats 64-bit physical addresses, ESR syndromes, and system registers (including values with bit 63 set that cannot convert to signed `Int`).
   - *Current Workaround:* Custom `hex64(v: UInt64) -> Str` helper in Visor.
   - *Proposed Xo Improvement:* Allow `:x`, `:X`, `:b`, `:o`, and zero-padding width specs directly on unsigned integer types (`UInt8`..`UInt64`).

0b. **Compiler bug: `var` interface parameter fails SSA verification (`Observed 2026-12-12`, `xo 0.60.0`, Xo `#2092`):**
   - *Area:* Compiler (SSA lowering, `XO1510`)
   - *Tracking:* `xo-lang/xo` bug `#2092` (reproduced at `e3730447c7`)
   - *Symptom / Need:* Calling `fn foo(var d: BlockBackend)` with a concrete `var disk = mem_disk_new(...)` passes typechecking but fails SSA verification even with `XO_BACKEND_CACHE=off`: `argument has type MemDisk, want xo.iface[BlockBackend]`.
   - *Current Workaround:* Use non-`var` interface parameters (`d: BlockBackend`) with interior `Mutex[T]` or OS handle mutability.
   - *Proposed Xo Improvement:* Either box/unbox concrete `var` arguments at `var` interface call sites in SSA lowering, or reject concrete→`var` interface widening cleanly in typechecking with an actionable diagnostic.

1. **Low-level memory & MMIO primitives (`Watchlist`):**
   - *Need:* Unaligned/aligned little-endian loads & stores on raw guest RAM pointers, volatile/atomic loads & stores for VirtIO rings (`avail`/`used` descriptor barriers), and `madvise(MADV_DONTNEED / MADV_FREE)` flags in `std/mmap`.
   - *What to measure:* Whether `std/mmap` + raw/atomic primitives compile down to clean single ARM64 instructions under `--backend=llvm` without bounds/RC overhead in hot VirtIO/VM-exit loops.

2. **C-FFI callbacks & opaque pointers (`Watchlist`):**
   - *Need:* Clean, low-overhead interop between Xo and `hv/` (`Hypervisor.framework`), `ui/` (`NSWindow`/`NSEvent` callbacks), and `tpm/` (`libtpms` state callbacks).
   - *What to measure:* Ergonomics of passing C function pointers / user-context pointers across `use c` boundaries, plus parameter-pairing quirks (see [gotchas/c-ffi-char-ptr-size-pair.md](../gotchas/c-ffi-char-ptr-size-pair.md)).

3. **OS-thread pinning for vCPUs (`Observed 2026-12-12`, Xo `#2094`):**
   - *Area:* Stdlib (`std/task`) / Runtime
   - *Tracking:* `xo-lang/xo` task `#2094` (Proposed ADR pending Visor OK)
   - *Symptom / Need:* `Hypervisor.framework` requires `hv_vcpu_create` and `hv_vcpu_run` to run on the same OS thread, and macOS `AppKit` requires OS thread 0. Xo `0.60.0` `std/task` has no `lock_os_thread()` primitive yet.
   - *Current Workaround:* `hv/visor_hv.c` provides `vhv_vcpu_create_pinned()`, which owns a dedicated `pthread` per vCPU and marshals calls safely from any Xo M:N `os.tasks.spawn` task.
   - *Proposed Xo Improvement:* Pin a task to its OS thread (e.g. `task.lock_os_thread()` or a pinned-thread task option) so VMM/GUI loops can bind directly without a C `pthread` mailbox.

4. **Packed binary structs & bitfields (`Watchlist`):**
   - *Need:* Clean construction and parsing of ACPI tables, PCIe config space headers, VirtIO split/packed ring descriptors, xHCI TRBs, and ARM64 ESR_EL2 syndrome bitfields.
   - *What to measure:* Ergonomics and codegen efficiency of manual bit-shifts + `std/binary` vs. whether Xo would benefit from packed/bitfield layout helpers.

5. **`windows/arm64` cross-compilation & Win32 desktop APIs (`Observed 2026-12-12: pure-Xo cross-compile works; Win32 FFI TBD`):**
   - *Verified:* `xo build --targets=windows/arm64 -o ./bin/visor-agent ./guest/agent` cleanly produces a 2.8 MB native `PE32+ Aarch64` Windows executable directly from macOS with zero Windows SDK or MSVC.
   - *Next to test:* Calling Win32 clipboard, `ChangeDisplaySettingsEx`, `AF_VSOCK` / `viosock`, and Windows Service APIs via `use c` from macOS cross-builds.

6. **`Ok(())` tuple pattern rejected on native backends (`XO1201`) & `Mutex.with` CoW (`Observed 2026-12-12`):**
   - *Observed:* `match f.truncate(size) { Ok(()) => ... }` passes typechecking and fails `xo build` with `XO1201: not available on the native backends (arm64, amd64, LLVM) yet: this tuple pattern`; workaround is `Ok(_) => ...`.
   - *Observed:* `Mutex.with(fn(var st) { ... })` holds a backup `pack_orig` reference (`rc >= 2`), causing `Bytes.put*` on large `Bytes` fields inside `Mutex` to trigger full CoW copies (see [mutex-with-cow-large-bytes.md](../gotchas/mutex-with-cow-large-bytes.md)).
   - *Observed:* Shifting a 32-bit `UInt32` left (`<<`) when non-zero bits shift past bit 31 traps with `integer overflow`; CIDR mask building and 32-bit TCP sequence math must widen to `UInt64` and mask `& 0xffffffff`.
   - *Observed:* Empty map literal `{}` in `None => {}` parses as `Map[_, _]` instead of unit block `()` if an earlier `match` arm returns a non-unit expression (such as `map.remove(k)` returning `V?`); discard the `remove` return value (`let _ = ...`) or add trailing `()`.
   - *Positive finding:* Xo's built-in `Net.only` capability attenuation, `std/udp`, `BytesBuilder.write_be/put_be`, `task.Group.spawn_background`, and static TOCTOU check (`XO0804`) made building a policy-enforced user-space NAT router (`net/nat.xo`) clean in pure Xo.
