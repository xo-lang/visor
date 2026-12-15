# Virglrenderer Single-Process Thread Server: Mixed Neptune + Venus Crash (`SIGSEGV` at `0xffffffffffffef98`)

## Symptom
On Windows 11 with 3D acceleration enabled (Neptune D3D11 + Venus Vulkan), opening any Vulkan/Venus context while a Neptune context (such as DWM) is already active crashes Visor immediately with:
- `SIGSEGV` at address `0xffffffffffffef98` (`0x0 - 0x1068`)
- Stack trace inside `libvirglrenderer.1.dylib`: `vkr_renderer_create_context+0x30` ← `render_state_create_context+0x60` ← `render_context_dispatch_init` ← `render_context_main` ← `render_client_worker_thread`.

## Root Cause
In `virglrenderer`'s single-process thread-worker server (`-Drender-server-worker=thread`):
1. `server/render_client.c` (`init_context_args`) intentionally scopes each worker's `init_flags` to only its own backend (`VIRGL_RENDERER_NEPTUNE` or `VIRGL_RENDERER_VENUS`).
2. `server/render_state.c` (`render_state_init`) previously initialized `vkr_renderer_init` / `npt_renderer_init` **only when `state.init_count == 0`**.
3. Because all worker threads share one process-global `struct render_state state`:
   - DWM creates a Neptune context first (`state.neptune_inited = true`, `state.venus_inited = false`, `state.init_count = 1`).
   - Later, when a Venus context is created while Neptune is still alive (`state.init_count > 0`), `render_state_init()` skips `vkr_renderer_init()` and returns `true`.
   - `vkr_renderer_create_context()` calls `vkr_renderer_lookup_context()`, which traverses the zero-initialized `vkr_state.contexts` list (`next == NULL`) and reads `ctx->ctx_id` at `NULL - offsetof(struct vkr_context, head)` (`-0x1068` = `0xffffffffffffef98`).
   - The symmetric crash occurs in reverse if a Venus context starts first and a Neptune context opens while Venus is still alive.

## Fix
- Patched `server/render_state.c` in `patches/virglrenderer-macos-venus-angle.patch`:
  - `render_state_init()` acquires `renderer_mutex` then `state_mutex` and lazily initializes `vkr_renderer_init()` whenever `want_venus && !state.venus_inited` and `npt_renderer_init()` whenever `want_neptune && !state.neptune_inited`, even when `state.init_count > 0`.
  - `render_state_fini()` acquires `renderer_mutex` then `state_mutex` before tearing down initialized backends when `state.init_count` hits 0.
  - `render_state_create_context()` guards on `state.venus_inited` / `state.neptune_inited` before dispatching.
- Added overlapping Neptune-then-Venus and Venus-then-Neptune simultaneous context/fence regression tests in `hv/virgl_test.xo` (run by both `./scripts/test.sh` and `./scripts/test-3d.sh` Stage 1b).
