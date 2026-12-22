# ADR 0034: Bringing Sandbox Work Back, and Which Sandboxes an Agent Owns

- **Status:** Accepted (2026-12-21). Refines ADR 0019, 0023 and 0026.

## Context

`sandbox apply` read the live workspace copy while the guest could change it, skipped only the exact name `.git` (`.GIT` is the same folder on a Mac, and a `config` in it runs commands), and wrote file by file, so an error halfway left the user's folder half changed. `apply --branch` ran `git fetch` on a repository the guest had written, following links and alternates out of it. With `--allow-multi`, an agent could name, use, stop and delete every sandbox of the user, and a `subdir` could be a link that an earlier sandbox had planted in the shared folder.

## Decision

1. `apply` works on an APFS clone of the copy, taken in one step without following links.
2. `.git` in any spelling the Mac's filesystem treats as `.git` never leaves the sandbox. Excludes ignore case.
3. `apply` writes everything or nothing: new files are made ready in `.visor-apply-N` in the target folder, then swapped in, and an error puts back what was there.
4. `apply --branch` fetches from a checked clone: `.git` must be a real folder with no link and no alternates in it. Only branches under `sandbox/` are overwritten.
5. Control characters in changed paths are printed as `\xNN`.
6. A sandbox made by an MCP server records it (`mcp_owner`, by its pinned workspace). A server uses, lists, stops and removes only those and the one the user named with `--name`. It uses a running sandbox only when its network rules are the server's own.
7. The workspace folder is opened below the pinned folder without following any link, for the share and for the copy.

## Consequences

- With `--allow-multi`, sandboxes the user made are no longer visible to the agent. `--name NAME` gives it one of them on purpose.
- Servers pinned to the same folder share their sandboxes, so `--keep-alive` ones survive a client restart.
