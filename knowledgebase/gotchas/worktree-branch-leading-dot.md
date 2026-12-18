# `visor mcp --worktree` failed: git refuses `sandbox/.mcp-PID`

**Observed 2026-12-17.** Fixed before release (ADR 0026, item 9).

The per-session MCP sandbox is named `.mcp-<pid>` (the dot hides it from `sandbox list`). `--worktree` names its branch `sandbox/<instance name>`, so the first `sandbox_exec` failed with `fatal: 'sandbox/.mcp-17178' is not a valid branch name`: git's `check-ref-format` refuses any path part that starts with `.`. `vmm.sandbox_branch_for` now drops leading dots (`sandbox/mcp-17178`), and MCP `sandbox_apply_branch` uses the same function. Regression test: `vmm/sandbox_test.xo` ("a --worktree sandbox's branch is named after its instance").
