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

1. **Low-level memory & MMIO primitives (`Observed 2026-12-12` — `MutBytes` + `--backend=llvm` validated):**
   - *Observed:* Returning `{ void *p; int64_t n; }` by value from `use c` (`vhv_gpa_mut_bytes`) directly yields Xo's `@move_only MutBytes` window over guest RAM (`ZeroCopyMem`), and `open_direct` (`F_NOCACHE`) + `read_ranges(List[ReadReq])` transfers scatter-gather VirtIO-BLK reads directly into guest physical memory with zero `Bytes` copy (`24` live EDK2 `VirtioBlkDxe` zero-copy transfers observed on boot).
   - *Benchmark (`--backend=llvm` vs native `arm64`):* On an identical 4-vCPU EDK2 boot (~81.2k exits incl. 5s shell countdown), native `arm64` finished in `11.33s` (`user 5.68s, sys 0.62s`) and `xo build --backend=llvm` finished in `11.57s` (`user 5.75s, sys 0.69s`) — native `arm64` already matches LLVM on Visor's VM-exit loop while compiling much faster.
   - *Remaining Need:* Unaligned/aligned scalar atomic loads/stores on `MutBytes` for VirtIO packed/split ring descriptor polling without crossing FFI per-descriptor.

2. **C-FFI callbacks & opaque pointers (`Watchlist`):**
   - *Need:* Clean, low-overhead interop between Xo and `hv/` (`Hypervisor.framework`), `ui/` (`NSWindow`/`NSEvent` callbacks), and `tpm/` (`libtpms` state callbacks).
   - *What to measure:* Ergonomics of passing C function pointers / user-context pointers across `use c` boundaries, plus parameter-pairing quirks (see [gotchas/c-ffi-char-ptr-size-pair.md](../gotchas/c-ffi-char-ptr-size-pair.md)).

3. **OS-thread pinning for vCPUs (`Observed 2026-12-12`, Xo `#2094`):**
   - *Area:* Stdlib (`std/task`) / Runtime
   - *Tracking:* `xo-lang/xo` task `#2094` (Proposed ADR pending Visor OK)
   - *Symptom / Need:* `Hypervisor.framework` requires `hv_vcpu_create` and `hv_vcpu_run` to run on the same OS thread, and macOS `AppKit` requires OS thread 0. Xo `0.60.0` `std/task` has no `lock_os_thread()` primitive yet.
   - *Current Workaround:* `hv/visor_hv.c` provides `vhv_vcpu_create_pinned()` + batched `vhv_vcpu_step()` (applying PC/register/vtimer updates and capturing `pc`/`srt_val`/`x0..x3` in one mailbox round-trip), cutting 4-vCPU EDK2 boot kernel `sys` time by 3.2x (`2.01s -> 0.62s`, `12.89s -> 11.33s` wall-clock).
   - *Proposed Xo Improvement:* Approved ADR `0816` (`Scope.spawn_pinned` + `task.pin_main()`), which will eliminate the C `pthread` mailbox completely once landed.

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
7. **Stage 2 performance, zero-copy DMA, and VM snapshots (`hv/` + `virtio/blk.xo` + `storage/snapshot.xo` + `vmm/machine.xo`):**
   - `std/prelude` `MutBytes` (`{void *p; int64_t n}`) + `open_direct` + `read_ranges(List[ReadReq])` worked cleanly on native ARM64 for zero-copy `virtio-blk` DMA directly into guest RAM (`blk_zc=24` live EDK2 transfers).
   - `Chan.try_send`/`try_recv` + `Atomic[Bool].swap` enabled clean zero-CPU vCPU freeze/wake signaling in pure Xo (`--idle-freeze-ms`).
   - Xo `0.61.0` tracking items confirmed by `lead` for Visor: `#2092` (scoped guest memory/MMIO ergonomics), `#2093` (ADR 0815), `#2094` (ADR 0816 `task.pin_main()`), `#2099` (`Ok(())` pattern on native backends), `#2100` (`{}` arm in `match`), `#2101` (`UInt32 <<` overflow trap vs wrapping shift, ADR 0818), `#2102` (`Mutex.with` CoW of large `Bytes`), and `#2103` (atomic loads/stores on `MutBytes` for virtqueue ring polling, **ADR 0817 — landed on Xo `main` at `14ef2dc5b2` for `0.61.0`**).

