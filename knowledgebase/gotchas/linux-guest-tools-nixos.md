# Linux guest tools on NixOS

Observed 2026-12-15 (NixOS 26.05 GNOME, Mesa 26.1.8, kernel 6.18).

## Symptom

`install-visor-tools.sh` failed in four places on a stock NixOS install:

1. `install: cannot create regular file '/usr/local/bin/visor-agent'` (no `/usr/local`).
2. `chown: invalid group: 'joe:joe'` (NixOS users have primary group `users`, not a same-named group).
3. Appending to `/etc/fstab` would fail: it is a symlink into the read-only store (`/etc/fstab -> /etc/static/fstab`). The uninstaller's `sed -i` would also have replaced that symlink with a plain file.
4. After fixing those, `visor-agent` ran but `agent_connected` stayed false: the agent's vsock bridge and clipboard helper run under `python3`, which NixOS does not ship by default. Nothing is logged.

Graphics were also missed: Vulkan ICDs live in `/run/opengl-driver/share/vulkan/icd.d`, and Mesa's `drirc.d` is inside the store, so `/usr/share/drirc.d/90-visor-zink.conf` had no effect.

## Fix

In `vmm/guest_tools.xo` (covered by `vmm/guest_tools_test.xo`):

- `mkdir -p /usr/local/bin` before installing the agent.
- `chown` uses the user's primary group (`id -gn`).
- If `/etc/fstab` is a symlink, the share is mounted for the current boot and the installer prints the `fileSystems."/mnt/visor"` line for `configuration.nix`; `sed` on `/etc/fstab` only runs on a regular file (installer and uninstaller).
- Step 2 now installs `python3` with the clipboard tools on apt/dnf/pacman/zypper and warns, with a NixOS hint, when it is still missing.
- `has_venus_icd` checks `/usr/share/vulkan/icd.d` and `/run/opengl-driver/share/vulkan/icd.d`.
- On NixOS (`/etc/NIXOS`) the driconf is written to `/etc/drirc` (Mesa's sysconfdir), and only if that file is absent or was written by Visor; the uninstaller removes `/etc/drirc` only when it carries the Visor marker.

Verified: after `environment.systemPackages` gained `python3` and `fileSystems."/mnt/visor"` was declared, a reboot gives agent connected, DropFile on the Desktop, virtiofs mounted, `glxinfo` default `zink Vulkan 1.4(Virtio-GPU Venus (Apple M5 Ultra))` OpenGL 4.6 with gnome-shell on VirGL, vkcube on Venus and glxgears on Zink.

The underlying reason the agent needs Python is tracked in `knowledgebase/infrastructure/xo-language-gaps.md` (no `AF_VSOCK` in `std/net`).

**Update 2026-12-15:** `python3` is no longer required. Without it the agent dials the host's TCP compat bridge at `10.0.2.2:5500` (ADR 0015); with it the agent uses vsock. The clipboard helper is Xo now.

**Update 2026-12-16:** with Xo 0.63.0 the agent dials vsock itself and uses the virtio-console port first (ADR 0016), so neither `python3` nor the network is needed. Re-verified on NixOS 26.05 with `python3` removed from the configuration: agent on `/dev/vport9p0`, clipboard both ways and DropFile with the network off.
