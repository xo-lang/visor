# Linux guest distro matrix

Reference VMs installed 2026-12-15 (Ubuntu 2026-12-16) on an M5 Ultra host (4 vCPU, 8 GiB RAM, 64 GiB disk, 3D GPU on, `--no-audio`), user `joe`. They are kept in `~/Visor/` for regression checks. Unattended install files live outside the repo (preseed, AutoYaST, kickstart, NixOS script), served to the installer from the VM's shared folder over `http://10.0.2.2:5501/`.

| Distro | Desktop / session | Install | Mesa | OpenGL default (after guest tools) | Vulkan | Agent, virtiofs, DropFile | Clipboard (agent mode) |
|---|---|---|---|---|---|---|---|
| Debian 13.8 | GNOME, Wayland | preseed, about 10 min | 25.0.7 | Zink 4.6 | Venus 1.3 | pass | pass (x11-poll) |
| openSUSE Tumbleweed 20261212 | KDE Plasma, Wayland (SDDM on X11) | AutoYaST, about 4 min | 26.2.8 | Zink 4.6 (installer adds `libvulkan_virtio`) | Venus 1.4 | pass | pass (wayland-watch) |
| Rocky Linux 10.3 | GNOME, Wayland | kickstart (boot ISO + network), about 6 min | 26.1.1 | VirGL 3.0 (EL10 Mesa has no Venus); Zink 4.6 with a rebuilt Mesa | llvmpipe only; Venus 1.4 with a rebuilt Mesa | pass | pass (x11-poll, needs EPEL tools) |
| Pop!_OS 24.04 | COSMIC, Wayland | GUI installer, under 1 min | 25.1.5 (pop) | Zink 4.6 | Venus 1.4 | pass | pass (wayland-watch) |
| Kali 2026.3 | Xfce, X11 (LightDM) | preseed plus one serial answer, about 7 min | 26.2.8 | Zink 4.6 (Xorg glamor on VirGL) | Venus 1.4 | pass | pass (x11-poll) |
| NixOS 26.05 | GNOME, Wayland | scripted `nixos-install`, about 2 min | 26.1.8 | Zink 4.6 via `/etc/drirc` | Venus 1.4 | pass | pass (x11-poll) |
| Ubuntu 26.04.1 LTS | GNOME, Wayland | desktop GUI installer, about 7 min | 26.0.8 | Zink 4.6 | Venus 1.4 | pass | pass (x11-poll) |
| Fedora 45 (existing VM, re-run 2026-12-16) | KDE Plasma, Wayland | existing VM | 26.2.8 | Zink 4.6 | Venus 1.4 | pass (agent on the console port) | pass (manual wl-copy/pbpaste check) |
| Arch Linux ARM (archboot 2026.12.11) | GNOME 51, Wayland | archboot shell + scripted `pacstrap`, about 4 min | 26.3.2 | Zink 4.6 | Venus 1.4 | pass | pass (x11-poll) |

glxgears and vkcube rendered on every distro. Clipboard was tested 2026-12-15 in both directions after a reboot and login, with the Xo clipboard bridge (ADR 0015). With the old Python helper, guest -> Mac failed on Debian and NixOS (GNOME) and both directions failed on Rocky (no clipboard tools).

NixOS was re-run 2026-12-16 with the current installer and agent, `python3` removed from its configuration and the `services.udev.extraRules` line added: the agent used the virtio-console port, and clipboard (both ways) and DropFile passed with the network off. Debian 13 also passed with the agent forced onto native vsock (console port held, network off).

Distro-specific traps are recorded in `knowledgebase/gotchas/virgl-desktop-opengl-30-angle-metal.md` (Zink default per distro) and `knowledgebase/gotchas/linux-guest-tools-nixos.md`.

Arch Linux ARM was installed from the community archboot aarch64 ISO (ALARM repos): drop to its bash prompt, partition with `sfdisk` (archboot has no `sgdisk`), `pacstrap` an explicit GNOME package list (the `gnome` group did not resolve on 2026-12-15: `gnome-books` and `gnome-boxes` still depend on the dropped `libsoup` 2), and `grub-install --target=arm64-efi --removable`. Archboot's kernel has no virtiofs module, so the install script is fetched from `http://10.0.2.2:5501/`. The installed `linux-aarch64` kernel mounts virtiofs normally. The base system has no `hostname` command (install `inetutils`).
