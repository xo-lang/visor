# ADR 0025: Credential Proxy (API Keys Stay on the Mac)

- **Status:** Accepted (2026-12-17)
- **Context:** To call an LLM API from a sandbox, users passed the key in with `--env ANTHROPIC_API_KEY`. The agent the sandbox is meant to contain can then read it, print it, write it into the workspace or send it to any host the allowlist permits. Feedback asked for the key to stay out of the guest. Intercepting TLS inside the guest would need a guest-trusted CA and breaks certificate pinning; most SDKs and CLIs already take a base-URL override.

## Decision

1. **`--credential-proxy SPEC`** (repeatable) on `visor sandbox`, `sandbox start` and `visor mcp`. SPEC is one of:
   - `anthropic`: upstream `https://api.anthropic.com`, header `x-api-key: $ANTHROPIC_API_KEY`. The guest gets `ANTHROPIC_BASE_URL` and a placeholder `ANTHROPIC_API_KEY`.
   - `openai`: upstream `https://api.openai.com`, header `Authorization: Bearer $OPENAI_API_KEY`. The guest gets `OPENAI_BASE_URL=.../v1` and a placeholder `OPENAI_API_KEY`.
   - `NAME=https://HOST[/PATH],HEADER=VALUE`, where VALUE may use `$VAR`/`${VAR}`. The guest gets `VISOR_PROXY_<NAME>`.
2. **The proxy runs in the sandbox process on the Mac** (`vmm/cred_proxy.xo`).
   - Each spec is a std `http.reverse_proxy` behind a server on `127.0.0.1:0`, reached from the guest at `http://10.0.2.2:7701+i` through an ordinary host forward. It therefore works in an airgapped sandbox, where the NIC comes up host-only.
   - The rewrite removes `Authorization`, `x-api-key`, `Proxy-Authorization`, `api-key` and the configured header, then sets the configured header with the expanded value.
   - Bodies stream both ways, so server-sent events arrive as they are produced. Redirects are passed through, not followed.
3. **Variables are read on the host when the sandbox starts.**
   - `check_cred_proxies` validates every spec and variable in the CLI before booting.
   - The sandbox process expands them again from its own environment (it inherits the CLI's).
   - A missing or empty variable is an error naming the variable, never echoing a value.
   - The saved `config.json` holds the spec text (`$ANTHROPIC_API_KEY`), not the secret, so a restart needs the variable set again.
4. **Guest environment through the RPC bridge.**
   - `UefiConfig.sandbox_env` is prepended to the environment of every `exec` the bridge forwards: CLI `exec` and `shell`, MCP tools and jobs.
   - A caller's `--env` for the same name wins, by order.
   - No guest change is needed.
5. **Upstreams must be `https://`.** The only exception is `http://127.0.0.1` / `http://localhost` (a local model server), so the real credential never crosses a network in clear text.
6. Startup errors of any kind (not only `boot_vm`'s) are now written to `serve-error` (ADR 0024's mechanism), so a restart with the variable unset fails in 0.2 s, not after 45 s.

## Consequences

- Verified 2026-12-17 with a local echo/streaming upstream:
  - The guest's `Authorization: Bearer guest-guess` and `x-api-key: guest-key` were replaced by the host's `Bearer tok-123-secret`.
  - Four server-sent chunks 0.7 s apart arrived 0 s, 1 s, 2 s and 2 s after the start, so they were not buffered.
  - The secret appeared in no process environment in the guest (`/proc/*/environ`).
  - `--env VISOR_PROXY_ECHO=override` won over the injected value.
  - A missing `ANTHROPIC_API_KEY` was refused before boot.
  - `visor mcp --credential-proxy anthropic` sessions saw `ANTHROPIC_BASE_URL=http://10.0.2.2:7701` and the placeholder key.
  - Not tested against the real Anthropic or OpenAI APIs (no key used in testing).
- **What it protects:** the key cannot be read, copied or sent elsewhere by the guest.
- **What it does not protect:** the guest can still *use* the key through the proxy, for any path on that upstream, until the sandbox stops. Spending limits belong on the provider side.
- Tools that ignore base-URL variables will not use the proxy. The custom form with `VISOR_PROXY_<NAME>` covers anything that takes a URL.
- Claude Code signed in with a subscription (OAuth) sends a bearer token, not `x-api-key`. That needs a custom spec with `Authorization=Bearer $TOKEN`.

## Alternatives

- **TLS interception with a Visor CA in the guest.** Works for every client, but the guest then trusts a CA the host controls, pinning breaks, and the implementation is much larger.
- **Inject the key per request in `visor-sandboxd`.** It would still pass through guest memory.
- **Short-lived scoped tokens.** Not offered by most providers; complementary where they are.
