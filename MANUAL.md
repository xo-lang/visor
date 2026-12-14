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
| `visor vm stop <NAME\|BUNDLE> [--dir DIR]` | Gracefully shut down a running VM bundle. |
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
- `--cdrom PATH`: Override or attach an ISO for this run.
- `--timeout-ms N`: Stop automatically after `N` ms (useful for CI/scripts).
- `--control-addr HOST:PORT`: Bind the JSON control server to an explicit address (defaults to ephemeral `127.0.0.1:0`).
- `--prompt TEXT` / `--send TEXT`: Auto-type `TEXT` to the serial console once `TEXT` in `--prompt` appears.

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
| **--net shared\|nat\|none** | Shared Virtual LAN (`shared`, VM-to-VM + internet), isolated NAT (`nat`), or airgapped (`none`). |
| `--net-allow HOSTS` | Comma-separated egress allowlist (e.g. `github.com,*.ubuntu.com`). |
| `--net-deny HOSTS` | Comma-separated egress denylist. |
| `--idle-freeze-ms N` | Auto-pause hidden/idle VM after `N` ms. |
| `--no-balloon-auto` / `--balloon-target-mb N` | Tune VirtIO-Balloon memory reclamation. |
| `--save-snapshot DIR` / `--restore-snapshot DIR` | Save or restore a sparse VM memory + device snapshot. |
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
| **2. Virtual Hard Drive** (`disk.img`) | **Required** | **Must exist on disk before booting.** When you click **Create VM** (or **Save VM**) in the Manager UI, Visor automatically creates a `32` GiB APFS sparse `disk.img` inside `~/Visor/<VM>.visorvm/` if it does not exist yet. Click **`Create Sparse…`** for a custom size. |
| **3. ARM64 Linux Installer ISO** (**CD-ROM ISO**) | **Required for install** | Download an official `aarch64` / `arm64` ISO: [Ubuntu ARM64](https://ubuntu.com/download/server/arm), [Debian ARM64](https://www.debian.org/distrib/), [Fedora ARM64](https://fedoraproject.org/server/download), or [Alpine Linux Virtual ARM64](https://alpinelinux.org/downloads/). Clear this field after installation. |

#### Step-by-Step in the Manager UI

1. Open `Visor.app` and click **`+ New VM ▾` → `Linux ARM64 (UEFI)`**.
2. On the **General** tab, set **vCPUs** (`4`), **Memory** (`2 GiB` or `4 GiB`), and **Display Size**.
3. Switch to the **Boot & Storage** tab:
   - **UEFI Firmware:** If blank, click **`Download…`**. Visor downloads and extracts `~/Visor/AAVMF_CODE.fd` automatically and fills in the field.
   - **Primary Disk:** Leave as `disk.img` (Visor creates a `32` GiB sparse disk when you save), or click **`Create Sparse…`** for a custom size.
   - **CD-ROM ISO:** Click **Browse…** and select your downloaded ARM64 Linux `.iso`.
4. Click **Create VM**, then click **Start VM** and walk through the Linux installer.
5. After installation finishes, clear **CD-ROM ISO** on **Boot & Storage** and click **Save VM** so future boots launch directly from `disk.img`.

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

Use **Linux (Direct Kernel)** to skip UEFI completely and boot an ARM64 Linux kernel directly in ~2 seconds. Visor natively unpacks raw ARM64 `Image`, `Image.gz`, and Linux EFI `zboot` (`vmlinuz` / `vmlinuz-virt` shipped by Alpine, Ubuntu, Debian, and Fedora).

#### Required Before First Boot

| Item | Required? | How to Get / Create It |
| --- | --- | --- |
| **1. ARM64 Linux Kernel** (`vmlinuz-virt`, `Image`, or `Image.gz`) | **Required** | Download **VIRTUAL → `aarch64`** (`alpine-virt-…-aarch64.iso`) from [alpinelinux.org/downloads](https://alpinelinux.org/downloads/), double-click the `.iso` in macOS Finder to open it, and copy **`boot/vmlinuz-virt`** out to a local folder. *(Do **not** use the NETBOOT `initramfs-virt` for ISO boots—its initramfs omits CD-ROM drivers. Also supports Debian/Ubuntu kernels or a custom `arch/arm64/boot/Image`.)* |
| **2. Initrd / Initramfs** (`initramfs-virt`, `initrd.gz`) | **Recommended** | Copy **`boot/initramfs-virt`** from the same `alpine-virt-…-aarch64.iso` `boot/` folder (or the matching `initrd.gz` for your distro) so Linux can mount the ISO or root disk at boot. |
| **3. Kernel Cmdline** | Pre-filled | Pre-filled automatically with `modules=loop,squashfs,sd-mod,usb-storage console=ttyAMA0 console=tty0 earlycon=pl011,0x09000000` (loads Alpine's CD-ROM/squashfs modules and works for both graphical GUI window and serial console; non-Alpine kernels safely ignore `modules=`). Add `root=/dev/vda1` if booting directly from an installed root filesystem on `disk.img`. |
| **4. CD-ROM ISO or Primary Disk** | Optional | Attach the same **`alpine-virt-…-aarch64.iso`** under **CD-ROM ISO** so Alpine loads its full live modules and drops straight to `localhost login: root`. Optionally create a persistent **Primary Disk** (`disk.img`) via **`Create Sparse…`**. *(If you prefer zero file copying, use **Linux (UEFI)** above with the `.iso` directly.)* |

#### Step-by-Step in the Manager UI

1. Open `Visor.app` and click **`+ New VM ▾` → `Linux ARM64 (Direct Kernel)`**.
2. On the **General** tab, set **vCPUs** (`4`), **Memory** (`2 GiB`), and **Display Size**. Keep **Open native macOS GUI window** and **VirtIO-GPU 2D display** checked for a graphical console (or uncheck them for headless CLI use).
3. Switch to the **Boot & Storage** tab (the **Direct Linux Kernel Boot** fields appear automatically):
   - **Linux Kernel:** Click **Browse…** and select your ARM64 kernel (`vmlinuz-virt`, `Image`, or `Image.gz`).
   - **Initrd:** Click **Browse…** and select the matching `initramfs` / `initrd.gz` (optional if your kernel boots directly from `disk.img`).
   - **Kernel Cmdline:** Keep the pre-filled `modules=loop,squashfs,sd-mod,usb-storage console=ttyAMA0 console=tty0 earlycon=pl011,0x09000000` (or customize for your root disk, e.g. `root=/dev/vda1`).
   - **Primary Disk / CD-ROM ISO:** Click **Browse…** to attach an ISO (such as `alpine-virt-aarch64.iso`) or **`Create Sparse…`** if you want persistent disk storage.
4. Click **Create VM**, then click **Start VM**.

#### CLI Equivalent

```sh
# Headless direct boot (~2 seconds to login prompt)
./bin/visor linux \
  --cpus 4 --ram-mb 1024 --no-gpu \
  --kernel path/to/vmlinuz-virt \
  --initrd path/to/initramfs-virt \
  --cdrom path/to/alpine-virt-aarch64.iso \
  --cmdline "modules=loop,squashfs,sd-mod,usb-storage console=ttyAMA0 earlycon=pl011,0x09000000"
```

For a graphical Linux desktop from the CLI, omit `--no-gpu`, pass `--gui`, and include both consoles in `--cmdline` (`"console=ttyAMA0 console=tty0"`).

### Mounting a Shared Host Folder in Linux

When `--share ~/Projects:visor` is configured, mount it inside Linux with:

```sh
sudo mkdir -p /mnt/host
sudo mount -t virtiofs visor /mnt/host
```

---

## 8. Windows 11 ARM64 & Host ↔ Guest Integration

### Required Before First Boot

To boot and install Windows 11 ARM64, four things must be in place on the **Boot & Storage** tab:

| Item | Required? | How to Get / Create It |
| --- | --- | --- |
| **1. Secure Boot UEFI Firmware** (`AAVMF_CODE.ms.fd` + `AAVMF_VARS.ms.fd`) | **Required** | Click **`Download…`** next to **UEFI Firmware** in the Manager UI (or run `./bin/visor firmware pull`). Automatically downloads and extracts Debian's official [`qemu-efi-aarch64`](https://packages.debian.org/stable/qemu-efi-aarch64) firmware into `~/Visor/` — no manual `.deb` extraction needed. |
| **2. Virtual Hard Drive** (`disk.img`) | **Required** | **Must exist on disk before booting.** When you click **Create VM** (or **Save VM**) in the Manager UI, Visor automatically creates a `64` GiB APFS sparse `disk.img` inside `~/Visor/<VM>.visorvm/` if it does not exist yet (uses ~0 bytes on macOS until Windows writes to it). To pick a custom size (e.g. `128` GiB), click **`Create Sparse…`** next to **Primary Disk**. On the CLI, pass `--disk-gb 64` (or run `./bin/visor create-disk ... 64`). |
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
   - Clear **CD-ROM ISO** (and optionally **VirtIO Driver ISO**) on **Boot & Storage** and click **Save VM** so future boots start directly from `disk.img`.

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
- **Clipboard, Drag-and-Drop & OpenURL bridge:** Connects automatically to the host bridge at `10.0.2.2:5500` for event-driven bidirectional Mac ↔ Windows text and file copy/paste (`⌘C` ↔ `Ctrl+V`), Mac → Windows file drag-and-drop onto the VM window (saves to Windows Desktop + copies to Windows clipboard), and opening URLs on macOS.
- **Mac Shared Folder:** When a shared folder is configured, Visor exposes it via both VirtIO-FS and an instant local WebDAV/HTTP bridge at `http://10.0.2.2:5501/` (accessible from Windows Explorer or mapped as a network drive).

---

## 9. VM Window Controls, Snapshots & Networking Policy

### Native VM Display Window Menu Bar

When a VM runs in GUI mode (`bin/visor-ui`), its native macOS menu bar provides:
- **Edit:** Copy, Paste, Select All (host ↔ guest).
- **VM:** Pause / Resume (`⌥⌘P`), Save Snapshot (`⌥⌘S`), Restore Snapshot (`⌥⌘R`), Save Screenshot (`⌥⇧⌘S`), Send Start Key / Ctrl+Alt+Del, **Shut Down Guest**, **Restart Guest**, **Force Power Off…**, **Force Restart…**. Attempting to close or quit a running VM window displays a warning that unsaved work or disk data loss could occur, letting you trigger a graceful shutdown, cancel, or force power off.
- **Devices:** Live-mount or eject ISOs independently in **Drive 1** (`D:`) and **Drive 2** (`E:`), with each drive's active ISO filename shown right in the menu (`Eject Drive 1: …`, `Eject Drive 2: …`, `Eject All CD-ROMs`). Ejecting unmounts the disc cleanly via SCSI MMC-3 Media Change Notification while leaving the empty CD-ROM drive tray intact in Windows. Click **Mount Visor Guest Tools (Drive 1)** to mount the `VISOR_TOOLS` installer CD (`Install-Visor-Tools.cmd`, `Update-Visor-Agent.cmd`, and `Uninstall-Visor-Tools.cmd`).
- **View:** 16 live display resolution presets with aspect ratios (`1024×768 (4:3)` through `3840×2160 (16:9 4K UHD)`, including `14"`/`16"` MacBook Pro & Retina) with aspect-ratio-locked window resizing.

### Networking & Egress Filtering

Visor includes a pure-Xo virtual network stack that requires no root privileges or special macOS networking entitlements. Choose the mode per VM under **Sharing & Network → Network Mode** (or `--net`):

- **Shared Virtual LAN (`shared`, default for new VMs):** Connects all running `shared` VMs to a leaderless virtual L2 Ethernet switch on `10.0.2.0/24` (`~/Visor/.vswitch/`). Each VM automatically gets its own **unique MAC address** (`52:54:00:xx:yy:zz`), **unique IPv4 address** (`10.0.2.15`–`10.0.2.250`, kernel-locked to prevent collisions), and **unique IPv6 Link-Local address**, while retaining full outbound internet NAT (`10.0.2.2`), DNS (`10.0.2.3`), `visor-agent.exe` (`10.0.2.2:5500`), and Mac Shared Folder (`http://10.0.2.2:5501/`). VMs can communicate directly via ARP, ICMP (`ping`), TCP (SSH, RDP, HTTP, SMB), UDP, and LAN broadcasts. *(Note on Windows 11: Windows Defender Firewall blocks inbound `ping` on **Public** networks by default—switch the network profile to **Private** under Settings → Network & internet → Ethernet to allow inbound ICMP/SMB between Windows VMs.)*
- **Isolated NAT (`nat`):** Places the VM in its own private `10.0.2.15/24` NAT sandbox with outbound internet access but isolated from other VMs.
- **None / Airgapped (`none`):** Disables networking completely.
- **Restricted egress:** Use `--net-allow github.com,*.alpinelinux.org` or `--net-deny example.com` (also editable under **Sharing & Network** in the Manager UI) to filter outbound internet traffic in `shared` or `nat` mode.

### Memory & Battery Efficiency

- **APFS Sparse Disks & CoW Clones:** Virtual disks allocate host blocks only as written; cloning a 64 GiB VM takes milliseconds and uses zero extra disk space.
- **VirtIO-Balloon:** Enabled by default (`balloon_auto: true`), reclaiming unused guest pages back to macOS via `madvise`.
- **Idle Auto-Freeze:** Set `idle_freeze_ms` (e.g. `10000`) to automatically pause vCPUs when the VM window is hidden/occluded, dropping host CPU usage to ~0%.

---

## 10. Autonomous Control API (`--control-addr`)

Passing `--control-addr 127.0.0.1:PORT` (enabled automatically on an ephemeral port for `visor run` bundles) exposes a newline-delimited JSON TCP API on loopback for scripting and autonomous testing:

```json
{"cmd":"Status"}
{"cmd":"Screenshot","path":"work/screen.png"}
{"cmd":"TypeText","text":"hello\n"}
{"cmd":"KeyEvent","keycode":36,"down":true}
{"cmd":"MouseMove","x":16384,"y":16384}
{"cmd":"MouseClick","button":0,"x":16384,"y":16384}
{"cmd":"Pause"}
{"cmd":"Resume"}
{"cmd":"SaveSnapshot","dir":"work/snap1"}
{"cmd":"RestoreSnapshot","dir":"work/snap1"}
{"cmd":"Shutdown"}
```

Mouse coordinates use normalized absolute tablet units `0..32767`.

---

## 11. Linux ARM64 Agent Sandboxes (`visor sandbox`)

`visor sandbox` runs AI coding agents, untrusted builds, or throwaway scripts inside hardware-isolated ARM64 Linux microVMs (`Hypervisor.framework`) so your macOS home directory, `~/.ssh`, Keychain, and other projects are never visible to the guest.

### Security Defaults

- **Airgapped by default (`--net none`):** No network interface is attached unless you pass `--host-forward` (enables `host-only` mode: blocks all DNS and external internet traffic while allowing only the listed `10.0.2.2:<guest_port>` forwards), `--net-allow <domains>` (enables filtered NAT strictly for the listed hosts/wildcards), or `--net nat`. Host desktop bridges (`10.0.2.2:5500` clipboard/OpenURL and `10.0.2.2:5501` WebDAV) are disabled inside sandboxes.
- **Scoped workspace (`/workspace`):** Mounts only `--dir` (default: current directory) via VirtIO-FS. Use `--ro` for read-only access, `--copy` for an instant APFS CoW disposable copy that never touches your host folder, or `--no-dir` to mount nothing.
- **Images (`~/Visor/sandboxes/images/`):** Supports `debian` (default — Debian 12 glibc ARM64, `~0.73 s` mean cached cold boot, for full compatibility with Node, Python wheels, Go, Rust, and CLI agents), `alpine` (Alpine 3.25 musl, `~0.48 s` mean cached cold boot, `~1.6 s` mean full ISO login), or any custom ARM64 Linux ext4 disk image (`--image /path/to/rootfs.raw`) and/or `--kernel`/`--initrd`. See [knowledgebase/infrastructure/sandbox-benchmarks.md](knowledgebase/infrastructure/sandbox-benchmarks.md) for the test machine, exact commands, and per-run timings.
- **Interactive PTY & Secret Forwarding:** Pass `--tty` (`-t`, `-it`) on `exec` or ephemeral runs (automatic for `sandbox shell` and zero-command `visor sandbox`) to allocate a real Linux `/dev/pts/*` PTY with macOS raw mode and live `SIGWINCH` window resizing. Pass `--env VAR_NAME` (without `=VAL`) to forward a host environment variable into the guest over UART1 RPC without persisting it to disk. See [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md) for end-to-end Claude Code and local-model agent recipes.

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

### Persistent Named Sandboxes (~15 ms `exec` & Interactive PTY)

```sh
# Start a persistent sandbox with an LLM allowlist and a scoped host messaging bridge
./bin/visor sandbox start dev --image debian --dir ./my-repo --net-allow api.anthropic.com --host-forward 5700:127.0.0.1:5700

# Run fast commands repeatedly (~15 ms round-trip over dedicated UART1 RPC)
./bin/visor sandbox exec dev -- /bin/bash -c "uname -a && ls /workspace"
./bin/visor sandbox exec dev --cwd /workspace --env CI=1 -- make test

# Run an interactive full-screen TUI inside the persistent sandbox (raw PTY + SIGWINCH)
./bin/visor sandbox exec dev --tty --env ANTHROPIC_API_KEY -- claude

# Open a full interactive PTY shell, list, stop, and remove
./bin/visor sandbox shell dev
./bin/visor sandbox list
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
# Session-persistent MCP sandbox (auto-starts on first sandbox_exec, cleans up on EOF)
./bin/visor mcp --image debian --dir ./my-repo --copy --net-allow github.com,registry.npmjs.org

# Disk-persistent across restarts (`--name dev` keeps rootfs.raw; add `--keep-alive` to stay running)
./bin/visor mcp --name dev --keep-alive --image debian --dir ./my-repo --net-allow github.com,registry.npmjs.org

# Also expose multi-sandbox lifecycle tools and GUI VM automation (vm_screenshot, input, snapshots)
./bin/visor mcp --image debian --dir ./my-repo --copy --allow-multi --enable-vm-tools
```

See [AGENT_WORKFLOWS.md](AGENT_WORKFLOWS.md) for **when to use `visor mcp` vs. the `visor sandbox` CLI**, full Claude Code (`--disallowedTools Bash`) / Claude Desktop / Cursor / Antigravity configs, and the complete 18-tool reference.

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
