# Running AI Coding Agents in Visor Sandboxes

How to use `visor sandbox` and Visor's built-in stdio MCP server (`visor mcp`) to isolate AI coding agents (Claude Code, Claude Desktop, Cursor, Antigravity, Codex, or local-model agents) inside hardware-isolated ARM64 Linux microVMs on Apple Silicon, including interactive full-screen TUIs (`--tty` / `sandbox shell`), bidirectional host messaging via `--host-forward`, and optional GUI VM automation (`vm_screenshot`, input, snapshots).

---

## Why Isolate Agents with Visor?

When an AI coding agent installs packages, runs tests, or executes generated shell commands directly on your Mac, any prompt injection or supply-chain compromise can read `~/.ssh`, macOS Keychain, browser profiles, cloud credentials, and unrelated repositories.

Each `visor sandbox` gives an agent:
- **Its own hardware VM (`Hypervisor.framework`):** Dedicated Linux ARM64 kernel and memory space, never shared with other sandboxes.
- **Airgapped by default (`--net none`):** No virtual NIC is attached unless you opt in with `--host-forward`, `--net-allow`, or `--net nat`. Private networks need `--net-lan` as well, and the Mac's loopback is reachable only through `--host-forward`.
- **Host desktop bridges disabled:** Unlike desktop VMs, sandboxes never expose the macOS clipboard/OpenURL agent (`10.0.2.2:5500`) or WebDAV share (`10.0.2.2:5501`).
- **Scoped workspace (`/workspace`):** Only the single `--dir` you pass is visible, optionally read-only (`--ro`) or an instant disposable APFS Copy-on-Write clone (`--copy`).
- **Real interactive PTY (`--tty` / `sandbox shell`):** Full raw-terminal passthrough with `SIGWINCH` window resizing so full-screen agent TUIs render like a native terminal tab.
- **Built-in policy-pinned MCP server (`visor mcp`):** Exposes sandbox execution (and optional GUI VM automation) over stdio JSON-RPC so you can disable the agent's host macOS shell completely.

---

## When to Use `visor mcp` vs. `visor sandbox` CLI

| Scenario | Use **`visor mcp`** | Use **`visor sandbox` CLI** |
| --- | --- | --- |
| **Host agent with macOS `Bash` disabled** (Claude Code `--disallowedTools Bash`, Claude Desktop, Cursor, Antigravity) | **Yes (Recommended):** enforces a hard boundary so a prompt injection cannot bypass `CLAUDE.md` and run host commands; workspace, `--net-allow`, and `--host-forward` are pinned by host flags. | No: calling the CLI requires giving the agent a macOS shell. |
| **Autonomous GUI testing of Windows 11 / Linux VMs** | **Yes (`--enable-vm-tools`):** returns `vm_screenshot` directly as a native MCP `image/png` block alongside typed click/key/snapshot tools. | Possible via `--control-addr` TCP scripting, but more manual. |
| **Running the coding agent itself *inside* the sandbox** (Pattern 2, interactive TUI) | No: once the agent runs inside the VM, the VM itself is the boundary. | **Yes:** launch with `visor sandbox exec --tty` or `visor sandbox shell` (plus `--host-forward` for host messaging/MCP bridges). |
| **CI pipelines, shell scripts, Makefile targets, quick terminal checks** | No: MCP is for tool-calling AI clients. | **Yes:** direct exit-code propagation, stdin/stdout pipes, and ~0.5–0.7 s ephemeral cold boots. |
| **Human interactive debugging inside a sandbox** | No. | **Yes:** `visor sandbox` / `visor sandbox shell <name>` gives a full raw PTY login shell. |

**Rule of thumb:**
- Use **`visor mcp`** whenever an AI client running **on macOS** needs to execute code safely (or automate a GUI VM) and you want the host to enforce the sandbox boundary instead of trusting prompts.
- Use **`visor sandbox` CLI** whenever **you** (or a script/CI job) are launching sandboxes, or when you are running the **agent itself inside** the Linux microVM.

---

## Three Isolation Patterns

