# An MCP sandbox booted again with the host defaults instead of its own settings

**Observed 2026-12-17.** Fixed with ADR 0026 (item 8).

`ensure_mcp_sandbox_running` rebuilt every sandbox's config from the MCP server's host flags plus the arguments of the current tool call. A named sandbox made with `sandbox_start {"subdir": "web"}` and live-mounted therefore came back after `sandbox_stop` or the idle stop with the whole workspace root mounted, because the `sandbox_exec` call that restarted it names no `subdir`. The same would have dropped `worktree` and `user`. (`--copy` sandboxes kept their files only because the copy folder already existed.)

It now reuses the saved `config.json` of the instance when its workspace is still the host's root or a folder in it, its copy/read-only mode matches, and its user is one the host allows. Otherwise the host's current flags win, so restarting `visor mcp --name dev` with a different `--dir` still takes effect. Regression tests: `mcp/mcp_test.xo` ("a saved sandbox is reused only inside the host's current pins").
