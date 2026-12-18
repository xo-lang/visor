# Unknown `visor sandbox` arguments were silently ignored

**Observed 2026-12-17.**

`parse_sandbox_flags` skipped any argument it did not recognise. In zsh an unquoted `$R` holding `--root /some/dir` is passed as **one** argument (zsh does not word-split variables). The parser ignored it, and every command used the default root `~/Visor/sandboxes`. A test run meant for a scratch root therefore downloaded Debian into the user's home and created sandboxes there. A typo such as `visor sandbox strat x` also fell through to an interactive one-shot sandbox.

**Fix:** unknown arguments are now an error (exit 2). The message points out an argument holding a space, or a bare word that might be a misspelled subcommand. Callers that reuse the parser pass their own flags (`mcp`: `--name=`, `--idle-timeout=` and so on; `list`: `--all`; `start`: `--quiet`), with a trailing `=` for flags that take a value.

**Rule:** a CLI parser that is meant to confine where things are written must reject what it does not understand. In tests, write `--root "$DIR"` out explicitly rather than packing flags into a variable.