8. **Bulk copy & fill on `MutBytes` for zero-copy DMA / framebuffer blits (`Landed on Xo main at fdfb212daa — ADR 0819 for 0.61.0`):**
   - *Area:* Stdlib (`std/prelude` `MutBytes`) / Compiler (`#2121`)
   - *Symptom / Need:* `MutBytes` (`{ void *p; int64_t n }`) already supports `.len()`, `.slice(at, n)`, `fs.read_ranges`, and (`ADR 0817`) scalar atomic loads/stores, but lacked bulk memory copy or fill. When `virtio/gpu.xo` blits dirty rectangles from guest RAM (`hv.gpa_mut_bytes`) straight into a shared zero-copy framebuffer (`IOSurface` / unified-memory `MTLBuffer` via `ui`), or when `virtio/net.xo` / `storage/snapshot.xo` move bulk guest DMA buffers, Xo previously had to allocate intermediate `Bytes` buffers or cross C shims.
   - *Current Workaround (Visor `0.60.0`):* Copy via `hv.gpa_read` → `Bytes` → `ui.fb_write_row` (`vui_fb_write_row` `memcpy` into unified-memory SHM `MTLBuffer`).
   - *Landed Solution (ADR 0819, `fdfb212daa`, Xo `0.61.0`):* Three bounds-checked methods on `MutBytes`:
     - `dst.copy_from_mut(src: MutBytes) -> Int` (overlap-safe `memmove` from offset 0)
     - `dst.copy_from(src: Bytes) -> Int` (`memcpy` from offset 0)
     - `dst.fill(byte: UInt8)` (`memset`, low 8 bits)
   - Combined with `#2102` (`Mutex.with` CoW fix) and ADR `0817` (`load_acquire_`/`store_release_` + `fence`), Visor can adopt 100% pure-Xo zero-copy GPU/network/virtqueue/snapshot paths as soon as the `0.61.0` seed lands.

9. **`derive Json` for `Map` with non-`Str` keys, and `UInt64` writes on `BytesBuilder` (Observed 2026-12-15, ADR 0014 device snapshots):**
   - *Area:* Stdlib (`std/json`, `BytesBuilder`) / Compiler (literal typing)
   - *Symptom:*
     - `derive Json` rejects any struct field typed `Map[UInt32, T]` or `Map[UInt64, T]` (XO0404), although Go's `encoding/json` encodes integer map keys as strings. Device models keyed by resource ID or guest port (`VirtioGpu.resources`, the `VirtioVsock` credit maps, `PFlash.pages`, `VirtioFs` inode tables) therefore cannot derive `Json`.
     - `BytesBuilder.write_le(v: Int, n)` has no `UInt64` overload, so writing a register value `>= 2^63` faults at run time (`Int(UInt64)` conversion). This crashed the first live snapshot of a real kernel.
     - `UInt64(0xffff_8000_dead_beef)` is rejected (XO0421, "does not fit Int") because the literal is typed as `Int` before the conversion. Only a typed binding (`let v: UInt64 = 0x...`) works.
   - *Current Workaround:* Explicit state structs that flatten maps into `List` of pairs (`GpuState`, `VsockState`, `PFlashState`, `BalloonState`); `write_u64` in `storage/snapshot.xo` writes two 32-bit halves; typed `let` bindings in tests.
   - *Proposed Xo Addition:*
     - `derive Json` support for integer-keyed `Map` and for `Set[T]` (as a JSON array), matching Go.
     - `BytesBuilder.write_le_u64` / `write_be_u64`, or a `write_le` that accepts any integer type.
     - Typing an integer literal from the argument of a conversion call (`UInt64(lit)`).

10. **No `AF_VSOCK` sockets in `std/net` (Observed 2026-12-15, Linux guest agent on NixOS; resolved in Xo 0.63.0):**
   - *Area:* Stdlib (`std/net`) / FFI
   - *Symptom:* `guest/agent-linux` cannot open a vsock stream from Xo, so it spawns `python3 -c` with a small socket bridge (`vsock_bridge_py_script`) and a Python clipboard helper. On a guest without `python3` (NixOS by default, minimal Arch) the agent process runs but never connects: no clipboard, no drag and drop, `agent_connected: false`, and no error is printed.
   - *Current Workaround:* The clipboard helper is now Xo (`guest/agent-linux/clip.xo`). Vsock still goes through the python3 bridge; without python3 the agent dials the host's TCP compat bridge `10.0.2.2:5500` (ADR 0015), which needs the VM network. Tried and ruled out (2026-12-15): `use c` (no cross-link from macOS, and a glibc-linked agent breaks NixOS), `systemd-ssh-proxy` (fd-passing, not a stdio relay), `systemd-socket-proxyd` (no vsock target), `use go` (removed), importing `std/native/llrt/sock` (std-internal).
   - *Proposed Xo Addition:* `net.vsock_connect(cid, port)` / `net.vsock_listen(port)` returning the same stream type as TCP (Linux `AF_VSOCK`, `sockaddr_vm`), or a documented `use c` recipe for raw `socket`/`connect` with a custom `sockaddr` that yields an Xo stream. Either removes the Python dependency from the Linux agent.
   - *Update 2026-12-15:* Visor no longer depends on this: the agent's first transport is a virtio-console port (ADR 0016). In Xo, `os.net.dial("vsock:CID:PORT")` exists on the unreleased branch `vsock-dial` (Xo ADR 0824); its static linux/arm64 probe connected to Visor's host CID 2 port 5500 from a Debian 13 guest and got `connection refused` on an unused port. Once released, the agent can drop the python3 bridge.
   - *Resolved 2026-12-16 (Xo 0.63.0):* `os.net.dial("vsock:2:5500")` is in the release. The agent dials vsock directly and the python3 bridge is gone (ADR 0016 revision).