| Pattern | Where the agent runs | Security enforcement | Best for |
| --- | --- | --- | --- |
| **Pattern 1A: Host Agent + `visor mcp`** *(Recommended)* | On macOS (host `Bash` disabled) | **Hard boundary:** host `visor mcp` flags pin `--dir`, `--copy`/`--ro`, and `--net-allow` | Claude Code (`--disallowedTools Bash`), Claude Desktop, Cursor, Antigravity; plus optional Windows/Linux GUI VM automation. |
| **Pattern 1B: Host Agent + `visor sandbox` CLI** | On macOS (with host `Bash`) | Prompt-guided (`CLAUDE.md`) | Quick local testing when you already trust the session's host shell access. |
| **Pattern 2: Fully Sandboxed Interactive Agent** | Inside `visor sandbox` (`--tty` / `shell`) | **Hard boundary:** entire agent process is inside the Linux microVM | Maximum containment for autonomous CLI agents (Claude Code, Codex, local-model agents) with optional `--host-forward` messaging. |

---

## Pattern 1A: Host Agent with `visor mcp` (Hard Security Boundary)

Running `visor mcp` turns Pattern 1 from prompt discipline into an architectural boundary: you disable the agent's macOS shell tool and give it Visor's MCP server instead. Because `visor mcp` pins `--dir`, `--ro`/`--copy`, `--net-allow`, and `--host-forward` on the host side, tool calls from the agent can never widen directory or network access.

### 1. Configure your AI client

Fastest: in your repository, run

```sh
visor mcp install -- --image debian --copy --user agent --net-allow github.com,registry.npmjs.org
```

It writes `.mcp.json` and adds `Bash` to `permissions.deny` in `.claude/settings.json` (keep the Bash tool with `--keep-bash`; Claude Code for all projects: `--scope user`). `--client claude-desktop` and `--client cursor` write those clients' files. Existing files are merged and backed up as `FILE.bak`; `--dry-run` prints instead.

Or add `visor` by hand as a stdio MCP server in Claude Code (`.mcp.json`), Claude Desktop (`claude_desktop_config.json`), Cursor (`.cursor/mcp.json`), or Antigravity:

```json
{
  "mcpServers": {
    "visor": {
      "command": "/path/to/visor",
      "args": [
        "mcp",
        "--image", "debian",
        "--dir", "/path/to/my-repo",
        "--copy",
        "--net-allow", "github.com,registry.npmjs.org"
      ]
    }
  }
}
```

With **Claude Code**, disable host shell execution so every command must go through `sandbox_exec`:

```sh
claude --disallowedTools Bash
```

### 2. Sandbox Persistence Modes (`visor mcp`)

`sandbox_exec` always runs inside a **persistent microVM** while running (so installed packages, build caches, and `/workspace` state carry over from command to command at **`~10–15 ms`** per call). You control whether the VM survives after your AI client exits:

| Mode | Flags | Behavior during session | Behavior when MCP client exits |
| --- | --- | --- | --- |
| **Session-persistent** *(default)* | *(none)* | Boots on first `sandbox_exec` (`~0.5–0.7 s`), stays running for all calls (`~10–15 ms` each). | Stops and deletes the temporary `.mcp-<pid>` VM cleanly. |
| **Disk-persistent across restarts** | `--name dev` | Reuses `~/Visor/sandboxes/instances/dev/rootfs.raw` (all installed packages and toolchains persist). | Stops the VM (0% CPU / 0 MB RAM) but keeps its disk for the next session. |
| **Always-warm across restarts** | `--name dev --keep-alive` | Reuses the already-running `dev` VM immediately (`~10 ms`, zero cold boot). | Leaves the VM running in the background until stopped with `visor sandbox stop dev` or `sandbox_reset`. |

Do not pass API keys with `--env`: start the server with `--credential-proxy anthropic` (or `openai`, or a custom `NAME=https://HOST,HEADER=VALUE`) so the agent gets a proxy URL and a placeholder, and the real key never enters the sandbox.

