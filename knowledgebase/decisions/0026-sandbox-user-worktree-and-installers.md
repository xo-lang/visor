# ADR 0026: Non-Root Sandbox User, `--worktree`, `install-cli` and `mcp install`

- **Status:** Accepted (2026-12-17)
- **Context:** Feedback on the sandbox asked for four smaller things: commands that run as a normal user instead of root, one sandbox per agent on the same repository without collisions, a way to put `visor` on PATH, and one step that registers `visor mcp` with a client and turns off the client's own shell. The shared folder showed every file as owned by root (uid 0), so a non-root user could write files but not `chmod` them, and git refused the folder ("dubious ownership").

## Decision

1. **Built-in user `agent` (uid/gid 1000).** Stage 2 of the sandbox init creates it if `/etc/passwd` lacks it (`useradd` first, then busybox `adduser`), with home `/home/agent`, on every image; a saved image keeps it. It also writes `[safe] directory = *` to `/etc/gitconfig`, so git accepts `/workspace` as any user.
2. **`--user NAME`** on `visor sandbox`, `sandbox start` and `visor mcp` sets the sandbox's default user (`SandboxConfig.user`); on `exec` and `shell` it applies to that call only (`--user root` to get root back). The default stays root, so existing scripts that `apt-get install` keep working.
3. **The RPC bridge on the Mac switches users** (`sandbox_user_argv`), not the guest daemon: it wraps the command in a small `sh` script that uses util-linux `setpriv --reuid --regid --init-groups` when that `setpriv` has `--reuid` (Debian), and otherwise busybox `su -s /bin/sh -c 'exec "$@"' -- USER sh CMD...` (Alpine). The user name and the command are passed as arguments, never pasted into shell text. User names are limited to `[a-z0-9_-]`, at most 32 characters, not starting with `-`.
4. **Shared files are reported as the sandbox user's.** `VirtioFs.owner_uid` (`UefiConfig.share_owner_uid`) is 1000 when the sandbox user is not root, so `ls -l` shows `agent agent` and `chmod +x` works. Nothing changes on the Mac: files are still created as the Mac user.
5. **`--worktree`** means `--copy` plus a branch: after the APFS clone, host git runs `git checkout -B sandbox/NAME` in the copy, before the guest boots. Each sandbox commits on its own branch in its own copy; `visor sandbox apply NAME --branch` already fetches the copy's HEAD into `sandbox/NAME` of the real repository. The folder must be the top of a repository with a `.git` folder; on failure the copy is removed.
6. **`visor install-cli [--dir DIR] [--force]`** links `visor` into `/usr/local/bin` if writable, else `~/.local/bin`, pointing at the resolved binary (inside Visor.app when run from there). It replaces an old link but not a regular file unless `--force`, and prints the `export PATH=...` line when the folder is not on PATH.
7. **`visor mcp install [--client claude-code|claude-desktop|cursor] [--scope project|user] [--name N] [--keep-bash] [--dry-run] [-- MCP_FLAGS...]`** merges a `visor` entry into the client's config, keeping other servers and settings and backing up the old file as `FILE.bak`. For Claude Code with project scope it also adds `Bash` to `permissions.deny` in `.claude/settings.json`; with user scope it runs `claude mcp add --scope user`. For Claude Desktop it adds `--dir <cwd>` unless the flags have `--dir` or `--no-dir`. Invalid JSON in an existing file is an error, never overwritten.

8. **MCP `sandbox_start` (`--allow-multi`) takes `worktree` and `user`.** `worktree` only narrows (a private copy; the host folder is not changed). `user` may pick any user when the host pinned none (root), but a host-pinned non-root user cannot be changed. A sandbox keeps the workspace, `worktree` and user it was made with when it boots again (after `sandbox_stop` or the idle stop), as long as they are still inside the host's current pins; otherwise the host's flags win. Asking for a different `user` or `worktree` for an existing sandbox is an error naming `sandbox_rm`.

9. **MCP `sandbox_apply_branch` behind the host flag `--allow-apply-branch`.** It fetches a `--copy`/`--worktree` sandbox's HEAD into `sandbox/<name>` of the host repository through `vmm.ws_fetch_branch`, the code `visor sandbox apply --branch` uses (git runs only in the host repository; the copy is read by `git-upload-pack`). The caller cannot choose the branch, so it can only ever move its own `sandbox/*` ref, never the user's checkout or other branches. Branch names drop leading dots (the session sandbox `.mcp-PID` works on `sandbox/mcp-PID`; git refuses a ref part starting with `.`).

## Consequences

- An agent can run as a user that cannot change `/etc`, `/usr` or root's files, while still owning everything in `/workspace`. This is defense in depth inside the VM: the VM boundary is still the security boundary, and `--user root` remains available to the host.
- `setpriv` keeps the caller's session, so `sandbox shell --user agent` has job control. util-linux `su -c` would start a new session and lose it.
- Several `--worktree` sandboxes on one repository never share files or a branch, and their work comes back as branches the user reviews and merges.
- `mcp install` writes only to files it names, and keeps a `.bak` copy of each one it changed.

## Alternatives

- **A host `git worktree` shared live into the guest:** rejected. A worktree's `.git` is a file pointing at `<repo>/.git/worktrees/NAME` on the Mac, which is outside the share, so git fails in the guest. Sharing the whole repository instead would let the agent rewrite other branches.
- **Switching users in `visor-sandboxd`:** would need a new guest daemon and the `refuse exec on old agents` dance; the bridge-side wrapper works with every existing image.
- **Mapping virtio-fs uid per request (FUSE `uid` in the header):** more exact for multi-user guests, but a sandbox has one working user; reporting one owner is simpler and enough.
- **Making `agent` the default user:** breaks existing flows that install packages with `apt-get`/`apk` through `exec`; kept opt-in.