11. **Enum variant fields cannot have default values (Observed 2026-12-17, ADR 0017 protocol and control commands):**
   - *Area:* Language
   - *Symptom:* Adding a field to a wire enum variant (`ExecReq`, `TypeText`, `MouseMove`) breaks every construction site and every pattern, and `Field: T = default` is rejected on variant fields although it works on struct fields.
   - *Current Workaround:* New fields are `T?` (a missing JSON key decodes as `None`, which also keeps old peers compatible) and every construction site passes `None` explicitly; patterns gain a `_`.
   - *Proposed Xo Addition:* Defaults on enum variant fields with the struct-field rules, used by constructors and by `derive Json` for a missing key; optionally `..` in variant patterns to ignore remaining fields.

12. **`??` binds looser than `==` inside a match-arm default (Observed 2026-12-17):**
   - *Area:* Language (precedence)
   - *Symptom:* `x ?? _ => true == false` parsed the default as `(true == false)`; a test passed for the wrong reason until rewritten with `let` bindings.
   - *Current Workaround:* Bind the `??` result with `let` before comparing.
   - *Proposed Xo Addition:* A lint (or error) when a `??` operand is an unparenthesized comparison, as Go vet and Rust clippy do for mixed precedence.

13. **`os.fs.create_temp_dir` returns the same name to parallel tests (Observed 2026-12-17):**
   - *Area:* Stdlib / test runner
   - *Symptom:* Tests run in parallel with a seeded per-test random source, so two tests calling `create_temp_dir("visor-ops")` got the same directory and stepped on each other's files.
   - *Current Workaround:* `"${temp_dir(os.env)}/prefix-${tag}-${os.proc.pid()}"` with a per-test tag.
   - *Proposed Xo Addition:* Make `create_temp_dir` use `mkdtemp` semantics (atomic create with retry on `EEXIST`) regardless of the seeded random source, or seed per-test from the test name.

14. **Capability values in tests are not `Os` (Observed 2026-12-17):**
   - *Area:* Stdlib / test runner
   - *Symptom:* A `test` block's `os` is `TestOs`, so a function taking `os: Os` cannot be called from a test; exec and file helpers had to take `proc: Proc, fs: Fs, clock: Clock, tasks: task.Group` separately.
   - *Current Workaround:* Pass the individual capabilities (which is arguably better style anyway).
   - *Proposed Xo Addition:* Document the pattern in the testing guide, or let `TestOs` satisfy `Os` under `--real`.

15. **`Signal` has no `Display` (Observed 2026-12-17, ADR 0018):**
   - *Area:* Stdlib
   - *Symptom:* `"received ${sig}"` for a `Signal` from `os.proc.notify` fails with XO0404.
   - *Current Workaround:* A `match` mapping the variants to `"SIGINT"`, `"SIGTERM"`, `"SIGHUP"`.
   - *Proposed Xo Addition:* `derive Display` on `std.Signal` with the conventional `SIGxxx` names.
   - *Resolved 2026-12-23 (Xo 0.65.3):* `Signal.display()` gives the POSIX name. Visor still uses its own `match`.