To look at something the agent serves (a dev server, docs preview, API), start `visor mcp` or the sandbox with `-p HOST_PORT:GUEST_PORT`, have the agent run the server as a background job, and open `http://localhost:HOST_PORT`.

For files, prefer `sandbox_write_file` / `sandbox_read_file` over shell heredocs (they take base64 for binary and read large files in pieces). For builds, test suites and dev servers, use `sandbox_job_start` and poll `sandbox_job_status` instead of one long `sandbox_exec`; a running job keeps the sandbox from stopping for idleness.

When a download or API call fails under `--net-allow`, the agent can call the `sandbox_net_log` tool (or you can run `visor sandbox net-log NAME --denied`) to see whether the policy refused it and which host to add.

To skip repeated setup, prepare one sandbox and save it with `visor sandbox snapshot NAME --as IMAGE`, then start every session with `--image IMAGE` (`visor mcp --image IMAGE ...`).

With `--copy`, review and bring back the agent's work from your own terminal with `visor sandbox diff NAME` and `visor sandbox apply NAME` (or `apply NAME --branch` for its git commits); these are deliberately not MCP tools, so the agent cannot apply its own changes. The MCP session sandbox is named `.mcp-<pid>` (see `visor sandbox list --all`); give the server `--name` to have a stable name to diff against.

"MCP client exits" includes the client crashing or killing `visor mcp`: each sandbox watches its parent process and powers itself off within about a second ([ADR 0018](knowledgebase/decisions/0018-sandbox-owner-lease-and-idle-timeout.md)). Without `--keep-alive`, a sandbox that gets no tool call for `--idle-timeout` (default `30m`, `0` = never) also powers off; the next call boots it again with its disk kept (Debian), or from a fresh root filesystem (`--image alpine`, which keeps its root in RAM).

Example persistent configuration that survives Claude Code / Cursor / Claude Desktop restarts:

```json
{
  "mcpServers": {
    "visor": {
      "command": "/path/to/visor",
      "args": [
        "mcp",
        "--name", "dev",
        "--keep-alive",
        "--image", "debian",
        "--dir", "/path/to/my-repo",
        "--net-allow", "github.com,registry.npmjs.org"
      ]
    }
  }
}
```

### 3. Optional flags for multi-sandbox and GUI VM automation

- **`--allow-multi`:** Enables `sandbox_start`, `sandbox_list`, `sandbox_stop`, and `sandbox_rm` so the agent can manage multiple parallel sandboxes. It sees only those this server made (and the one named with `--name`), never your other sandboxes. All sandboxes still inherit the host-pinned image, network allowlist, and workspace bounds (optional `subdir` arguments are validated to prevent `..`, absolute path and symbolic link escapes). `sandbox_start` also takes `worktree: true` (a private copy on branch `sandbox/<name>`, for parallel agents on one repository) and `user: "agent"`; a non-root user pinned with the host's `--user` cannot be changed by a tool.
- **`--enable-vm-tools`:** Enables autonomous GUI VM automation (`vm_list`, `vm_status`, `vm_screenshot`, `vm_watch`, `vm_type_text`, `vm_key_event`, `vm_mouse_move`, `vm_mouse_click`, `vm_wait_ready`, `vm_exec`, `vm_put_file`, `vm_get_file`, `vm_pause`, `vm_resume`, `vm_snapshot_save`, `vm_snapshot_restore`) against running `.visorvm` bundles in `~/Visor/` (or `--vm-dir DIR`). `vm_screenshot` returns the live Windows 11 or Linux display directly as a native MCP image content block (JPEG by default, `format: "png"` for pixel-exact); the input tools take `settle_ms` to return the settled screen, and `vm_watch` waits for the next visible change. `vm_snapshot_save` / `vm_snapshot_restore` capture and restore the full VM (RAM, vCPUs, devices, disk) under `<bundle>/snapshots/`; VMs using 3D GPU acceleration, virtio-fs or virtio-snd are refused with a reason.

Example enabling both multi-sandbox and GUI VM automation:

