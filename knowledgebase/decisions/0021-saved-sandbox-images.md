# ADR 0021: Saved Sandbox Images (`visor sandbox snapshot`, `--image NAME`)

- **Status:** Accepted (2026-12-17)
- **Context:** Feedback: every new sandbox starts from bare Debian, so each agent session repeats `apt install`, toolchain downloads and dependency installs. A persistent named sandbox avoids that for one session, but there was no way to set an environment up once and start many fresh sandboxes from it.

## Decision

1. `visor sandbox snapshot NAME --as IMAGE [--replace]` clones the sandbox's `rootfs.raw` into `images/saved/IMAGE/rootfs.raw` with an APFS clone (`storage.clone_disk_cow`), plus `image.json` (source sandbox, its image, time, whether it was live).
2. A running sandbox is not stopped. Its guest is asked to run `/bin/sync` over the sandbox RPC first, so the clone holds everything written before the sync, as after a power cut. ext4's journal makes that consistent at the next boot. Stopping first stays the cleaner option and works the same way.
3. `--image IMAGE` (CLI, `sandbox start`, `visor mcp`) finds a saved image by name before treating the value as a path. It boots like Debian: the cached virt kernel and initrd with the cloned disk as root. Each new sandbox gets its own APFS clone of the image disk, so starting one is instant and costs no space until blocks change.
4. Image names are restricted to letters, digits, `.`, `_` and `-`. They cannot start with `.` or `-`, and cannot be `debian` or `alpine`. So a name is never a path (`../x`) and never hides a built-in image.
5. Only disk-backed sandboxes can be saved. An Alpine sandbox runs from the ISO with its root in RAM, and the command says so instead of saving an empty disk. `/workspace` is a virtio-fs share, not part of the disk, so a saved image never holds the user's project.
6. `visor sandbox images` lists saved images with their disk size and source. `images rm IMAGE` deletes one; sandboxes made from it keep working because each has its own clone.
7. **No RAM snapshot.** A sandbox boots in about a second, so saving device and memory state would add a large format to maintain for little gain.

## Consequences

- Verified 2026-12-17 (Debian, scratch root):
  - Files installed in a running sandbox appeared in a new sandbox and in a one-shot run started with `--image dev1`. The snapshot itself took 18 ms.
  - A second snapshot under the same name was refused without `--replace`, and the name `debian` was refused.
  - An Alpine sandbox was refused with an explanation.
  - A snapshot of the stopped sandbox with `--replace` picked up later edits.
  - After `images rm`, a sandbox made from the image still restarted with its files.
- Secrets typed into a sandbox (tokens in `~/.config`, shell history) are saved with the image. The help text and manual say to remove them first, and images stay under the user's sandbox root.
- A saved image records its source but is not linked to it; rebuilding is a new snapshot with `--replace`.

## Revision (2026-12-17): `images build`

`visor sandbox images build IMAGE --from BASE --run CMD [--run CMD ...] [--replace] [net/env flags]` does start, exec and snapshot in one step: a throwaway leased sandbox (`.build-IMAGE-PID`) from BASE with no shared folder, each CMD as root through `sh -c` with output streamed, then power off and save the stopped disk (not a live snapshot). The first failing CMD stops the build and saves nothing; the build sandbox is always removed. `--dir`, `--copy`, `--worktree`, `--ro`, `--user` and `--publish` are refused, and `--from alpine` is refused before booting. An existing IMAGE is refused before booting unless `--replace`.

`--run-file PATH` adds a script as a step (its text run with `sh -c`). Each image built this way stores its recipe in `image.json` (`recipe`: the steps' shell text; `recipe_flags`: the sandbox flags minus `--env`, `--root` and `--credential-proxy`, which carry secret names or machine paths), so `images build IMAGE --replace` with no steps rebuilds it from the same base.

## Alternatives

- **Dockerfile-style recipes.** More reproducible, but slower to start and a second language to learn. A recipe can still be written as a shell script that runs once and is then snapshotted.
- **Reuse one persistent sandbox.** That already works, but gives no fresh copy per task and no parallel sandboxes from one setup.
- **Copy the disk.** 3 GiB per image and per sandbox; APFS clones make both free.
