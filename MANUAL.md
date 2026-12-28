# Visor Manual

Complete guide to building, configuring, and running Windows 11 ARM64 and Linux ARM64 virtual machines with **Visor** on Apple Silicon Macs.

## Table of Contents

1. [Requirements & Building](#1-requirements--building)
2. [Native macOS VM Library UI](#2-native-macos-vm-library-ui)
3. [The `.visorvm` Bundle Format](#3-the-visorvm-bundle-format)
4. [Running Multiple VMs Concurrently](#4-running-multiple-vms-concurrently)
5. [GUI vs. Headless Mode](#5-gui-vs-headless-mode)
6. [CLI Reference](#6-cli-reference)
7. [Linux ARM64 Guide (UEFI & Direct Kernel)](#7-linux-arm64-guide-uefi--direct-kernel)
8. [Windows 11 ARM64 & Host ↔ Guest Integration](#8-windows-11-arm64--host--guest-integration)
9. [VM Window Controls, Snapshots & Networking Policy](#9-vm-window-controls-snapshots--networking-policy)
10. [Autonomous Control API (`--control-addr`)](#10-autonomous-control-api---control-addr)
11. [Linux ARM64 Agent Sandboxes (`visor sandbox`)](#11-linux-arm64-agent-sandboxes-visor-sandbox)
12. [Testing, Packaging & Signed Releases](#12-testing-packaging--signed-releases)

---

## 1. Requirements & Building

- **Host:** Apple Silicon Mac (`arm64` macOS) with Xcode Command Line Tools (`clang`) and the **Xo** toolchain (`xo`).
- **UEFI Firmware (for UEFI-booted Linux or Windows):**
  - **One-click / one-command download (recommended):** Run `./bin/visor firmware pull` or click **`Download…`** next to **UEFI Firmware** in the Manager UI (or **File → Download Latest UEFI Firmware…**). Visor automatically downloads the latest official Debian `qemu-efi-aarch64` package and extracts `AAVMF_CODE.ms.fd` (Windows 11 Secure Boot), `AAVMF_VARS.ms.fd`, and `AAVMF_CODE.fd` (standard Linux UEFI) into `~/Visor/` with zero extra tools required.
  - Standard ARM64 UEFI (Linux) also auto-detects Homebrew QEMU's `/opt/homebrew/share/qemu/edk2-aarch64-code.fd` if installed.
  - Direct ARM64 Linux kernel boot requires **no UEFI firmware at all**.

Build all binaries (`bin/visor` signed with `com.apple.security.hypervisor`, `bin/visor-ui`, and `bin/visor-agent.exe`):

```sh
./scripts/build.sh
```

---

## 2. Native macOS VM Library UI

Launch the native AppKit VM Library & Creator window by running Visor with no arguments (or `visor ui` / `visor manager`):

```sh
./bin/visor
# Or point at a custom VM library folder:
./bin/visor ui --dir /path/to/my-vms
```

### Library Window Overview

- **Left Sidebar:** Lists all `*.visorvm` bundles in `~/Visor/` sorted alphabetically with a live status indicator (`●` green when running + PID, `○` gray when stopped), boot mode, vCPUs, and RAM. Double-clicking a stopped VM starts it.
- **Top Bar Actions:**
  - **`+ New VM ▾`:** Choose a preset (*Windows 11 ARM64 (UEFI)*, *Linux (UEFI)*, or *Linux (Direct Kernel)*) to pre-populate sensible defaults.
  - **`Start` / `Stop`:** Launches the selected VM in an isolated child process or sends a clean shutdown request to a running VM.
  - **`Clone…`:** Clones the selected stopped VM using APFS Copy-on-Write (`clonefile`) — near-instant with zero extra disk usage until blocks diverge.
  - **`Finder`:** Reveals the `.visorvm` bundle folder in macOS Finder.
  - **`Delete`:** Permanently deletes a stopped `.visorvm` bundle (blocked while the VM is running).
  - **`Refresh`:** Rescans `~/Visor/`.
- **Tabbed Configuration Editor** (1:1 parity with every CLI flag; irrelevant fields hide automatically based on OS preset, boot mode, network mode, and balloon settings):
  1. **General:** VM name, OS preset, Boot Mode (`uefi` / `linux` — shown for Linux presets), vCPUs, RAM (MiB + quick GiB presets), display width × height (+ quick resolution presets), and checkboxes for GUI window, VirtIO-GPU, and Audio.
  2. **Boot & Storage:** Context-aware boot section — **UEFI Boot** (firmware path with **`Download…`** button to fetch the latest official AAVMF Secure Boot firmware on demand, plus NVRAM vars) for Windows 11 and Linux UEFI, or **Direct Linux Kernel Boot** (`Image`, `Image.gz`, EFI `zboot`, initrd, cmdline) for Linux Direct — followed by **Disks & Media** (primary disk + **`Create Sparse…`** inline APFS sparse disk creator + Read-Only toggle, CD-ROM ISO, and Windows-only VirtIO Driver ISO).
  3. **Sharing & Network:** Shared host folder (`VirtIO-FS`), mount tag, Read-Only toggle, network mode (`nat` / `none`), and comma-separated host allow/deny lists (shown when NAT is enabled).
  4. **Efficiency & Debug:** Idle auto-freeze timeout (ms), automatic VirtIO-Balloon reclamation, manual balloon target (MiB — shown when automatic balloon is unchecked), MMIO exit tracing, and read-only bundle path.

- **Built-in Updater:** On launch, the Manager UI silently checks GitHub Releases and displays an **`Update vX.Y.Z`** button in the top bar whenever a newer release is available (you can also check manually via **Visor → Check for Updates…** or `visor update`). Every update is verified against `SHA256SUMS`, `codesign --verify --deep --strict`, and matching Developer ID Team ID before replacing `Visor.app` and relaunching.

Keyboard shortcuts in the Manager UI: `⌘N` New Windows 11 VM, `⌘S` Save VM, `⌘R` Start/Stop VM, `⌘D` Clone VM, `⌘L` Refresh Library.

---

## 3. The `.visorvm` Bundle Format

Saved VMs live in **`~/Visor/<Name>.visorvm/`** by default (overridable with `--dir`). Each bundle is a portable directory:

```text
~/Visor/Ubuntu ARM64.visorvm/
├── config.json     # Full VM configuration (VmConfig JSON)
├── disk.img        # Optional bundle-local APFS sparse disk image
├── vars.fd         # Optional bundle-local UEFI NVRAM variables (UEFI VMs)
├── vm.lock         # Runtime advisory file lock while running
└── vm.run.json     # Runtime PID and loopback control address while running
```

### Path Resolution Rules

Any path field in `config.json` (`fw_path`, `vars_path`, `kernel_path`, `initrd_path`, `disk_path`, `cdrom_path`, `virtio_iso_path`, `share_dir`) resolves as:
- **Relative path** (e.g. `disk.img`, `vars.fd`): resolved inside the `.visorvm` bundle directory. Moving or cloning the bundle keeps it self-contained.
- **`~/...` path**: expands to the current user's home directory.
- **Absolute path** (e.g. `/opt/homebrew/share/qemu/edk2-aarch64-code.fd`): used directly.

### `config.json` Field Reference

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `version` | `int` | `1` | Schema version. |
| `name` | `string` | `"New VM"` | Display name (used in sidebar and window title). |
| `os_preset` | `string` | `"linux-uefi"` | `"windows11"`, `"linux-uefi"`, or `"linux-direct"`. |
| `boot_mode` | `string` | `"uefi"` | `"uefi"` (EDK2 firmware) or `"linux"` (direct ARM64 kernel boot). |
| `cpus` | `int` | `4` | Virtual CPU count (`1..16`). |
| `ram_mb` | `int` | `4096` | Guest RAM in MiB (`>= 128`). |
| `gui` | `bool` | `true` | Open a native macOS Metal display window. |
| `enable_gpu` | `bool` | `true` | Attach VirtIO-GPU 2D display device. |
| `width` / `height` | `int` | `1280` / `800` | Initial guest display resolution. |
| `audio` | `bool` | `true` | Enable audio output (USB Audio / VirtIO-SND → CoreAudio). |
| `fw_path` | `string` | `""` | UEFI flash code image (used when `boot_mode == "uefi"`). |
| `vars_path` | `string` | `""` | UEFI NVRAM variables file (copied from template on create). |
| `kernel_path` | `string` | `""` | ARM64 Linux kernel (`Image`, `Image.gz`, or EFI `zboot`). |
| `initrd_path` | `string` | `""` | Optional Linux initrd/initramfs image. |
| `cmdline` | `string` | `""` | Linux kernel command line written to FDT `/chosen/bootargs`. |
| `disk_path` | `string` | `""` | Primary VirtIO-BLK raw disk image. |
| `disk_ro` | `bool` | `false` | Mount primary disk read-only. |
| `cdrom_path` | `string` | `""` | Optional ISO attached via VirtIO-SCSI + USB CD-ROM. |
| `virtio_iso_path` | `string` | `""` | Optional second CD-ROM (e.g. `virtio-win.iso` for Windows). |
| `share_dir` | `string` | `""` | Host macOS folder shared via VirtIO-FS and host HTTP/WebDAV. |
| `share_tag` | `string` | `"visor"` | VirtIO-FS mount tag. |
| `share_ro` | `bool` | `false` | Mount shared folder read-only. |
| `net_mode` | `string` | `"nat"` | `"nat"` (userspace NAT `10.0.2.15/24`) or `"none"` (airgapped). |
| `net_allow` | `string[]` | `[]` | Optional host allowlist (exact domains or `*.example.com`). |
| `net_deny` | `string[]` | `[]` | Optional host denylist. |
| `idle_freeze_ms` | `int` | `0` | Auto-pause guest when window is hidden/idle for N ms (`0` = off). |
| `balloon_auto` | `bool` | `true` | Enable automatic VirtIO-Balloon memory reclamation. |
| `balloon_target_mb` | `int` | `0` | Manual VirtIO-Balloon reclaim target in MiB (`0` = automatic). |
| `trace_mmio` | `bool` | `false` | Print guest MMIO exits to stdout for debugging. |

---

## 4. Running Multiple VMs Concurrently

Apple's `Hypervisor.framework` allows one active VM per process. Visor runs each VM in its own isolated `bin/visor` child process so you can run **multiple Windows and Linux VMs simultaneously** from the same binary:

- **From the Manager UI:** Select a VM and click **Start**, then select another VM and click **Start**. Each GUI VM gets its own titled window (`Visor — <VM Name>`) backed by PID-scoped shared memory.
- **From the CLI:** Run `./bin/visor run "VM A"` and `./bin/visor run "VM B"` in separate terminals (or backgrounded).
- **Safety:** Each bundle holds an exclusive file lock (`vm.lock`) while running; attempting to start the same `.visorvm` bundle twice is cleanly rejected to prevent disk corruption.
- **Status & Stop:** Run `./bin/visor vm list` to see every VM's running state and PID, and `./bin/visor vm stop "<Name>"` to gracefully shut down a specific VM via its ephemeral loopback control port.

---

## 5. GUI vs. Headless Mode

Every VM can run either with a native macOS GUI window or headless in the terminal:

- **GUI mode (`gui: true`, `enable_gpu: true`):** Opens the Metal desktop window.
- **Headless with virtual GPU (`gui: false`, `enable_gpu: true`):** Runs without a macOS window while still supporting `--screenshot` or remote display inside the guest.
- **Pure headless / serial-only (`gui: false`, `enable_gpu: false`):** No macOS window and no VirtIO-GPU; guest serial output (`ttyAMA0`) streams directly to stdout/stdin.

You can override a saved VM's mode at launch without editing its `config.json`:

```sh
./bin/visor run "My VM" --headless   # force headless for this run
./bin/visor run "My VM" --gui        # force GUI window for this run
```

---

## 6. CLI Reference

### Top-Level Commands

| Command | Description |
| --- | --- |
| `visor` (no args) / `visor ui [--dir DIR]` | Launch the native macOS VM Library & Creator UI. |
| `visor run <NAME\|BUNDLE> [flags]` | Run a saved `.visorvm` bundle (by name in `~/Visor/` or by path). |
| `visor vm list [--dir DIR]` | List all `.visorvm` bundles with live running/stopped status and PID. |
| `visor vm create <NAME> [flags]` | Create a new `.visorvm` bundle (`--preset`, `--disk-gb`, and any VM flag). |
| `visor vm clone <SRC> <NEW_NAME> [--dir DIR]` | APFS CoW clone a stopped `.visorvm` bundle. |
| `visor vm stop <NAME\|BUNDLE> [--force] [--dir DIR]` | Ask a running VM to shut down and wait until it is off. Its power is cut after 120 s, or at once with `--force`; a Windows guest that is still working then (it installs updates while it shuts down) keeps its power for up to 2 hours. |
| `visor vm wait\|exec\|put\|get\|ctl\|update-agent <NAME> …` | Wait for the guest agent, run a guest command, copy files, or send a raw control command (see [section 10](#10-autonomous-control-api---control-addr)). |
| `visor vm prune [--dir DIR]` | Delete `--ephemeral` bundles left behind by a crash. |
| `visor vm delete <NAME\|BUNDLE> [--dir DIR]` | Delete a stopped `.visorvm` bundle. |
| `visor firmware pull [--dir DIR]` | Download and extract the latest official ARM64 UEFI Secure Boot firmware (`AAVMF_CODE.ms.fd`, `AAVMF_VARS.ms.fd`, `AAVMF_CODE.fd`) into `~/Visor/` (or `--dir`). |
| `visor firmware status [--dir DIR]` | Show detected UEFI firmware paths for Windows 11 Secure Boot and Linux UEFI. |
| `visor update [--check]` | Check for the latest GitHub Release (`xo-lang/visor`), verify SHA-256 + Apple Developer ID code signature, and update `Visor.app` (or standalone CLI install) in place. |
| `visor version` | Print the installed Visor version (`CFBundleShortVersionString` / `VERSION`). |
| `visor linux --kernel PATH [flags]` | Direct ARM64 Linux kernel boot (no UEFI, no bundle required). |
| `visor uefi --fw PATH [flags]` | Direct EDK2 UEFI boot (no bundle required). |
| `visor create-disk <PATH> <SIZE_GB>` | Create a standalone APFS sparse raw disk image. |
| `visor clone-disk <SRC> <DST>` | APFS `clonefile` Copy-on-Write clone a disk image. |
| `visor fdt` | Emit the generated ARM64 Flattened Device Tree (DTB) to stdout. |
| `visor probe` / `smp-probe` / `snapshot-probe` / `net-probe` | Built-in Hypervisor.framework, 2-vCPU SMP, snapshot, and NAT self-tests. |

### `visor run` Override Flags

- `--dir DIR`: Library directory (default `~/Visor`).
- `--gui` / `--headless`: Override saved GUI mode for this run.
- `--no-audio` / `--audio`: Override the saved audio setting for this run only (use `--no-audio` for automated tests). Unknown flags are ignored with a warning.
- `--cdrom PATH`: Override or attach an ISO for this run.
- `--timeout-ms N`: Stop automatically after `N` ms (useful for CI/scripts).
- `--control-addr HOST:PORT`: Bind the JSON control server to an explicit address (defaults to ephemeral `127.0.0.1:0`).
- `--prompt TEXT` / `--send TEXT`: Auto-type `TEXT` to the serial console once `TEXT` in `--prompt` appears.
- `--gpu-3d` / `--no-gpu-3d`: Override the saved 3D acceleration setting.
- `--share-dir DIR` / `--share-ro` / `--no-share`: Override the Mac shared folder for this run.
- `--host-forward GUEST_PORT:HOST_PORT` (or `GUEST_PORT:HOST_ADDR:HOST_PORT`, repeatable): let the guest reach a Mac service at `10.0.2.2:GUEST_PORT`, in GUI and headless runs. Saved per VM as `host_forwards` in `config.json`.
- `--allow-guest-exec`: Allow `GuestExec`, `GuestPutFile` and `GuestGetFile` for this run (saved per VM as `"guest_exec": true`; off by default, ADR 0017).
- `--ephemeral [--name NAME]`: Run a throwaway APFS clone of the VM (named `NAME`, default `<VM> (ephemeral <pid>)`) and delete it when the VM stops, including on Ctrl-C. The source VM must be stopped.
- `--help` / `-h`: Show these flags.

Serial and log output written to a file or pipe has ANSI escape sequences removed; set `VISOR_RAW_SERIAL=1` to keep them. Errors print one line; set `VISOR_DEBUG=1` for a stack trace.

### Shared VM Flags (`visor linux`, `visor uefi`, and `visor vm create`)

| Flag | Description |
| --- | --- |
| `--name NAME` | VM name (or first positional argument in `visor vm create`). |
| `--preset PRESET` | (`vm create`) `windows11`, `linux-uefi`, or `linux-direct`. |
| `--disk-gb N` | (`vm create`) Create an `N` GiB sparse `disk.img` inside the bundle. |
| `--dir DIR` | (`vm *`) Override VM library directory (default `~/Visor`). |
| `--cpus N` | Number of vCPUs (default `1` on raw CLI, `4` on presets). |
| `--ram-mb N` | Guest RAM in MiB. |
| `--fw PATH` / `--vars PATH` | UEFI code flash and writable NVRAM vars file. |
| `--kernel PATH` | Direct ARM64 Linux kernel (`Image`, `Image.gz`, or EFI `zboot`). |
| `--initrd PATH` | Optional Linux initrd/initramfs. |
| `--cmdline STR` | Linux kernel boot arguments. |
| `--disk PATH` / `--disk-ro` | Primary VirtIO-BLK disk image (and read-only mode). |
| `--cdrom PATH` | Installer or live ISO (VirtIO-SCSI + USB CD-ROM). |
| `--virtio-iso PATH` | Secondary ISO (e.g. `virtio-win.iso`). |
| `--gui` / `--headless` | Enable or disable the native macOS window. |
| `--gpu` / `--no-gpu` | Enable or disable VirtIO-GPU 2D. |
| `--width W` / `--height H` | Initial display dimensions. |
| `--audio` / `--no-audio` | Enable or disable CoreAudio output. |
| `--screenshot PATH` | Save a PNG screenshot on exit (headless or GUI). |
| `--share HOST_DIR[:TAG[:ro]]` | Share a macOS directory via VirtIO-FS and host HTTP/WebDAV. |
| **--net shared\|nat\|host-only\|none** | Shared Virtual LAN (`shared`, VM-to-VM + internet), isolated NAT (`nat`), only Mac services (`host-only`), or airgapped (`none`). Anything else is an error. |
| `--net-allow HOSTS` | Comma-separated egress allowlist (e.g. `github.com,*.ubuntu.com`). |
| `--net-deny HOSTS` | Comma-separated egress denylist. |
| `--idle-freeze-ms N` | Auto-pause hidden/idle VM after `N` ms. |
| `--no-balloon-auto` / `--balloon-target-mb N` | Tune VirtIO-Balloon memory reclamation. |
| `--save-snapshot DIR` / `--restore-snapshot DIR` | Save a snapshot at exit, or start from one (RAM, vCPUs, GIC, devices and disks). |
| `--control-addr HOST:PORT` | Enable JSON TCP control server. |
| `--prompt TEXT` / `--send TEXT` | Wait for serial text, then inject input. |
| `--timeout-ms N` | Automatic exit timeout in milliseconds. |
| `--trace-mmio` | Log MMIO accesses to stdout. |

---

## 7. Linux ARM64 Guide (UEFI & Direct Kernel)

Both **Linux (UEFI)** and **Linux (Direct Kernel)** can be configured and launched directly from the Visor Manager UI (no terminal required), or from the CLI.

> **Architecture note:** Apple Silicon's Hypervisor.framework runs **64-bit ARM (`aarch64` / `arm64`) only**. Always download **`aarch64`** (Alpine, Fedora) or **`arm64`** (Ubuntu, Debian) images — **do not** download 32-bit `armv7` or `armhf`.

### Linux UEFI Setup

Use **Linux (UEFI)** to install and run standard ARM64 Linux distributions from an official ISO image (Ubuntu, Debian, Fedora, Alpine).

#### Required Before First Boot

| Item | Required? | How to Get / Create It |
| --- | --- | --- |
| **1. UEFI Firmware** (`AAVMF_CODE.fd`) | **Required** | Click **`Download…`** next to **UEFI Firmware** on **Boot & Storage** in the Manager UI (or run `./bin/visor firmware pull`). Visor also auto-detects Homebrew QEMU's `/opt/homebrew/share/qemu/edk2-aarch64-code.fd` if installed. |
| **2. Virtual Hard Drive** (`disk.img`) | **Required** | **Must exist on disk before booting.** When you click **Create VM** (or **Save**) in the Manager UI, Visor automatically creates a `32` GiB APFS sparse `disk.img` inside `~/Visor/<VM>.visorvm/` if it does not exist yet. Click **`Create Sparse…`** for a custom size. |
| **3. ARM64 Linux Installer ISO** (**CD-ROM ISO**) | **Required for install** | Download an official `aarch64` / `arm64` ISO: [Ubuntu ARM64](https://ubuntu.com/download/server/arm) (for **Ubuntu Desktop / Live** or standard `ubuntu-…-live-server-arm64.iso`, click **Alternative and previous releases** on Ubuntu's download page—avoid `+largemem`), [Debian ARM64](https://www.debian.org/distrib/), [Fedora ARM64](https://fedoraproject.org/server/download), or [Alpine Linux Virtual ARM64](https://alpinelinux.org/downloads/). Clear this field after installation. |

#### Step-by-Step in the Manager UI

1. Open `Visor.app` and click **`+ New VM ▾` → `Linux ARM64 (UEFI)`**.
2. On the **General** tab, set **vCPUs** (`4`), **Memory** (`2 GiB` or `4 GiB`), and **Display Size**.
3. Switch to the **Boot & Storage** tab:
   - **UEFI Firmware:** If blank, click **`Download…`**. Visor downloads and extracts `~/Visor/AAVMF_CODE.fd` automatically and fills in the field.
   - **Primary Disk:** Leave as `disk.img` (Visor creates a `32` GiB sparse disk when you save), or click **`Create Sparse…`** for a custom size.
   - **CD-ROM ISO:** Click **Browse…** and select your downloaded ARM64 Linux `.iso`.
4. Click **Create VM**, then click **Start VM** and walk through the Linux installer.
5. After installation finishes, clear **CD-ROM ISO** on **Boot & Storage** and click **Save** so future boots launch directly from `disk.img`.
6. *(Optional — Desktop integration)* Mainline ARM64 Linux already includes all VirtIO, USB, GPU, audio, and network drivers. For two-way Mac ↔ Linux text/file clipboard sync, drag-and-drop onto `~/Desktop`, and auto-mounted `/mnt/visor` shared folders, click **Devices → Mount Visor Guest Tools (Drive 1)** in the running VM window and run:
   ```sh
   sudo bash /media/*/VISOR_TOOLS/install-visor-tools.sh
   ```
   *(On Fedora, the disc mounts at `/run/media/$USER/VISOR_TOOLS/install-visor-tools.sh`. No reboot is required.)*

#### CLI Equivalent

```sh
./bin/visor firmware pull

./bin/visor vm create "Ubuntu ARM64" \
  --preset linux-uefi \
  --cpus 4 --ram-mb 4096 --disk-gb 32 \
  --cdrom ~/Downloads/ubuntu-server-arm64.iso

./bin/visor run "Ubuntu ARM64"
```

### Linux Direct Kernel Setup

Use **Linux (Direct Kernel)** to skip UEFI completely and boot an ARM64 Linux ISO or custom kernel in ~2 seconds.

**Generic kernel & bootloader support (no distro-specific setup needed):**
- **Kernel formats:** Raw ARM64 `Image`, `Image.gz`, `Image.zst` (pure-Xo RFC 8878 Zstandard), Linux EFI `zboot` (`gzip` and `zstd`), and **PE32+ UKI / Ubuntu Stubble / systemd-stub** `.linux` containers.
- **Automatic ISO bootloader resolution:** When **Kernel Image**, **Initrd / Initramfs**, and **Kernel Cmdline** are left blank, Visor inspects the attached CD-ROM ISO automatically using a 4-tier resolver:
  1. **GRUB2** (`grub.cfg` / `loopback.cfg`, including `set` variable expansion and recursive `configfile` / `source` redirects like `EFI/BOOT/grub.cfg` → `boot/grub2/grub.cfg`).
  2. **Boot Loader Specification (UAPI.1 BLS)** (`loader/entries/*.conf`, used by systemd-boot, Archboot, NixOS, and newer Fedora/openSUSE ISOs).
  3. **Syslinux / Isolinux / Extlinux** (`KERNEL`/`LINUX`, `INITRD`, `APPEND`).
  4. **Generic fallback scan** pairing any ARM64 kernel and matching initrd inside the ISO.

*(Tip: For a standard full boot menu with **Try**, **Install**, **Safe Graphics**, or **Rescue** choices—or to install any OS permanently onto `disk.img`—use **Linux (UEFI)** above.)*

#### Required Before First Boot

| Item | Required? | How to Get / Create It |
| --- | --- | --- |
| **1. ARM64 Linux Live ISO** (**CD-ROM ISO**) | **Required** *(unless providing a custom kernel)* | For an instant live boot (no install), download a **Live** `aarch64` / `arm64` ISO: [Alpine Linux Virtual ARM64](https://alpinelinux.org/downloads/) (**VIRTUAL → `aarch64`**, e.g. `alpine-virt-…-aarch64.iso`), **Ubuntu Desktop / Live Server ARM64** (`ubuntu-…-desktop-arm64.iso` or `ubuntu-…-live-server-arm64.iso`, found under **Alternative and previous releases** on [Ubuntu's ARM64 download page](https://ubuntu.com/download/server/arm)—skip `+largemem`), or **Fedora Workstation Live** (`Fedora-Workstation-Live-aarch64-…iso`, give it `4 GiB` RAM for GNOME). *(Installer-only ISOs like Debian `DVD-1` or Fedora Server `DVD` will boot into their installer; use **Linux (UEFI)** above if you want to install an OS permanently onto `disk.img`.)* Attach under **CD-ROM ISO**—no manual extraction needed. |
| **2. Kernel Image** | **Optional** | Leave blank to auto-extract from **CD-ROM ISO** (cached in the `.visorvm` bundle). Only fill in if booting a custom-built `arch/arm64/boot/Image`, `Image.gz`, `Image.zst`, or `vmlinuz`. |
| **3. Initrd / Initramfs** | **Optional** | Leave blank to auto-extract from **CD-ROM ISO**. Only fill in when providing a custom initramfs. |
| **4. Kernel Cmdline** | **Optional** | Leave blank to auto-detect from the ISO's GRUB2 / BLS / Syslinux config (with `console=ttyAMA0 console=tty0` merged automatically). Override only for custom boot flags (e.g. `root=/dev/vda1`). |

#### Step-by-Step in the Manager UI

1. Open `Visor.app` and click **`+ New VM ▾` → `Linux (Direct Kernel)`**.
2. On the **General** tab, set **vCPUs** (`4`), **Memory** (`2 GiB`), and **Display Size**.
3. Switch to the **Boot & Storage** tab:
   - Leave **Kernel Image**, **Initrd / Initramfs**, and **Kernel Cmdline** **blank** (they are optional!).
   - Under **CD-ROM ISO**, click **Browse…** and pick your ARM64 Linux `.iso` (e.g. `alpine-virt-…-aarch64.iso`).
   - Optionally click **`Create Sparse…`** next to **Primary Disk** if you want persistent disk storage.
4. Click **Create VM**, then click **Start VM**. Visor automatically extracts the kernel, initrd, and `grub.cfg` cmdline from the ISO and boots straight into Linux!

#### CLI Equivalent

```sh
# Direct boot straight from an ISO (~2 seconds to login prompt; kernel/initrd/cmdline auto-detected)
./bin/visor linux --cpus 4 --ram-mb 1024 --no-gpu --cdrom path/to/alpine-virt-aarch64.iso

# Or with an explicit custom kernel + initrd
./bin/visor linux \
  --cpus 4 --ram-mb 1024 --no-gpu \
  --kernel path/to/vmlinuz-virt \
  --initrd path/to/initramfs-virt \
  --cdrom path/to/alpine-virt-aarch64.iso \
  --cmdline "modules=loop,squashfs,sd-mod,usb-storage console=ttyAMA0 earlycon=pl011,0x09000000"
```

For a graphical Linux desktop from the CLI, omit `--no-gpu` and pass `--gui`.

### Mounting a Shared Host Folder in Linux

When `--share ~/Projects:visor` is configured, mount it inside Linux with:

```sh
sudo mkdir -p /mnt/host
sudo mount -t virtiofs visor /mnt/host
```

Symbolic links in the shared folder appear in the guest as links and are resolved inside the guest, so a link that points outside the shared folder leads nowhere; the Mac never follows one ([ADR 0020](knowledgebase/decisions/0020-confined-guest-shares.md)). `chmod +x` works and changes only the execute bits of the Mac file.

### Guest Tools and 3D Graphics on Linux

With **3D acceleration** on, Linux has two OpenGL drivers: **VirGL** (OpenGL 3.0 / ES 3.0, rendered through ANGLE on Metal) and **Zink** (OpenGL 4.6 / ES 3.2, on Mesa's Venus Vulkan driver over KosmicKrisp). Vulkan apps use **Venus** directly. `install-visor-tools.sh` makes Zink the default for applications while the desktop shell, compositor, X server and login screen stay on VirGL:

- It installs the distro's Venus Vulkan driver if it is missing, and only switches to Zink when that driver is present. Without Venus, OpenGL stays on VirGL.
- The setting is a per-program Mesa driconf file: `/usr/share/drirc.d/90-visor-zink.conf`, or `/etc/drirc` on NixOS. Delete it (or re-run the installer with `sudo VISOR_NO_ZINK=1 bash install-visor-tools.sh`) to keep every program on VirGL.
- Check what an app gets with `glxinfo -B` (`zink Vulkan 1.x(Virtio-GPU Venus ...)` vs `virgl (...)`) and `vulkaninfo --summary`. Zink prints a harmless `fillModeNonSolid` warning (wireframe polygon mode is missing on Metal).
- The agent reaches the Mac over a dedicated virtio-console port (`/dev/virtio-ports/org.visor.agent.0`), which needs no network; the installer adds a udev rule so your desktop user can open it. If the port is missing or busy it uses vsock, then the VM network at `10.0.2.2:5500`. It needs no `python3`. Clipboard sync uses `wl-clipboard` on compositors with data control (KDE, COSMIC, wlroots) and `xclip` on GNOME and X11; the agent logs which (`visor-agent: clipboard via ...`).

### Reaching Linux Before Anyone Logs In

The agent normally starts with the desktop, so `visor vm exec`, `put`, `get` and `wait` need a logged-in user. On a guest with systemd you can start it at boot instead, which also suits servers without a desktop:

```sh
sudo VISOR_AGENT_AT_BOOT=1 bash install-visor-tools.sh
```

- **User:** commands run as the user who ran `sudo`, as before, not as root. Use `sudo` in the command for more.
- **After login** the same agent serves the desktop: clipboard, drag-and-drop, and commands that open windows. Commands started before the login keep running.
- **Security:** a Mac that may run commands in the VM (`"guest_exec": true` or `--allow-guest-exec`) can then do so without anyone logging in to the guest. This is why it is off by default.
- `visor vm wait` then returns when the guest has booted, not when a desktop is up.
- Running the installer again keeps the choice; `VISOR_AGENT_AT_BOOT=0` goes back to starting with the desktop. The log is in `journalctl -u visor-agent`. NixOS and systems without systemd are not supported ([ADR 0046](knowledgebase/decisions/0046-linux-agent-at-boot.md)).

### Tested Linux Desktops

Tested with 4 vCPUs, 8 GiB RAM, a 64 GiB disk and 3D on, after running the guest tools (December 2026):

| Distro | Desktop | OpenGL for apps | Vulkan | Notes |
| --- | --- | --- | --- | --- |
| Debian 13 | GNOME (Wayland) | Zink 4.6 | Venus 1.3 | Works as installed. |
| Ubuntu 26.04.1 LTS | GNOME (Wayland) | Zink 4.6 | Venus 1.4 | Desktop ISO, default install. `glxinfo`/`vulkaninfo` need `sudo apt install mesa-utils vulkan-tools`. |
| Fedora 45 | KDE Plasma (Wayland) | Zink 4.6 | Venus 1.4 | Disc mounts at `/run/media/$USER/VISOR_TOOLS`. |
| openSUSE Tumbleweed | KDE Plasma (Wayland) | Zink 4.6 | Venus 1.4 | Venus ships separately as `libvulkan_virtio`; the installer adds it. An AutoYaST install from the DVD has only the DVD repo, which lacks it: add the online OSS repo first. |
| Rocky / AlmaLinux / RHEL 10 | GNOME (Wayland) | VirGL 3.0 | llvmpipe (software) | EL10's Mesa is built without Venus, so no Zink and no hardware Vulkan. Rebuilding the el10 Mesa SRPM with `rpmbuild -bb --define 'with_virtio 1'` adds Venus and gives Zink 4.6 (recipe in `knowledgebase/gotchas/virgl-desktop-opengl-30-angle-metal.md`). The clipboard tools come from EPEL, which the installer enables (`VISOR_NO_EPEL=1` skips it). |
| Pop!_OS 24.04 | COSMIC (Wayland) | Zink 4.6 | Venus 1.4 | The COSMIC shell stays on VirGL. The installer has no time zone step (clock starts on UTC). |
| Kali Rolling | Xfce (X11) | Zink 4.6 | Venus 1.4 | Xorg stays on VirGL. |
| NixOS 26.05 | GNOME (Wayland) | Zink 4.6 | Venus 1.4 | See below. |
| Arch Linux ARM | GNOME (Wayland) | Zink 4.6 | Venus 1.4 | Installed from the community archboot aarch64 ISO; install `vulkan-virtio` (the guest tools add it). |

**NixOS:** the installer can't edit the store-managed `/etc/fstab` or `/etc/udev/rules.d` (the udev line lets the agent open its console port; without it the agent uses the network). Add this to `/etc/nixos/configuration.nix` and run `sudo nixos-rebuild switch`, then run the guest tools:

```nix
hardware.graphics.enable = true;
environment.systemPackages = with pkgs; [ wl-clipboard xclip ];
fileSystems."/mnt/visor" = { device = "visor"; fsType = "virtiofs"; options = [ "nofail" ]; };
services.udev.extraRules = ''
  SUBSYSTEM=="virtio-ports", ATTR{name}=="org.visor.agent.0", TAG+="uaccess"
'';
```

**Arch Linux ARM** has no official UEFI installer ISO; the community [archboot](https://release.archboot.com/aarch64/latest/iso/) aarch64 ISO works (see `knowledgebase/infrastructure/linux-guest-distro-matrix.md` for the scripted install).

---

## 8. Windows 11 ARM64 & Host ↔ Guest Integration

### Required Before First Boot

To boot and install Windows 11 ARM64, four things must be in place on the **Boot & Storage** tab:

| Item | Required? | How to Get / Create It |
| --- | --- | --- |
| **1. Secure Boot UEFI Firmware** (`AAVMF_CODE.ms.fd` + `AAVMF_VARS.ms.fd`) | **Required** | Click **`Download…`** next to **UEFI Firmware** in the Manager UI (or run `./bin/visor firmware pull`). Automatically downloads and extracts Debian's official [`qemu-efi-aarch64`](https://packages.debian.org/stable/qemu-efi-aarch64) firmware into `~/Visor/` — no manual `.deb` extraction needed. |
| **2. Virtual Hard Drive** (`disk.img`) | **Required** | **Must exist on disk before booting.** When you click **Create VM** (or **Save**) in the Manager UI, Visor automatically creates a `64` GiB APFS sparse `disk.img` inside `~/Visor/<VM>.visorvm/` if it does not exist yet (uses ~0 bytes on macOS until Windows writes to it). To pick a custom size (e.g. `128` GiB), click **`Create Sparse…`** next to **Primary Disk**. On the CLI, pass `--disk-gb 64` (or run `./bin/visor create-disk ... 64`). |
| **3. Windows 11 ARM64 ISO** (**CD-ROM ISO**) | **Required for install** | Download from [Microsoft Windows 11 Arm64 Download](https://www.microsoft.com/en-us/software-download/windows11arm64) (multi-edition ISO for Arm-based PCs) and attach under **CD-ROM ISO**. Clear this field after Windows is installed. |
| **4. Signed `virtio-win.iso`** (**VirtIO Driver ISO**) | **Required for install** | Download the direct stable ISO from Fedora/KVM ([virtio-win.iso](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso); archive at [virtio-win/virtio-win-pkg-scripts](https://github.com/virtio-win/virtio-win-pkg-scripts)) and attach under **VirtIO Driver ISO**. Windows Setup needs `viostor` from this ISO to detect the virtual hard drive. |

### Step-by-Step: Creating and Installing Windows 11 ARM64

1. Open `Visor.app` (or `./bin/visor`) and click **`+ New VM ▾` → `Windows 11 ARM64 (UEFI)`**.
2. On the **General** tab, set **vCPUs** (`4` or more) and **Memory** (`4096` or `8192` MiB).
3. Switch to the **Boot & Storage** tab:
   - **UEFI Firmware:** If blank (or to update to the latest version), click **`Download…`**. Visor installs `~/Visor/AAVMF_CODE.ms.fd` and `AAVMF_VARS.ms.fd` automatically and fills in the field.
   - **Primary Disk:** Leave as `disk.img` (Visor will automatically create a `64` GiB APFS sparse virtual drive when you save), or click **`Create Sparse…`** to choose a custom size (e.g. `128` GiB).
   - **CD-ROM ISO:** Click **Browse…** and select your downloaded Windows 11 ARM64 `.iso`.
   - **VirtIO Driver ISO:** Click **Browse…** and select `virtio-win.iso`.
4. Click **Create VM** (then verify the status bar confirms the VM and sparse disk were created), and click **Start VM**.
5. When UEFI prompts *"Press any key to boot from CD or DVD…"*, click inside the VM window and press a key.
6. During Windows Setup on the **"Select location to install Windows 11"** screen (the drive list will be blank initially):
   - Click **Load Driver** → **Browse**.
   - Expand the **`virtio-win`** CD-ROM drive (typically `E:`) and select **`E:\viostor\w11\ARM64`** → click **OK**.
   - Select **Red Hat VirtIO SCSI controller** (`E:\viostor\w11\ARM64\viostor.inf`) and click **Install**.
   - Your `64 GiB` unallocated drive (`Disk 0 Unallocated Space`) will appear — select it and click **Next**.
   - *(Optional: to have networking ready during Windows OOBE, click **Load Driver** once more right here and load **`E:\NetKVM\w11\ARM64`** before clicking **Next** — or on the "Let's connect you to a network" OOBE screen press `Shift + F10` and run `pnputil /add-driver E:\NetKVM\w11\ARM64\netkvm.inf /install`.)*
7. During Windows 11 Pro initial setup (OOBE), **to install without a Microsoft account**, on the *"How would you like to set up this device?"* screen choose **Set up for work or school** → **Sign-in options** → **Domain join instead**. This allows you to create a local username and password (no domain required).
8. After Windows reaches the desktop:
   - In the Visor VM window menu bar, click **Devices → Mount Visor Guest Tools (Drive 1)**.
   - Open File Explorer, open the **`VISOR_TOOLS`** CD drive, and double-click **`Install-Visor-Tools.cmd`**. It automatically:
     1. Installs all Microsoft-signed ARM64 VirtIO drivers (`viostor`, `NetKVM`, `viogpudo`, `vioinput`, `Balloon`, `vioscsi`, `viofs`, `viosock`) from your mounted `virtio-win.iso`.
     2. Deterministically switches Windows to single-monitor VirtIO-GPU mode (selecting PCI `VEN_1AF4&DEV_1050` via Win32 `SetDisplayConfig`), which Windows persists across future reboots.
     3. Installs and starts `visor-agent.exe` (`C:\ProgramData\Visor\visor-agent.exe`) for Mac ↔ Windows text & file clipboard sync, Mac → Windows drag-and-drop onto Desktop, and OpenURL sync.
     4. Automatically restarts Windows after 3 seconds so all drivers activate cleanly. *(The same `VISOR_TOOLS` drive also includes `Update-Visor-Agent.cmd` to upgrade `visor-agent.exe` in place with no restart required, and `Uninstall-Visor-Tools.cmd` to cleanly remove VirtIO drivers while preserving `viostor.inf` for testing.)*
   - *(Manual alternative: open **Terminal (Admin)** / **PowerShell (Admin)** and run `Get-ChildItem E:\*\w11\ARM64\*.inf | ForEach-Object { pnputil /add-driver $_.FullName /install }` — avoid `virtio-win-guest-tools.exe` on Windows 11 ARM64 because its bundled x64 MSI sub-installer fails on ARM64.)*
   - Clear **CD-ROM ISO** (and optionally **VirtIO Driver ISO**) on **Boot & Storage** and click **Save** so future boots start directly from `disk.img`.

### VirtIO Driver Reference (`virtio-win.iso`)

Assuming `virtio-win.iso` is mounted as `E:` (substitute your CD-ROM drive letter if different):

| Driver Path (`virtio-win.iso`) | `.inf` File | Hardware / Purpose | When Needed |
| --- | --- | --- | --- |
| `E:\viostor\w11\ARM64` | `viostor.inf` | Primary virtual hard drive (`VirtIO-BLK` — `disk.img`) | **Required during Windows Setup** so the drive appears |
| `E:\NetKVM\w11\ARM64` | `netkvm.inf` | Ethernet networking (`VirtIO-Net` — `10.0.2.15/24` NAT) | During Setup/OOBE or on desktop for internet access |
| `E:\viogpudo\w11\ARM64` | `viogpudo.inf` | 2D Retina display (`VirtIO-GPU`) | Desktop — enables full display resolution & fast Metal rendering |
| `E:\vioinput\w11\ARM64` | `vioinput.inf` | Keyboard & absolute mouse pointer (`VirtIO-Input`) | Desktop — seamless mouse tracking without pointer capture |
| `E:\Balloon\w11\ARM64` | `balloon.inf` | Dynamic memory reclamation (`VirtIO-Balloon`) | Desktop — returns unused guest RAM back to macOS |
| `E:\vioscsi\w11\ARM64` | `vioscsi.inf` | Virtual CD-ROM / SCSI controller (`VirtIO-SCSI`) | Desktop — fast ISO mounting |
| `E:\viofs\w11\ARM64` | `viofs.inf` | Shared macOS host folders (`VirtIO-FS`) | Desktop — when sharing a Mac folder via VirtIO-FS |
| `E:\viosock\w11\ARM64` | `viosock.inf` | Host ↔ guest socket (`VirtIO-Vsock`) | Desktop — host/guest integration channel |

- **One-shot install (PowerShell Admin):** `Get-ChildItem E:\*\w11\ARM64\*.inf | ForEach-Object { pnputil /add-driver $_.FullName /install }` installs all Windows 11 ARM64 VirtIO drivers cleanly without `virtio-win-guest-tools.exe`'s ARM64 MSI issue.
- **Audio:** Works out of the box with no extra driver via Windows's built-in USB Audio Class 1.0 driver (`usbaudio.sys`).

### Host ↔ Guest Integration (`visor-agent.exe`)

`./scripts/build.sh` cross-compiles `bin/visor-agent.exe` (`windows/arm64`) from the shared Xo codebase:
- **Clipboard, Bidirectional Drag-and-Drop & OpenURL bridge:** Connects automatically to the host bridge at `10.0.2.2:5500` for event-driven bidirectional Mac ↔ Windows text and file copy/paste (`⌘C` ↔ `Ctrl+V`), bidirectional drag-and-drop (**Mac → Windows**, **Windows → Mac**, and **Windows VM → Windows VM** via native macOS `NSFilePromiseProvider` / `NSFilePromiseReceiver` with a live transfer progress HUD overlay), and opening URLs on macOS.
- **Mac Shared Folder:** When a shared folder is configured, Visor exposes it via both VirtIO-FS and an instant local WebDAV/HTTP bridge at `http://10.0.2.2:5501/` (accessible from Windows Explorer or mapped as a network drive).

---

## 9. VM Window Controls, Snapshots & Networking Policy

### Native VM Display Window Menu Bar

When a VM runs in GUI mode (`bin/visor-ui`), its native macOS menu bar provides:
- **Edit:** Copy, Paste, Select All (host ↔ guest).
- **VM:** Pause / Resume (`⌥⌘P`), Save Snapshot (`⌥⌘S`), Restore Snapshot (`⌥⌘R`), Save Screenshot (`⌥⇧⌘S`), Send Start Key / Ctrl+Alt+Del, **Shut Down Guest**, **Restart Guest**, **Force Power Off…**, **Force Restart…**. Attempting to close or quit a running VM window displays a warning that unsaved work or disk data loss could occur, letting you trigger a graceful shutdown, cancel, or force power off.
- **Devices:** Live-mount or eject ISOs independently in **Drive 1** (`D:`) and **Drive 2** (`E:`), with each drive's active ISO filename shown right in the menu (`Eject Drive 1: …`, `Eject Drive 2: …`, `Eject All CD-ROMs`). Ejecting unmounts the disc cleanly via SCSI MMC-3 Media Change Notification while leaving the empty CD-ROM drive tray intact in Windows. Click **Mount Visor Guest Tools (Drive 1)** to mount the OS-tailored `VISOR_TOOLS` installer CD (`Install-Visor-Tools.cmd` / `Update-Visor-Agent.cmd` / `Uninstall-Visor-Tools.cmd` on Windows, or `install-visor-tools.sh` / `uninstall-visor-tools.sh` + `visor-agent` on Linux).
- **View:** 16 live display resolution presets with aspect ratios (`1024×768 (4:3)` through `3840×2160 (16:9 4K UHD)`, including `14"`/`16"` MacBook Pro & Retina) with aspect-ratio-locked window resizing.

### Networking & Egress Filtering

Visor includes a pure-Xo virtual network stack that requires no root privileges or special macOS networking entitlements. Choose the mode per VM under **Sharing & Network → Network Mode** (or `--net`):

- **Shared Virtual LAN (`shared`, default for new VMs):** Connects all running `shared` VMs to a leaderless virtual L2 Ethernet switch on `10.0.2.0/24` (`~/Visor/.vswitch/`). Each VM automatically gets its own **unique MAC address** (`52:54:00:xx:yy:zz`), **unique IPv4 address** (`10.0.2.15`–`10.0.2.250`, kernel-locked to prevent collisions), and **unique IPv6 Link-Local address**, while retaining full outbound internet NAT (`10.0.2.2`), DNS (`10.0.2.3`), `visor-agent.exe` (`10.0.2.2:5500`), and Mac Shared Folder (`http://10.0.2.2:5501/`). VMs can communicate directly via ARP, ICMP (`ping`), TCP (SSH, RDP, HTTP, SMB), UDP, and LAN broadcasts. *(Note on Windows 11: Windows Defender Firewall blocks inbound `ping` on **Public** networks by default—switch the network profile to **Private** under Settings → Network & internet → Ethernet to allow inbound ICMP/SMB between Windows VMs.)*
- **Isolated NAT (`nat`):** Places the VM in its own private `10.0.2.15/24` NAT sandbox with outbound internet access but isolated from other VMs.
- **Host services only (`host-only`):** No internet and no DNS; the guest reaches the Mac shared folder, the agent bridge and `--host-forward` ports.
- **None / Airgapped (`none`):** Disables networking completely.
- **The Mac itself:** In every mode a guest cannot reach the Mac's own `127.0.0.1` services; use `--host-forward` for the ones it needs ([ADR 0032](knowledgebase/decisions/0032-guest-network-reach-and-control-port.md)).
- **Restricted egress:** Use `--net-allow github.com,*.alpinelinux.org` or `--net-deny example.com` (also editable under **Sharing & Network** in the Manager UI) to filter outbound internet traffic in `shared` or `nat` mode.

### Memory & Battery Efficiency

- **APFS Sparse Disks & CoW Clones:** Virtual disks allocate host blocks only as written; cloning a 64 GiB VM takes milliseconds and uses zero extra disk space.
- **VirtIO-Balloon:** Enabled by default (`balloon_auto: true`), reclaiming unused guest pages back to macOS via `madvise`. When the Mac runs low on memory, Linux guests also give up part of their file cache.
- **Idle Auto-Freeze:** Set `idle_freeze_ms` (e.g. `10000`) to automatically pause vCPUs when the VM window is hidden/occluded, dropping host CPU usage to ~0%.

---

## 10. Autonomous Control API (`--control-addr`)

Passing `--control-addr 127.0.0.1:PORT` (enabled automatically on an ephemeral port for `visor run` bundles) exposes a newline-delimited JSON TCP API on loopback for scripting and autonomous testing:

```json
{"cmd":"Stats"}
{"cmd":"Screenshot","path":"work/screen.png"}
{"cmd":"WaitScreen","since":812,"settle_ms":250,"timeout_ms":5000,"path":"work/after.jpg","crop":true,"min_area":100}
{"cmd":"TypeText","text":"hello\n","wait":true}
{"cmd":"Key","code":36,"down":true}
{"cmd":"MouseMove","x":16384,"y":16384}
{"cmd":"MouseClick","button":0,"x":640,"y":400,"units":"px"}
{"cmd":"WaitReady","timeout_ms":300000}
{"cmd":"GuestExec","program":"powershell.exe","args":["-NoProfile","-Command","Get-Date"],"cwd":"C:\\Users","env":["K=V"],"stdin":"","timeout_ms":60000}
{"cmd":"GuestPutFile","src":"/Users/me/in.zip","dest":"C:\\Users\\me\\in.zip"}
{"cmd":"GuestGetFile","src":"C:\\Users\\me\\out.log","dest":"/Users/me/out.log"}
{"cmd":"SerialSend","text":"root\n"}
{"cmd":"DropFile","path":"/Users/me/file.png"}
{"cmd":"Pause"}
{"cmd":"Resume"}
{"cmd":"SaveSnapshot","dir":"/path/to/snap1"}
{"cmd":"RestoreSnapshot","dir":"/path/to/snap1"}
{"cmd":"PowerButton"}
{"cmd":"Shutdown","grace_ms":120000}
{"cmd":"ForceOff"}
```

The commands are exactly the variants of `ControlCmd` in `vmm/control.xo`; anything else returns an `invalid json command` error, and a line that is not a JSON object ends the connection. `Shutdown` asks the guest to power off and cuts its power after 120 s, or later while a Windows guest still installs updates ([ADR 0039](knowledgebase/decisions/0039-windows-power-off-waits-for-updates.md)); with `grace_ms` it cuts the power then in any case. `ForceOff` cuts it at once ([ADR 0033](knowledgebase/decisions/0033-power-off-pause-and-snapshot-consistency.md)). `Key.code` is a macOS virtual keycode (36 = Return, 53 = Escape, 55 = Command/Windows). Mouse coordinates use normalized absolute tablet units `0..32767` by default; pass `"units":"px"` to give screenshot pixels instead (the reply echoes the `abs_x`/`abs_y` it sent). `TypeText` queues keystrokes and replies with `queued` and `untypable` (characters it cannot type, skipped); with `"wait":true` the reply comes only after the last key reached the guest (`"delivered":true`). It can still drop characters when long strings are sent back to back in a busy Windows guest; send one character per request with a short delay when exact input matters (passwords). The Win+R box keeps only about 260 characters, so use `GuestExec` for anything longer.

**Screen settle and watch (ADR 0027).** `Screenshot` writes JPEG (quality 85) when the path ends in `.jpg` or `.jpeg`, else PNG; JPEG is ~28 ms at 1440x900 against ~158 ms for PNG. `Stats` reports `display_seq` (GPU flushes so far), `screen_still_ms` and `user_idle_ms` (ms since the last input in the VM window, -1 = never). `WaitScreen` replies once the display changed after `since` (any change without it) and then stayed still `settle_ms` (default 250), or at `timeout_ms` (default 5000, at most 120000): `{changed, settled, waited_ms, display_seq, user_idle_ms, changed_rect?, image?}`. With `path` it writes the frame; with `crop` the rectangle is a pixel diff against the frame this VM last answered with (Windows flushes the whole screen every time, so flush rectangles cannot locate changes), the image is cropped to it, and changes under `min_area` pixels wait on. With `settle_area`, only a frame-to-frame change of at least that many pixels counts as the change and restarts the settle clock (a button's press animation, a blinking caret or the pointer do not), and the reply adds `change_ms`: with Windows animations off, a click on Start settles ~200 ms after the click instead of ~650 ms. Input typed or clicked in the VM window cancels keys an agent still has queued (pending `TypeText` waits reply `"interrupted":true`).

**Guest agent commands (ADR 0017).** `WaitReady` replies once the guest agent has answered and announced itself: `{"ready":true,"waited_ms":…,"agent_version":"2","agent_os":"windows","caps":["exec","file-put","file-get"]}`, or `{"ok":false,"error":"timed out: …"}`. An agent older than ADR 0017 answers with empty `caps` after a 2.5 s grace. `GuestExec` runs a program as the signed-in desktop user and replies `{exit_code, stdout, stderr, timed_out, truncated, duration_ms}` (each stream capped at 3 MiB; after `timeout_ms`, default 300000, 0 = no limit, the whole process tree is killed). `stdin` is text; for other bytes give `stdin_b64` (base64) instead. `stdout` and `stderr` are text too: bytes that are not valid UTF-8 come back as U+FFFD, so for binary output use `"stream":true`: the output then comes while the command runs, without a size limit, as JSON lines `{"kind":"stdout"|"stderr","data_b64":…}`, and the reply is the last line, with both streams empty ([ADR 0044](knowledgebase/decisions/0044-streamed-output-of-vm-exec.md)). An older agent sends no such lines and puts the output in the reply. With `"stdin_stream":true` the input follows on the same connection: each line `{"kind":"input","code":N}` asks for N lines `{"op":"stdin","data_b64":…,"eof":false}`, the last one with `"eof":true`, and the connection ends with the reply ([ADR 0045](knowledgebase/decisions/0045-piped-input-of-vm-exec.md)). `GuestPutFile` and `GuestGetFile` copy one file between an absolute Mac path and an absolute guest path. These three work only when the VM was started with `--allow-guest-exec` or has `"guest_exec": true` in `config.json`, and the agent was started with `--allow-exec` (the guest-tools installer does this). `Stats` reports `agent_connected`, `agent_ready`, `agent_version`, `agent_caps` and `guest_exec`.

An agent from before Visor 0.3.71 (no `AgentHello`) is refused `GuestExec` and file transfer, because it would ignore `cwd`, `env`, `stdin` and timeouts; `visor vm update-agent VM` replaces it from the Mac (Windows layouts `C:\ProgramData\Visor` and older `C:\Visor\start-agent.vbs` installs; Linux to `~/.local/share/visor/visor-agent`), starting the new agent with `--allow-exec`. `WaitReady` only answers after a fresh frame from the agent, so it never reports a killed agent as ready; `agent_pid` identifies the agent process and Stats' `agent_idle_ms` shows how long the agent has been silent.

The CLI wraps these: `visor vm update-agent VM`, `visor vm wait VM`, `visor vm exec VM [--shell] [--cwd DIR] [--env K=V] [--stdin-file F] [--timeout-ms N] [--json] -- PROGRAM ARGS` (passes output on while the program runs, or with `--json` prints one reply at the end; exits with the guest's code, 124 on timeout, 127 when the program cannot start; piped or redirected input goes to the program, use `</dev/null` in loops and scripts to prevent that; the program is stopped after 5 minutes unless `--timeout-ms` says otherwise, 0 = no limit), `visor vm put VM MAC_PATH GUEST_PATH`, `visor vm get VM GUEST_PATH MAC_PATH`, and `visor vm ctl VM 'JSON'`. `SaveSnapshot` freezes the guest, captures RAM, vCPUs, GIC, every device and CoW clones of the disk and the data disk into `dir`, and resumes it; it fails with a reason (and the VM keeps running) for VMs using 3D GPU acceleration, virtio-fs or virtio-snd. `RestoreSnapshot` restarts the VM in the same window from `dir`, including its disks; the reply arrives before the restart. A data disk outlives its VMs, so the one a restore replaces stays beside it as `PATH.before-restore-<seconds since 1970>`; delete those yourself. A VM with a data disk takes only snapshots that have one, and the other way round. See [ADR 0014](knowledgebase/decisions/0014-device-state-snapshots.md) and [ADR 0035](knowledgebase/decisions/0035-data-disks-in-snapshots.md).

---

## 11. Linux ARM64 Agent Sandboxes (`visor sandbox`)

**`visor` on your PATH:** run `visor install-cli` once (from `Visor.app/Contents/MacOS/visor` or `./bin/visor`). It links `visor` into `/usr/local/bin` if writable, else `~/.local/bin`, and prints the `export PATH=...` line if that folder is not on your PATH. Use `--dir DIR` to pick the folder.

`visor sandbox` runs AI coding agents, untrusted builds, or throwaway scripts inside hardware-isolated ARM64 Linux microVMs (`Hypervisor.framework`) so your macOS home directory, `~/.ssh`, Keychain, and other projects are never visible to the guest.

### Security Defaults

- **Airgapped by default (`--net none`):** No network interface is attached unless you pass `--host-forward` (enables `host-only` mode: blocks all DNS and external internet traffic while allowing only the listed `10.0.2.2:<guest_port>` forwards), `--net-allow <domains>` (enables filtered NAT strictly for the listed hosts/wildcards), or `--net nat`. Private networks (your LAN, a VPN) stay closed unless you add `--net-lan` or name the address in `--net-allow`; the Mac's own loopback is always closed. Host desktop bridges (`10.0.2.2:5500` clipboard/OpenURL and `10.0.2.2:5501` WebDAV) are disabled inside sandboxes.
- **Scoped workspace (`/workspace`):** Mounts only `--dir` (default: current directory) via VirtIO-FS. Use `--ro` for read-only access, `--copy` for an instant APFS CoW disposable copy that never touches your host folder, or `--no-dir` to mount nothing.
- **Images (`~/Visor/sandboxes/images/`):** Supports `debian` (default — Debian 12 glibc ARM64, `~0.73 s` mean cached cold boot, for full compatibility with Node, Python wheels, Go, Rust, and CLI agents), `alpine` (Alpine 3.25 musl, `~0.48 s` mean cached cold boot, `~1.6 s` mean full ISO login), or any custom ARM64 Linux ext4 disk image (`--image /path/to/rootfs.raw`) and/or `--kernel`/`--initrd`. See [knowledgebase/infrastructure/sandbox-benchmarks.md](knowledgebase/infrastructure/sandbox-benchmarks.md) for the test machine, exact commands, and per-run timings.
- **Interactive PTY & Secret Forwarding:** Pass `--tty` (`-t`, `-it`) on `exec` or ephemeral runs (automatic for `sandbox shell` and zero-command `visor sandbox`) to allocate a real Linux `/dev/pts/*` PTY with macOS raw mode and live `SIGWINCH` window resizing. Pass `--env VAR_NAME` (without `=VAL`) to forward a host environment variable into the guest over the sandbox RPC without persisting it to disk. See [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md) for end-to-end Claude Code and local-model agent recipes.

### Ephemeral One-Shot & Interactive Modes

```sh
# Run a command in a throwaway airgapped Debian sandbox (propagates exact exit code)
./bin/visor sandbox --dir ./my-repo -- /bin/bash -c "ls -la /workspace"

# Run on a disposable APFS CoW copy of ./my-repo (host repo stays untouched)
./bin/visor sandbox --dir ./my-repo --copy -- /bin/bash -c "rm -rf /workspace/*"

# Allow only specific domains through Visor's pure-Xo egress firewall
./bin/visor sandbox --image alpine --dir ./my-repo --net-allow github.com,dl-cdn.alpinelinux.org -- /bin/sh -c "apk add git && git status"

# Forward a single host loopback service in airgapped host-only mode (no internet egress)
./bin/visor sandbox --dir ./my-repo --host-forward 5700:127.0.0.1:5700 -- /bin/bash -c "curl -s http://10.0.2.2:5700/health"

# Open a raw PTY interactive shell in a throwaway sandbox (cleans up on exit)
./bin/visor sandbox --dir ./my-repo
```

### Bringing `--copy` Work Back (`diff` / `apply`)

A `--copy` sandbox works on a clone, so its changes stay out of your folder until you bring them back ([ADR 0019](knowledgebase/decisions/0019-sandbox-diff-and-apply.md)):

```sh
./bin/visor sandbox start dev --image debian --dir ./my-repo --copy
./bin/visor sandbox exec dev -- make fix-everything
./bin/visor sandbox diff dev --stat          # A/M/D per path; drop --stat for a unified diff
./bin/visor sandbox apply dev --dry-run      # what would be written, and any conflicts
./bin/visor sandbox apply dev                # write it; refuses (writing nothing) if you edited the same files
./bin/visor sandbox apply dev --branch       # git repos: fetch the sandbox's commits into sandbox/dev instead
```

`apply` writes a file only if your copy is still what the sandbox started from (or already matches). Symbolic links the agent created are held back unless you pass `--allow-symlinks`. `.git` is never copied in file mode, in any spelling; use `--branch` for commits. An error leaves your folder as it was. A restarted sandbox keeps its saved settings: `sandbox start NAME` with different flags is refused until you `sandbox rm NAME`.

### Keeping API Keys Out of the Sandbox (`--credential-proxy`)

```sh
export ANTHROPIC_API_KEY=sk-ant-...        # on the Mac only
./bin/visor sandbox start agent --image debian --dir ./my-repo --copy --credential-proxy anthropic
./bin/visor sandbox exec agent --tty -- claude   # sees ANTHROPIC_BASE_URL=http://10.0.2.2:7701 and a placeholder key
./bin/visor mcp --image debian --dir ./my-repo --credential-proxy openai
./bin/visor sandbox start tools --credential-proxy 'gh=https://api.github.com,Authorization=Bearer $GITHUB_TOKEN'   # $VISOR_PROXY_GH
```

The proxy runs on the Mac, swaps the placeholder for the real key on each request and streams responses ([ADR 0025](knowledgebase/decisions/0025-credential-proxy.md)). The sandbox can use the key through it but cannot read it. Upstreams must be `https://` (or `http://localhost` for a local model server). The variable must be set whenever the sandbox starts.

### Running as a Non-Root User (`--user agent`)

```sh
./bin/visor sandbox start dev --image debian --dir ./my-repo --copy --user agent
./bin/visor sandbox exec dev -- id                    # uid=1000(agent)
./bin/visor sandbox exec dev --user root -- apt-get install -y ripgrep
```

Every image has a built-in user `agent` (uid 1000, home `/home/agent`). With `--user agent`, commands, shells and MCP tools run as that user, `/workspace` files show as owned by it (so `chmod` and git work), and system folders are read-only to it. `--user root` on `exec`/`shell` overrides it for one call. See [ADR 0026](knowledgebase/decisions/0026-sandbox-user-worktree-and-installers.md).

### Parallel Agents on One Repository (`--worktree`)

```sh
./bin/visor sandbox start feat-a --image debian --dir ./my-repo --worktree
./bin/visor sandbox start feat-b --image debian --dir ./my-repo --worktree
# ...agents commit inside each sandbox...
./bin/visor sandbox apply feat-a --branch    # fetched into branch sandbox/feat-a of ./my-repo
```

`--worktree` is `--copy` with its own branch `sandbox/NAME` checked out in the copy, so sandboxes never share files or a branch, and git works inside the guest. Your checkout and current branch are not touched; `apply --branch` brings each sandbox's commits back for you to review and merge. The image needs git (`--image` a saved image with it, or install it with `--net-allow`).

### Reaching Sandbox Ports from the Mac (`--publish`)

```sh
./bin/visor sandbox start web --image debian --dir ./site -p 5173:5173 -p 8080:8000
./bin/visor sandbox exec web -- sh -c "cd /workspace && npm run dev"   # then open http://localhost:5173
```

`-p HOST_PORT:GUEST_PORT` listens on the Mac's `127.0.0.1` (give `0.0.0.0:HOST_PORT:GUEST_PORT` to expose it to your network) and reaches the sandbox's port whether the server listens on `0.0.0.0` or only on the sandbox's `localhost` ([ADR 0024](knowledgebase/decisions/0024-sandbox-publish-inbound-ports.md)). Publishing does not give the sandbox internet access; add `--net` or `--net-allow` for that.

### Network Request Log (`net-log`)

Every DNS lookup, outbound TCP connection and new UDP flow is logged with its verdict, and refused ones name the rule ([ADR 0022](knowledgebase/decisions/0022-network-request-log.md)):

```sh
./bin/visor sandbox net-log dev            # last 200 lines; -n 0 for all, --json for JSON lines
./bin/visor sandbox net-log dev --denied   # what to add to --net-allow
./bin/visor sandbox net-log dev -f         # follow
```

```
03:38:50Z  allowed  tcp  example.com (104.20.23.154):80
03:38:50Z  denied   dns  pypi.org  (not in --net-allow)
03:38:55Z  denied   tcp  1.1.1.1:80  (not resolved from a --net-allow name)
```

Only names, addresses, ports and verdicts are recorded, never contents. MCP clients get the same list from the `sandbox_net_log` tool.

### Saved Images (`snapshot` / `--image NAME`)

Set a sandbox up once and start fresh ones from it ([ADR 0021](knowledgebase/decisions/0021-saved-sandbox-images.md)):

```sh
./bin/visor sandbox start setup --image debian --no-dir --net nat
./bin/visor sandbox exec setup -- sh -c "apt-get update && apt-get install -y python3-pip nodejs"
./bin/visor sandbox snapshot setup --as py-node      # instant APFS clone; works while it runs
./bin/visor sandbox start task1 --image py-node --dir ./my-repo --copy
./bin/visor mcp --image py-node --dir ./my-repo --copy
./bin/visor sandbox images                           # built-in and saved images
./bin/visor sandbox images rm py-node
```

Only the sandbox's disk is saved, never `/workspace`. Anything typed into the sandbox (tokens, shell history) is saved too, so remove it before taking the snapshot. Alpine sandboxes run from RAM and cannot be saved.

Or build one in a single step. Each `--run` runs as root in order in a throwaway sandbox with no folder shared; the first failure saves nothing:

```sh
./bin/visor sandbox images build dev --from debian --net-allow deb.debian.org \
  --run 'apt-get update' --run 'apt-get install -y git ripgrep python3-pip'
./bin/visor sandbox images build dev --from debian --run-file ./setup.sh   # a script, run with sh -c
./bin/visor sandbox images build dev --replace                           # rebuild from its saved recipe
```

The steps, the base image, `--disk-gb`, and the network flags are saved in the image's `image.json`, so `--replace` alone rebuilds it (for fresh packages). `--env`, `--root`, `--credential-proxy`, and `--data-disk` are never saved.

### Sparse Root Disk Sizing (`--disk-gb`) & Persistent Data Disk (`--data-disk`)

The cached Debian base image starts at ~3 GiB, which is too small for large toolchains such as `/opt/llvm` (~12 GiB) or build caches. Visor supports APFS-sparse rootfs sizing and an independent persistent VirtIO-BLK data disk ([ADR 0028](knowledgebase/decisions/0028-sandbox-disk-sizing-and-persistent-data-disk.md)):

```sh
# Grow the sandbox rootfs sparsely to 250 GiB (APFS allocates blocks only as written)
./bin/visor sandbox start build --image debian --no-dir --disk-gb 250

# Attach a persistent sparse 250 GiB VirtIO-BLK data disk at /work (auto-created and ext4-formatted if empty)
./bin/visor sandbox start build --image debian --no-dir --disk-gb 250 --data-disk ~/Visor/work.raw:/work

# Or use a custom size when creating/growing the data disk (default mount is /work if :MOUNT is omitted)
./bin/visor sandbox start build --no-dir --data-disk ~/Visor/work.raw --data-disk-gb 100

# Build a larger saved image directly (keeps --disk-gb in the saved recipe)
./bin/visor sandbox images build llvm-dev --from debian --disk-gb 250 --net-allow deb.debian.org \
  --run 'apt-get update && apt-get install -y build-essential cmake ninja-build'
```

- **Host-side GPT + online ext4 growth:** `--disk-gb N` extends `rootfs.raw` with `ftruncate` (zero extra APFS blocks), expands the GPT last partition and relocates the backup GPT header in pure Xo on the host, and runs online `resize2fs` during guest boot.
- **Persistent `/work` across rebuilds:** `--data-disk PATH[:MOUNT]` attaches a second multi-queue VirtIO-BLK device at PCI `00:0e.0`. If `PATH` does not exist, Visor creates a 250 GiB (or `--data-disk-gb N`) sparse file and the guest auto-formats it with `mkfs.ext4 -E lazy_itable_init=1,lazy_journal_init=1,nodiscard` (~8 MiB physical APFS usage for a 250 GiB disk). Existing ext4 images mount directly without reformatting and survive `sandbox rm` and image rebuilds.
- **Automatic disk & RAM reclamation:** Both `/` and `/work` mount with `-o rw,discard` over `VIRTIO_BLK_F_DISCARD` backed by APFS `F_PUNCHHOLE` ([ADR 0030](knowledgebase/decisions/0030-virtio-blk-discard-apfs-punchhole.md)), so deleting files inside the sandbox (`rm` or `fstrim`) automatically shrinks the host `.raw` file on APFS. Freed guest RAM is simultaneously returned to macOS when idle via `VIRTIO_BALLOON_F_FREE_PAGE_REPORTING` ([ADR 0029](knowledgebase/decisions/0029-virtio-balloon-free-page-reporting.md)).
- **Persisted in `config.json`:** `disk_gb`, `data_disk_path`, `data_disk_mount`, and `data_disk_gb` are saved in the sandbox's `config.json`.

### Headless Windows 11 ARM64 Sandboxes (`--image "<Bundle>"`)

You can run headless Windows 11 ARM64 sandboxes using the same `visor sandbox` CLI by passing any installed Windows 11 `.visorvm` bundle (by name in `~/Visor/` or by path) with `visor-agent.exe --allow-exec` installed ([ADR 0031](knowledgebase/decisions/0031-windows-11-headless-sandboxes.md)):

```sh
# Start a persistent headless Windows 11 sandbox (instant APFS CoW clone, airgapped from internet)
./bin/visor sandbox start win-dev --image "Windows 11 ARM64" --no-dir

# Open an interactive Windows terminal (cmd.exe or PowerShell over Windows ConPTY)
./bin/visor sandbox shell win-dev
./bin/visor sandbox shell win-dev -- powershell.exe

# Or run non-interactive commands directly from your macOS terminal
./bin/visor sandbox exec win-dev -- cmd.exe /c "ver && whoami"
./bin/visor sandbox exec win-dev -- powershell.exe -NoProfile -Command "Get-Date"

# Or run a throwaway one-shot interactive shell or command (clones, runs, powers off, deletes clone)
./bin/visor sandbox --image "Windows 11 ARM64" --no-dir
./bin/visor sandbox --image "Windows 11 ARM64" --no-dir -- cmd.exe /c "echo hello from windows"

# Optional: resume from a saved warm VM snapshot for ~1-2s startup
./bin/visor sandbox start win-fast --image "Windows 11 ARM64" --snapshot ~/Visor/win-ready.snap --no-dir
```

- **APFS CoW clone:** `disk.img` and `vars.fd` are cloned with `clonefile(2)` (instant, zero extra disk until written); the source `.visorvm` template is never modified.
- **Airgapped by default:** Blocks all DNS and outbound internet (`host-only` NAT, allowing only the guest-local `10.0.2.2:5500` agent compat channel when `viosocklib.dll` isn't registered); pass `--net-allow` or `--net nat` to enable outbound access.
- **Warm snapshots:** Place a snapshot at `<template>.visorvm/sandbox-ready.snap` (or pass `--snapshot PATH`) to skip cold Windows boot. With `--data-disk`, `--snapshot` is refused and `sandbox-ready.snap` is not used, because every start would set the data disk back.

### Persistent Named Sandboxes (~15 ms `exec` & Interactive PTY)

```sh
# Start a persistent sandbox with an LLM allowlist and a scoped host messaging bridge
./bin/visor sandbox start dev --image debian --dir ./my-repo --net-allow api.anthropic.com --host-forward 5700:127.0.0.1:5700

# Run fast commands repeatedly (~10 ms round-trip over a dedicated virtio-console port)
./bin/visor sandbox exec dev -- /bin/bash -c "uname -a && ls /workspace"
./bin/visor sandbox exec dev --cwd /workspace --env CI=1 -- make test

# Pipe data in and out, also binary. In a shell loop add < /dev/null, or the command may read the loop's input
tar cf - src | ./bin/visor sandbox exec dev -- tar xf - -C /tmp
# The same works with a Windows sandbox
./bin/visor sandbox exec win-dev -- sort.exe < names.txt

# Run an interactive full-screen TUI inside the persistent sandbox (raw PTY + SIGWINCH)
./bin/visor sandbox exec dev --tty --env ANTHROPIC_API_KEY -- claude

# Open a full interactive PTY shell, list, stop, and remove
./bin/visor sandbox shell dev
./bin/visor sandbox list            # --all adds MCP-session and one-shot sandboxes (.mcp-*, .ephemeral-*)
./bin/visor sandbox stop dev
./bin/visor sandbox rm dev

# Inspect or pre-download cached base images
./bin/visor sandbox images
./bin/visor sandbox pull debian
./bin/visor sandbox pull alpine
```

### Built-In MCP Server (`visor mcp`)

`visor mcp` starts a pure-Xo stdio JSON-RPC 2.0 Model Context Protocol server whose workspace, network allowlist, and host-forward policies are pinned by host CLI flags (so tool callers can never widen permissions):

```sh
# Session-persistent MCP sandbox (auto-starts on first sandbox_exec, removed when the server exits)
./bin/visor mcp --image debian --dir ./my-repo --copy --net-allow github.com,registry.npmjs.org

# Disk-persistent across restarts (`--name dev` keeps rootfs.raw; add `--keep-alive` to stay running)
./bin/visor mcp --name dev --keep-alive --image debian --dir ./my-repo --net-allow github.com,registry.npmjs.org

# Also expose multi-sandbox lifecycle tools and GUI VM automation (vm_screenshot, vm_watch, input, snapshots)
./bin/visor mcp --image debian --dir ./my-repo --copy --allow-multi --enable-vm-tools
```

**Lifetime ([ADR 0018](knowledgebase/decisions/0018-sandbox-owner-lease-and-idle-timeout.md)):** sandboxes started by `visor mcp` power off when the server exits, even if the client kills it; the per-session default sandbox is deleted then, named ones keep their disk. A sandbox with no tool call for `--idle-timeout` (default `30m`, `0` = never) powers off and boots again, disk kept, on the next call; on `--image alpine` the root filesystem is in RAM, so packages installed there do not survive that. `--keep-alive` turns both off. One-shot `visor sandbox -- cmd` sandboxes are leased the same way, and any background sandbox stops cleanly on SIGINT/SIGTERM. The reason a sandbox stopped is in `~/Visor/sandboxes/instances/<name>/stop-reason`.

**One-step client setup:** `visor mcp install` (run in your repository) writes `.mcp.json` for Claude Code and denies its Bash tool in `.claude/settings.json`, so commands go through the sandbox. Flags after `--` go to `visor mcp`:

```sh
visor mcp install -- --image debian --copy --user agent --credential-proxy anthropic
visor mcp install --client claude-desktop -- --image debian --copy   # adds --dir $PWD
visor mcp install --client cursor --dry-run                          # print, write nothing
```

Existing config files are merged (other servers and settings kept) and backed up as `FILE.bak`.

See [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md) for **when to use `visor mcp` vs. the `visor sandbox` CLI**, full Claude Code (`--disallowedTools Bash`) / Claude Desktop / Cursor / Antigravity configs, and the complete 30-tool reference.

---

## 12. Testing, Packaging & Signed Releases

Run the complete test suite (unit tests across all packages, `darwin/arm64` + `windows/arm64` builds, EL1/SMP/snapshot/NAT probes, 64 GiB sparse + APFS CoW disk test, `.visorvm` CLI lifecycle, `dtc` FDT validation, and 4-vCPU EDK2 UEFI end-to-end boot):

```sh
./scripts/test.sh
```

### Packaging `Visor.app` & Signed Releases

Build a self-contained, relocatable `build/Visor.app` bundle (with `@executable_path/../Frameworks/libvisor*.dylib` and `com.apple.security.hypervisor`):

```sh
./scripts/build.sh
./scripts/package-app.sh --version 0.1.0
```

Sign, **Apple-notarize**, staple, and publish a release on the first upload (always pass `--sign --notarize --publish` so downloaded `Visor.app` zips pass macOS Gatekeeper on Sequoia, Tahoe, and Golden Gate without warnings):

```sh
XO_SIGN_IDENTITY="Developer ID Application: NAME (TEAMID)" \
XO_NOTARY_PROFILE="xo-notary" \
  ./scripts/release.sh v0.3.2 --sign --notarize --publish
```

Tagging `v*` on GitHub also triggers `.github/workflows/release.yml`, which automatically signs and notarizes when `XO_SIGN_IDENTITY`, `APPLE_CERT_P12_BASE64`, `APPLE_CERT_PASSWORD`, `APPLE_API_KEY_P8_BASE64`, `APPLE_API_KEY_ID`, and `APPLE_API_ISSUER` are set as repository/org secrets (and skips overwriting any release already published locally). See [knowledgebase/infrastructure/releases-and-signing.md](knowledgebase/infrastructure/releases-and-signing.md) for the complete pre-release checklist, signing order, and verification steps.