```json
{
  "mcpServers": {
    "visor": {
      "command": "/path/to/visor",
      "args": [
        "mcp",
        "--image", "debian",
        "--dir", "/path/to/my-repo",
        "--copy",
        "--allow-multi",
        "--enable-vm-tools"
      ]
    }
  }
}
```

### 4. `visor mcp` Tool Reference

| Tier | Tool | Purpose |
| --- | --- | --- |
| **Core** *(always on)* | `sandbox_exec` | Run `command` (`/bin/sh -c`) or `argv` inside the policy-pinned sandbox; auto-starts on first call and returns `{exit_code, stdout, stderr, timed_out, duration_ms}`. |
| **Core** *(always on)* | `sandbox_status` | Inspect live running state, PID, image, workspace mode, network policy, and host forwards. |
| **Core** *(always on)* | `sandbox_reset` | Destroy and recreate the sandbox cleanly (fresh rootfs and fresh `--copy` APFS CoW workspace). |
| **Core** *(always on)* | `sandbox_write_file`, `sandbox_read_file` | Write a file from text or base64 (parents created, optional octal `mode`); read a file in pieces (`offset`, `max_bytes` up to 512 KiB) as text or base64 ([ADR 0023](knowledgebase/decisions/0023-mcp-file-tools-and-background-jobs.md)). |
| **Core** *(always on)* | `sandbox_job_start`, `sandbox_job_status`, `sandbox_job_stop` | Run a build, test suite or server in the background and get a `job_id` at once; poll state, exit code and output tail; stop its whole process group. Running jobs hold the idle stop. |
| **Core** *(always on)* | `sandbox_net_log` | Recent DNS lookups and connections with allowed / denied / failed and the refusing rule ([ADR 0022](knowledgebase/decisions/0022-network-request-log.md)); read-only. |
| **Multi-sandbox** *(`--allow-multi`)* | `sandbox_start`, `sandbox_list`, `sandbox_stop`, `sandbox_rm` | Manage named sandboxes strictly bounded by the host-pinned workspace root and network policy. |
| **Hand back** *(`--allow-apply-branch`)* | `sandbox_apply_branch` | Fetch a `--copy`/`--worktree` sandbox's committed HEAD into branch `sandbox/<name>` of the host repository for the user to review and merge; nothing else on the host is written. |
| **GUI VM** *(`--enable-vm-tools`)* | `vm_list`, `vm_status`, `vm_screenshot` | List `.visorvm` bundles, query status, and capture live screenshots as native MCP image blocks (`format`: `jpeg` default, ~28 ms at 1440x900, or `png`). |
| **GUI VM** *(`--enable-vm-tools`)* | `vm_watch` | Block until the screen visibly changes (or `timeout_ms`), then return the changed rectangle and a cropped image; `since` continues from an earlier `display_seq`, `min_area` ignores carets, `settle_area` lets small redraws pass while settling. See [ADR 0027](knowledgebase/decisions/0027-screen-settle-watch-and-user-priority.md). |
| **GUI VM** *(`--enable-vm-tools`)* | `vm_type_text`, `vm_key_event`, `vm_mouse_move`, `vm_mouse_click` | Drive the virtual HID keyboard and pointer. Mouse coordinates are **screenshot pixels** by default (pass `units: "abs"` for the `0..32767` scale used before ADR 0017); `vm_type_text` waits until the keys reach the guest. With `settle_ms` (and `max_wait_ms`) each returns the screen once it has changed and then stayed still that long, so one call is "act and look". While a human uses the VM window the input tools refuse for 1.5 s and the user's input cancels the agent's queued keys (ADR 0027). For Windows UI use `settle_ms` >= 80 (shorter quiet spells end inside the Start menu's animation) with `settle_area` 4096 (small redraws such as a button's press animation then do not hold the wait open), and move the pointer off a clicked control before the next screenshot: the guest draws the cursor into the frame ([gotcha](knowledgebase/gotchas/computer-use-cursor-and-short-settle.md)). |
| **GUI VM** *(`--enable-vm-tools`)* | `vm_wait_ready`, `vm_exec`, `vm_put_file`, `vm_get_file` | Wait for the guest agent, run a command (`command` through PowerShell or `/bin/sh`, or `argv`), and move files up to 8 MiB inline. Needs the VM started with `--allow-guest-exec` (or `"guest_exec": true`). See ADR 0017. |
| **GUI VM** *(`--enable-vm-tools`)* | `vm_pause`, `vm_resume`, `vm_snapshot_save`, `vm_snapshot_restore` | Pause/resume vCPU execution (0% host CPU while paused); save and restore full VM snapshots under `<bundle>/snapshots/` (not yet for 3D GPU, virtio-fs or virtio-snd VMs). |

