# <img src="assets/visor-logo.png" height="36" align="absmiddle" alt="Visor logo"> Visor

An ARM64 virtual machine manager and AI-agent sandbox for Apple Silicon Macs, written in [Xo](https://github.com/xo-lang/xo) on top of `Hypervisor.framework`. It runs Windows 11 ARM64, Linux ARM64, and airgapped Linux and headless Windows 11 sandboxes (`visor sandbox`).

Download signed builds from [Releases](https://github.com/xo-lang/visor/releases). The full guide is [MANUAL.md](MANUAL.md).

## Features

- **Guests:** Windows 11 Pro ARM64 (Secure Boot, vTPM 2.0, no hardware-check bypasses) and Linux ARM64 (UEFI or direct kernel boot).
- **Agent sandboxes:** `visor sandbox` runs commands and interactive terminals in airgapped Linux microVMs (`debian`, `alpine`, saved images, `--disk-gb` sparse sizing, persistent `--data-disk`) and **headless Windows 11 ARM64 sandboxes** (`--image "Windows 11 ARM64"`, instant APFS CoW clones, interactive ConPTY `cmd.exe`/`powershell.exe` via `visor sandbox shell`, optional `--snapshot` warm resume). `visor mcp` exposes sandboxes as an MCP server. See [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md).
- **Desktop:** native macOS VM library (`Visor.app` with **Install Command Line Tool (`visor`)…** menu item) and Metal display, clipboard and file drag and drop between Mac and guest, shared folders, audio.
- **3D graphics:** OpenGL and Vulkan for Linux guests; DirectX 11/12 and Vulkan for Windows guests (experimental).
- **Efficiency:** APFS-sparse disks with automatic `DISCARD`/`F_PUNCHHOLE` disk reclamation, proactive Linux RAM reclamation (`VIRTIO_BALLOON_F_FREE_PAGE_REPORTING` with immediate macOS RSS drop), instant copy-on-write clones, memory snapshots, idle CPU freeze, several VMs at once.

## Requirements

- Apple Silicon Mac, macOS 15 or newer.
- Building from source: Xcode Command Line Tools and Xo 0.63 or newer.

```sh
./scripts/build.sh                     # builds bin/visor and the guest agents
./bin/visor install-cli                # links `visor` onto your PATH (or use Visor.app's app menu)
./bin/visor                            # VM library UI (VMs live in ~/Visor/)
./bin/visor sandbox --dir . -- uname -a
./bin/visor sandbox --image "Windows 11 ARM64" --no-dir   # interactive headless Windows ConPTY shell
```

## Limitations

- **ARM64 guests only.** No x86 emulation (Windows' built-in Prism runs x86/x64 apps inside the guest).
- **Windows 3D is experimental and off by default** (`--gpu-3d`). Vulkan presents through a CPU copy, so it is FIFO-only and runs at roughly 60 to 100 FPS. Long, uncapped Vulkan loads have crashed Windows with `0x133 DPC_WATCHDOG_VIOLATION` (under investigation).
- **Frame rate follows the Mac display.** Guest frames are paced to the host refresh rate.
- **Linux OpenGL:** VirGL tops out at OpenGL 3.0 / ES 3.0; OpenGL 4.6 comes through Zink.
- **Vulkan on Metal gaps:** no 64-bit float shaders, wireframe fill, wide lines, or pipeline statistics queries.
- **Direct3D 12** needs macOS 26 or newer; macOS 15 falls back to Direct3D 11.

## Drivers and components

| Where | What | Used for |
|---|---|---|
| Host | `Hypervisor.framework` | CPU, memory, and GICv3 virtualization |
| Host | [virglrenderer](https://github.com/utmapp/virglrenderer) (utmapp fork) | VirtIO-GPU 3D command decoding (VirGL and Venus) |
| Host | [ANGLE](https://chromium.googlesource.com/angle/angle) | OpenGL ES on Metal |
| Host | KosmicKrisp ([Mesa](https://mesa3d.org)) and [MoltenVK](https://github.com/KhronosGroup/MoltenVK) | Vulkan on Metal |
| Host | [DXMT](https://github.com/utmapp/dxmt) | Direct3D 11 on Metal |
| Host | [vkd3d-proton](https://github.com/HansKristian-Work/vkd3d-proton) | Direct3D 12 on Vulkan |
| Firmware | EDK2 / AAVMF (Debian `qemu-efi-aarch64`) | UEFI and Secure Boot, fetched by `visor firmware pull` |
| Windows guest | [virtio-win](https://github.com/virtio-win/kvm-guest-drivers-windows) (Microsoft-signed) | Storage, network, input, balloon, 2D display |
| Windows guest | [viogpu3d](https://github.com/utmapp/viogpu-wddm) + Mesa Venus | 3D display driver (opt-in) |
| Windows guest | `visor-agent.exe` (Xo) | Headless `GuestExec`, interactive ConPTY shell (`std/pty`), clipboard, file transfer, display resize |
| Linux guest | Kernel VirtIO drivers + Mesa (VirGL, Venus, Zink) | Devices and 3D |

Everything else (VMM, VirtIO devices, NAT networking, vTPM, snapshots, guest agents) is written in Xo, with thin C and Objective-C shims only where Apple's APIs require them.

## Documentation

- [MANUAL.md](MANUAL.md): user guide and CLI reference
- [WHY_VISOR.md](WHY_VISOR.md): comparison with Docker, UTM, Parallels, and other VMMs
- [DESIGN.md](DESIGN.md): architecture and device model
- [knowledgebase/](knowledgebase/README.md): design decisions, gotchas, and infrastructure notes
- [AGENTS.md](AGENTS.md): rules for contributors and agents
- [SECURITY.md](SECURITY.md): security policy

## License

[MIT](LICENSE) © 2026 Joseph Spurrier
