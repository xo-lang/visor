# Repository Layout

Planned package layout for `github.com/xo-lang/visor`:

| Path | Language | Stage | Responsibility |
| --- | --- | --- | --- |
| `cmd/visor/` | Xo | 1–3 | CLI (`visor`, `visor ui`, `visor run`, `visor vm`, `visor linux`, `visor uefi`, `visor create-disk`, `visor clone-disk`, `visor sandbox`, `visor mcp`, `visor install-cli`, `visor mcp install`, probes) and macOS app entry point. Its unit tests (`*_test.xo`) run in `scripts/test.sh` with `./mcp`. |
| `hv/` | C shim + Xo bindings (`use c`) | 1 | Minimal flat C wrapper around macOS `Hypervisor.framework` (`hv_vm_*`, `hv_vcpu_*`, `hv_gic_*`). |
| `vmm/` | Xo | 1–3 | VM lifecycle, vCPU run loops, VM-exit decoding, direct ARM64 Linux kernel loader (`linux.xo`), `.visorvm` bundle config/lifecycle (`vmconfig.xo`), Manager UI controller (`manager.xo`), memory manager, balloon policy, auto-freeze. |
| `board/` | Xo | 1–2 | ARM64 virtual board GPA map, EDK2 UEFI flash loader, FDT builder (including Linux `/chosen`), ACPI table generator, PCIe ECAM, PL011 UART, PL031 RTC. |
| `tpm/` | Xo + thin `libtpms` C shim | 2 | vTPM 2.0 CRB MMIO register state machine in Xo backed by `libtpms`. |
| `virtio/` | Xo | 2–3 | Modern VirtIO-PCI transport, split/packed virtqueues, and devices (`scsi`/`blk`, `gpu` 2D, `net`, `fs`, `vsock`, `balloon`, `input`). |
| `net/` | Xo | 2 | Pure-Xo user-space SLiRP-style NAT switch (`10.0.2.0/24`: ARP, DHCP, ICMP, DNS proxy, UDP, TCP) + CIDR/wildcard egress policy over `std/net` & `std/udp`. |
| `usb/` | Xo | 2 | Minimal xHCI USB controller + HID keyboard/tablet (for inbox Windows Setup input and optional USB audio). |
| `ui/` | Obj-C shim + Xo bindings (`use c`) | 2–3 | Thin `AppKit` VM display (`visor_ui_app.m`), VM Library & Creator/Editor window (`visor_manager.m`), Metal `CAMetalLayer` zero-copy scanout + hardware cursor, `NSEvent` forwarding, `CoreAudio`. |
| `storage/` | Xo | 2–3 | Sparse / APFS `clonefile` CoW disk helpers (`disk.xo`) and VM state/memory snapshot serialization (`snapshot.xo`). |
| `guest/proto/` | Xo (`darwin/arm64` + `windows/arm64`) | 3 | Shared typed `virtio-vsock` framing (`AgentMsg`, `FrameStream`, URL validation) imported by both host VMM and guest agent. |
| `guest/agent/` | Xo (`windows/arm64`) | 3 | Windows 11 ARM64 desktop integration agent binary (`visor-agent.exe`) over `virtio-vsock`. |
| `guest/sandboxproto/` | Xo (`darwin/arm64` + `linux/arm64`) | 3 | Shared typed `VSRPC` JSON/base64 protocol for host ↔ Linux sandbox exec/streaming over dedicated UART1. |
| `guest/sandboxd/` | Xo (`linux/arm64` static ELF) | 3 | Zero-dependency statically linked Linux ARM64 sandbox daemon (`visor-sandboxd`) injected via pure-Xo CPIO initramfs overlay. |
| `scripts/` | Shell | 1–3 | Build (`build.sh`), relocatable `Visor.app` packaging (`package-app.sh`), Developer ID signing & notarization (`sign-macos.sh`), release (`release.sh`), and end-to-end test (`test.sh`). |
| `.github/workflows/` | YAML | 4 | `ci.yml` (unit tests and guest builds on Linux ARM), `mac.yml` (by hand: Mac build, FDT/NAT/bundle checks, `Visor.app` packaging) and `release.yml` (tag-triggered signed/notarized `Visor.app` + CLI tarball + `SHA256SUMS`). |
| `knowledgebase/` | Markdown | 1–3 | Durable ADRs (`decisions/`), traps (`gotchas/`), and infra/language-gap notes (`infrastructure/`). |
| `work/` | Gitignored | 1–3 | Local EDK2 binaries, Windows ISOs, `virtio-win` ISOs, disk images, and test snapshots (never committed). |