---

## Pattern 1B: Host Agent Executing Untrusted Work via `visor sandbox` CLI

If you are working in a trusted session with host `Bash` enabled and just want fast CLI isolation without configuring MCP:

### 1. Start a persistent sandbox for your repository

```sh
# Airgapped sandbox (no internet access at all)
./bin/visor sandbox start dev --image debian --dir ./my-repo

# Or allow only specific package registries / git hosts
./bin/visor sandbox start dev \
  --image debian \
  --dir ./my-repo \
  --net-allow github.com,registry.npmjs.org,pypi.org
```

Want to let the agent experiment freely without modifying your host git working tree? Add `--copy` to snapshot `./my-repo` with instant APFS Copy-on-Write cloning:

```sh
./bin/visor sandbox start scratch --image debian --dir ./my-repo --copy
```

### 2. Execute commands in ~15 ms over UART1 RPC

```sh
./bin/visor sandbox exec dev -- /bin/bash -c "npm ci && npm test"
./bin/visor sandbox exec dev --cwd /workspace --env CI=1 -- make check
```

Because `visor sandbox exec` talks to the guest daemon (`visor-sandboxd`) over a dedicated virtual serial channel (`/dev/ttyAMA1`), it works at ~15 ms round-trip latency even when the sandbox is completely airgapped (`--net none`). See [sandbox-benchmarks.md](knowledgebase/infrastructure/sandbox-benchmarks.md) for measured timings.

### 3. Guide your host agent (e.g., `CLAUDE.md`)

Add a short rule to your project's `CLAUDE.md` or agent prompt:

```markdown
Run all build, package install, and test commands inside the Visor sandbox:
  visor sandbox exec dev -- /bin/bash -lc "<command>"
Do not execute project scripts or package managers directly on macOS.
```

### 4. Clean up when finished

```sh
./bin/visor sandbox stop dev
./bin/visor sandbox rm dev
```

---

## Pattern 2: Running an Interactive Agent *Inside* the Sandbox + Messaging Bridge

For maximum containment, run the interactive coding agent itself (such as Claude Code) inside the Linux microVM while allowing it to communicate back and forth with a host coordinator, peer sessions, or an MCP server over a single pinned `--host-forward` port.

```mermaid
flowchart LR
  HostAgent["Host Session / Coordinator\n(macOS)"] <--> Bus["Local Messaging or MCP Server\n127.0.0.1:5700"]
  Bus <-->|"--host-forward 5700:127.0.0.1:5700\n(only allowed host port)"| NAT["Visor Pure-Xo NAT Router\n10.0.2.2"]
  NAT <-->|"http://10.0.2.2:5700"| GuestAgent["Interactive Agent in Sandbox\n(Linux ARM64 MicroVM)"]
  NAT -.->|"--net-allow api.anthropic.com\n(all other egress blocked)"| API["LLM API"]
  Term["macOS Terminal\n(--tty raw mode + SIGWINCH)"] <-->|"UART1 PTY RPC"| GuestAgent
```

### 1. Start the sandbox with minimal egress and a scoped host forward

```sh
./bin/visor sandbox start cc \
  --image debian \
  --dir ./my-repo \
  --net-allow api.anthropic.com,registry.npmjs.org,github.com \
  --host-forward 5700:127.0.0.1:5700
```

