# ADR 0019: `visor sandbox diff` and `apply` for `--copy` Sandboxes

- **Status:** Accepted (2026-12-17)
- **Context:** `--copy` gives a sandbox an APFS clone of the host folder, so the agent cannot damage the real one, but nothing brought its work back. User feedback predicted that without a way back people would use the live folder instead, which gives up the protection. Copying the clone back wholesale would also undo any edits made on the host since the sandbox started.

## Decision

1. **Recorded starting point.** When a `--copy` sandbox is created, `prepare_sandbox_instance` clones the copy a second time to `<instance>/workspace.base` before the guest boots. It sits next to `<instance>/workspace`, outside the folder shared with the guest, so the agent cannot change it. Both clones use `cp -cpR`, which keeps modification times (the clone was `cp -cR` before).
2. **`visor sandbox diff NAME [--stat] [--exclude P]`** compares base with the copy (`vmm/workspace_sync.xo`): adds, edits, deletes and execute-bit changes, as `diff -u` output or one `A/M/D path` line each. A file counts as unchanged when size, execute bit and mtime match; otherwise the bytes are compared. `.git` is always left out, and `--exclude` takes a path component (`node_modules`) or a leading path (`build/out`).
3. **`visor sandbox apply NAME [--dry-run] [--allow-symlinks]`** is a three-way copy. For each changed path it writes the sandbox's version to the host only if the host still matches base, or skips it if the host already matches the copy. Anything else is a conflict, and with any conflict nothing at all is written. Each applied path is then copied into base, so the next diff starts from what was applied. Files go through a temporary file and a rename.
4. **Symbolic links are never followed.** The tree walk is `walk_dir`, which does not follow links. A link the agent creates is reported as a link and applied only with `--allow-symlinks`, and then as a link, never as a copy of its target. A path whose parent folder on the host is a link is a conflict. A link at the destination is replaced, never written through.
5. **`--branch [BRANCH]`** is for git repositories. It runs `git -C <host> fetch --no-tags --no-recurse-submodules -- <copy> +HEAD:refs/heads/sandbox/NAME` and prints the commits that are not on the current branch. Git runs only in the host repository. Running git inside the agent-written copy would read that copy's config (`core.fsmonitor` and similar settings run programs). As a fetch source the copy is read by `git-upload-pack`, which git documents as safe against untrusted repositories. Uncommitted edits are not included, and the command says so.
6. `diff` and `apply` are CLI only. They are not MCP tools, because the agent must not be able to apply its own work.

## Consequences

- Verified 2026-12-17 against an Alpine `--copy` sandbox:
  - Guest edits showed in `diff`, and the host was untouched until `apply`.
  - A host edit made in the meantime blocked the whole apply (exit 1, nothing written).
  - After that edit was reverted, all three changes applied, and a second `apply` and `diff` reported nothing.
  - `--branch` fetched two commits into `sandbox/w`.
- `diff`, `apply` and `--branch` are unit tested (`vmm/workspace_sync_test.xo`, `--real`): conflicts, already-applied paths, planted links to host files and folders, a host parent link and a destination link.
- Sandboxes created before this change have no base. `diff` falls back to comparing with the current host folder, with a warning; `apply` refuses without `--branch`.
- Empty folders are not tracked: an empty folder the agent creates does not show up.
- With an agent that hides a change by restoring the old size and mtime, the change also stays out of `apply`; the host is never written with something `diff` did not show.

## Alternatives

- **Run `git diff` / `git stash` inside the copy.** That runs git on agent-controlled config, and it only works for git repositories.
- **rsync from the copy.** No three-way check, so host edits are overwritten. It also follows links unless told otherwise.
- **Snapshot the host at apply time instead of keeping a base.** That cannot tell a host edit from a sandbox edit.