16. **`Fs.sub` does not confine symbolic links (Observed 2026-12-17, ADR 0020):**
   - *Area:* Stdlib (security)
   - *Symptom:* `os.fs.sub(dir)` rejects `..` in the text of a path but the OS follows links, so a link inside `dir` reads and writes outside it. Visor's guest shares were built on it and were escapable. There is also no `open` with `O_NOFOLLOW`, no `*at` call and no way to hold a directory descriptor.
   - *Current Workaround:* A C shim (`hv/visor_cfs.c`) with `openat(root, parent, O_NOFOLLOW_ANY)` and `*at` calls on the last name; file contents reach std `File` by reopening `/dev/fd/N`.
   - *Proposed Xo Addition:* Make `Fs.sub` a real root, like Go 1.24's `os.Root` (`openat2 RESOLVE_BENEATH` on Linux, `O_NOFOLLOW_ANY` on macOS), or add `Fs.root(dir)` with that guarantee, plus `Fs.lstat` and an `open_nofollow` option. Document clearly that the current `sub` is textual.
   - *Resolved 2026-12-23 (Xo 0.65.3):* `Fs.sub` answers `FsErr.Denied` for a link that leaves its folder. Visor keeps `hv/visor_cfs.c`, which also holds the folder open and replaces files by descriptor.

17. **`FileInfo` has no mode, inode or device (Observed 2026-12-17, ADR 0019):**
   - *Area:* Stdlib
   - *Symptom:* Comparing trees needs `fs.mode(path)` as a second call per file, and there is no way to tell that an opened file is the one that was checked (no inode), which is part of why the share fix went to C.
   - *Current Workaround:* A separate `fs.mode` call; C `fstat` for identity.
   - *Proposed Xo Addition:* `FileInfo.mode`, `FileInfo.inode` and `FileInfo.device` (Go's `FileMode` and `Sys()`).
   - *Resolved 2026-12-23 (Xo 0.65.3):* `FileInfo` has `mode`, `inode` and `device`. Visor does not use them yet.

18. **`walk_dir` reports cleaned paths, not paths built from its argument (Observed 2026-12-17):**
   - *Area:* Stdlib (docs)
   - *Symptom:* `walk_dir(fs, "$TMPDIR/x")` with `$TMPDIR` ending in `/` returned `.../T/x/...` while the argument held `T//x`, so stripping the argument as a prefix failed silently and every path came back absolute.
   - *Current Workaround:* `ws_clean_path` on both sides before comparing.
   - *Proposed Xo Addition:* Document it, and add `Fs.rel(base, path)` / `path.clean` helpers like Go's `filepath.Rel` and `filepath.Clean`.

19. **`ServerConn` has no `close_write`, and `Conn`/`ServerConn` share no interface (Observed 2026-12-17, ADR 0024):**
   - *Area:* Stdlib
   - *Symptom:* A relay that handles dialed and accepted TCP connections needs a hand-written enum wrapper (`net.PeerConn`). Accepted connections cannot be half-closed, so a guest's FIN closes the Mac side fully.
   - *Current Workaround:* `PeerConn { Dialed(Conn), Accepted(ServerConn) }`; `close_write` on an accepted connection closes it.
   - *Proposed Xo Addition:* `ServerConn.close_write()`, and a common `TcpStream` interface (read, write, close_write, close, deadlines) implemented by both.

20. **`Child` has no non-blocking wait (Observed 2026-12-17):**
   - *Area:* Stdlib
   - *Symptom:* A parent polling for a child's ready file cannot tell that the child has already exited, so failures surfaced only at the timeout.
   - *Current Workaround:* The child writes `serve-error` and the parent polls for it.
   - *Proposed Xo Addition:* `Child.try_wait() -> Int?`, or `wait` with a deadline.
   - *Resolved 2026-12-23 (Xo 0.65.3):* `Child.try_wait() -> Int?`. `spawn_sandbox_daemon` uses it, so a sandbox process that ends without a `serve-error` (a crash) is reported at once.

21. **Xo 0.64.1 and later, native backend: undefined local symbol (Observed 2026-12-21):**
   - *Area:* Compiler
   - *Symptom:* `xo build ./cmd/visor` with Xo 0.64.1, 0.65.0 and 0.65.2 fails in the assembler: `local symbol 'LpdPNtZz_f19_b603' not defined` in `prog-darwin.0.s`. 0.63.2 builds the same source.
   - *Current Workaround:* build with 0.63.2, or with `--backend=llvm` on 0.65.2.
   - *Proposed Xo Fix:* emit every block that a branch in the function names.
   - *Resolved 2026-12-23 (Xo 0.65.3):* `scripts/build.sh` builds with the native backend again and requires 0.65.3.

22. **Xo 0.65: `{}` as the last arm of a `match` that ends a `defer` block (Observed 2026-12-21):**
   - *Area:* Language
   - *Symptom:* `defer { match x { Some(v) => { ... } None => {} } }` fails with `XO0401` since 0.65.0 (0.64.1 accepts it): the empty arm is read as an empty Map.
   - *Current Workaround:* `if let Some(v) = x { ... }`.
   - *Resolved 2026-12-23 (Xo 0.65.3):* `{}` arms at the end of a `defer` are empty blocks again. The `if let` form stays.