What this allows and blocks:
- **Allowed:** HTTPS to `api.anthropic.com`, `registry.npmjs.org`, `github.com`, plus TCP from the guest to `10.0.2.2:5700` (forwarded to macOS `127.0.0.1:5700`).
- **Blocked:** All other internet domains and direct IPs, DNS queries for disallowed domains (`REFUSED`), every other host loopback port (including `10.0.2.2:5500` and `10.0.2.2:5501`), and every macOS file outside `./my-repo`.

You can pass `--host-forward` multiple times (or comma-separated):
- `5700:127.0.0.1:5700`: guest `10.0.2.2:5700` forwards to host `127.0.0.1:5700`.
- `5700:8080`: shorthand for `5700:127.0.0.1:8080`.
- `5700`: shorthand for `5700:127.0.0.1:5700`.

### 2. Install tools once inside the persistent sandbox

Because `cc` is backed by a per-sandbox APFS CoW disk (`rootfs.raw`), installed toolchains persist across `exec`, `shell`, and `stop`/`start` cycles without touching the base Debian cache:

```sh
./bin/visor sandbox exec cc -- /bin/bash -lc "
  apt-get update && apt-get install -y curl git ca-certificates nodejs npm &&
  npm install -g @anthropic-ai/claude-code
"
```

*(Tip: Once your agent tooling is installed, tighten the allowlist by recreating or editing the sandbox to allow only `api.anthropic.com` and your `--host-forward` bridge.)*

### 3. Pass credentials safely and launch the interactive TUI

Use `--env VAR_NAME` (without `=VALUE`) to forward an environment variable directly from your macOS shell over UART1 RPC at launch time. The secret value is never written to `config.json` or exposed in your shell history:

```sh
export ANTHROPIC_API_KEY="sk-ant-..."

# Launch Claude Code directly in a full raw Linux PTY with SIGWINCH resize support
./bin/visor sandbox exec cc --tty \
  --env ANTHROPIC_API_KEY \
  --env MSG_BRIDGE_URL=http://10.0.2.2:5700 \
  -- claude
```

Or drop into an interactive PTY login shell inside the sandbox first:

```sh
./bin/visor sandbox shell cc --env ANTHROPIC_API_KEY --env MSG_BRIDGE_URL=http://10.0.2.2:5700
# Inside the sandbox:
claude
```

You can also run an ephemeral interactive session (automatically destroyed on exit):

```sh
./bin/visor sandbox \
  --image debian \
  --dir ./my-repo \
  --copy \
  --net-allow api.anthropic.com \
  --host-forward 5700:127.0.0.1:5700 \
  --env ANTHROPIC_API_KEY \
  --tty -- /bin/bash -i
```

What `--tty` / `sandbox shell` provides automatically:
- Allocates a real Linux pseudo-terminal (`/dev/pts/N`) inside the guest via `visor-sandboxd`.
- Switches your macOS terminal into raw mode (`cfmakeraw`) and restores it automatically on exit.
- Passes arrow keys, Tab completion, `Ctrl-C`, `Ctrl-Z`, ANSI 256-color/truecolor escapes, and `TERM=xterm-256color`.
- Forwards initial terminal dimensions (`TIOCGWINSZ`) and live macOS window resizes (`SIGWINCH` -> guest `TIOCSWINSZ`).
- Cleans up the guest PTY process group if the host terminal disconnects unexpectedly.

### 4. Bidirectional In-Session Messaging (Host <-> Sandboxed Agent)

With `--host-forward 5700:127.0.0.1:5700`, any HTTP, WebSocket, or MCP-over-HTTP/SSE messaging bus running on macOS `127.0.0.1:5700` is reachable inside the sandbox at `http://10.0.2.2:5700`:

1. **Host side (macOS):** Run your local message bus / MCP HTTP bridge bound to `127.0.0.1:5700` (loopback only, never exposed to LAN).
2. **Guest side (inside the sandbox):**
   - Configure the agent's MCP client or messaging CLI to point to `http://10.0.2.2:5700` (for example, `XW_URL=http://10.0.2.2:5700` or an HTTP MCP server entry in `~/.claude/settings.json` inside the sandbox).
   - Wire Claude Code hooks (`UserPromptSubmit` / `Stop` / `Notification`) inside the sandbox to poll `GET http://10.0.2.2:5700/inbox` or post replies to `POST http://10.0.2.2:5700/send`.
