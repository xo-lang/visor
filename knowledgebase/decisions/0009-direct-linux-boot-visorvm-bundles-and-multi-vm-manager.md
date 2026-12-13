# ADR 0009: Direct ARM64 Linux Boot, `.visorvm` Bundles, and Multi-VM Manager UI

- **Status:** Accepted (2026-12-13)
- **Context:** Visor previously booted ARM64 guests exclusively through EDK2 UEFI firmware via long CLI invocations (`visor uefi --fw ... --disk ...`), had no persistent VM configuration format, and offered no GUI for creating, configuring, or running multiple VMs concurrently.

## Decision

1. **Direct ARM64 Linux Kernel Boot (`visor linux` / `vmm/linux.xo` + `board/fdt.xo`):**
   - Implement the Linux ARM64 boot protocol (`Documentation/arch/arm64/booting.rst`) in pure Xo without UEFI or GRUB.
   - `parse_and_unpack_arm64_kernel` supports raw ARM64 `Image` (`0x644d5241` magic at `0x38`), gzip-compressed `Image.gz`, and Linux EFI `zboot` (`MZ..zimg` with `"gzip"` payload, as shipped by Alpine, Ubuntu, Debian, and Fedora) using Xo's `std/compress.gunzip`.
   - `build_virt_fdt_linux` populates `/chosen` with `stdout-path`, `bootargs`, `linux,initrd-start`, and `linux,initrd-end` (u64).
   - `compute_linux_layout` places FDT at `ram_base` (`0x40000000`), kernel at `text_offset` (or `+2 MiB`), and initrd 2 MiB-aligned past `kernel + image_size + 8 MiB`; vCPU 0 starts at `PC = kernel_ipa`, `X0 = fdt_ipa`, `X1..X3 = 0`.

2. **Portable `.visorvm` Bundle Format & Unified `VmConfig` (`vmm/vmconfig.xo`):**
   - Store saved VMs in `~/Visor/<Name>.visorvm/` by default (overridable via `--dir`).
   - Each `.visorvm` bundle directory contains `config.json` (`VmConfig` with `derive Json`, mapping every CLI option 1:1), optional bundle-local `disk.img` and `vars.fd` (relative paths resolve inside the bundle, `~/...` expands to home, absolute paths work directly), plus runtime `vm.lock` and `vm.run.json` (`pid`, `control_addr`).
   - CLI commands: `visor run <NAME|BUNDLE>`, `visor vm list|create|clone|stop|delete`, and `visor` (no args) / `visor ui` / `visor manager`.
   - APFS `clonefile` Copy-on-Write powers `visor vm clone` for near-instant, zero-extra-space cloning of bundle-local disk images.

3. **Concurrent Multi-VM Execution from a Single Binary:**
   - Apple's `Hypervisor.framework` permits at most one `hv_vm_create` instance per process.
   - Visor runs each VM in its own isolated `bin/visor run <bundle>` child process, guarded by an exclusive `os.fs.try_lock` on `<bundle>/vm.lock` so two processes cannot corrupt the same disk image.
   - Per-process resources are already isolated: PID-scoped POSIX SHM (`/vfb_<pid>_<seq>`) for GUI scanout, ephemeral `127.0.0.1:0` loopback ports for both `HostServices` and `ControlServer` (`vm.run.json` records the bound port so `visor vm stop` and the Manager UI can gracefully shut down any running VM).

4. **Native macOS VM Library & Creator/Editor UI (`vmm/manager.xo` + `ui/visor_manager.m`):**
   - Launching `visor` with no arguments (or `visor ui` / `visor manager`) opens a native macOS AppKit window (`bin/visor-ui --manager <lib_dir>`) driven by pure Xo over newline-delimited JSON pipes (`stdin`/`stdout`).
   - Provides a sidebar showing all `~/Visor/*.visorvm` bundles with live running/stopped status + PID, preset creation (*Windows 11 ARM64*, *Linux (UEFI)*, *Linux (Direct Kernel)*), a 4-tab editor exposing every `VmConfig`/CLI option, inline sparse disk creation, APFS CoW cloning, Finder reveal, deletion, and concurrent Start/Stop of multiple VMs.

## Consequences

- ARM64 Linux boots directly to userspace in ~1–2 seconds with zero UEFI overhead while keeping full VirtIO-BLK/SCSI/GPU/Net/FS/Input/Audio/Balloon and xHCI USB support.
- Users can create, edit, save, clone, and run multiple Windows and Linux VMs side by side from either the native macOS UI or the CLI using one portable `.visorvm` format.
- All business logic (kernel unpacking, layout math, bundle persistence, file locking, process management, control IPC) stays in pure Xo; Objective-C remains strictly limited to the thin AppKit view layer (`ui/visor_manager.m`).