3. **Result:** Host sessions and sandboxed agents exchange messages back and forth in real time inside an interactive session, while the sandboxed agent has zero visibility into macOS files, processes, or other host ports.

---

## Airgapped Local-Model Agents (Host-Forward-Only Mode)

When you pass `--host-forward` **without** `--net nat` or `--net-allow`, Visor automatically enters **`host-only` mode**:
- **All DNS queries return `REFUSED`** and **all external internet traffic is blocked**.
- **Only** TCP connections to the explicitly forwarded `10.0.2.2:<guest_port>` endpoints are allowed.

This is ideal for running a completely offline coding agent against a local LLM server running on your Mac (such as Ollama on port `11434` or LM Studio on port `1234`), or against a local host-only messaging relay:

```sh
# Zero internet access; guest can ONLY reach Ollama on macOS 127.0.0.1:11434
./bin/visor sandbox start local-agent \
  --image debian \
  --dir ./my-repo \
  --copy \
  --host-forward 11434:127.0.0.1:11434

./bin/visor sandbox shell local-agent \
  --env OLLAMA_HOST=http://10.0.2.2:11434
```

Verify the isolation in `visor sandbox list`: the network column reports `host-only(fwd:1)`.

---

## Running Multiple Agents Concurrently

Every named sandbox is an independent process with its own `Hypervisor.framework` VM, CoW rootfs, lockfile, and loopback RPC port. You can run several agents side-by-side on isolated copies of the same repository:

```sh
./bin/visor sandbox start agent-frontend --image debian --dir ./my-repo --copy --net-allow api.anthropic.com
./bin/visor sandbox start agent-backend  --image debian --dir ./my-repo --copy --net-allow api.anthropic.com
./bin/visor sandbox list
```

Review changes with `visor sandbox diff <name>` and bring them back with `visor sandbox apply <name>`, then stop and delete the sandbox when done.

For agents that commit, use `--worktree` instead of `--copy`: each sandbox's copy gets its own branch `sandbox/<name>`, and `visor sandbox apply <name> --branch` fetches its commits into that branch of your repository for review and merge:

```sh
./bin/visor sandbox start agent-frontend --image debian --dir ./my-repo --worktree --user agent
./bin/visor sandbox start agent-backend  --image debian --dir ./my-repo --worktree --user agent
./bin/visor sandbox apply agent-frontend --branch && git -C ./my-repo log main..sandbox/agent-frontend
```

---

## Security Checklist & Caveats

- **Never mount `$HOME`:** Always scope `--dir` to a single project directory (or `--no-dir` when no host files are needed).
- **Prefer `--copy` or `--ro`:** Use `--copy` when an agent writes files so your host working tree stays untouched until you review the result; use `--ro` for code-review or audit agents.
- **Run the agent as `--user agent`:** it then cannot change system files or root's home inside the VM, while still owning `/workspace`. The VM is the security boundary; this limits what a misbehaving agent can do to its own sandbox.
- **Prefer `--credential-proxy` over `--env` for API keys:** the key stays on the Mac.
- **Avoid secrets in workspace files:** Keep API keys out of `.env` files inside `--dir`. Pass them at invocation time via `--env KEY` so they live only in guest process memory.
- **Keep host-forwarded services narrow:** Only forward dedicated loopback ports (such as a scoped messaging/MCP bridge or local LLM endpoint). Never forward privileged host services (Docker socket proxies, SSH daemons, or arbitrary admin APIs).
- **Understand the `--net-allow` CDN caveat:** Visor enforces `--net-allow` by answering DNS itself and permitting TCP/UDP only to IPs resolved from allowed domains (while checking `--net-deny`). If an allowed domain shares a multi-tenant CDN or cloud IP, other domains hosted on that same IP are reachable during the session. When you need strict zero-exfiltration guarantees, use `--net none` or `host-only` (`--host-forward` without `--net-allow`).
