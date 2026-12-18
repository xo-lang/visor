# ADR 0027: Screen settle, screen watch, JPEG frames and user priority for computer-use agents

**Status:** Accepted (2026-12-18).

## Context

Agents that drive a GUI VM through the MCP VM tools (computer use, in the style of OpenAI's
Skydive) loop "act, then look". Measured on v0.3.73 against a Windows 11 ARM64 VM at 1440x900
(2D virtio-gpu, headless):

- `vm_screenshot` took a median 159 ms, and 157 ms of that was PNG encoding (`png.encode`
  Default, 1.77 MB). A JPEG at quality 85 of the same frame is 276 KB in 12 ms.
- After an action the agent had no way to know when the screen had finished changing, so it
  slept a guessed time (1 s and more) and then took a screenshot. That is either too short
  (half-drawn menus) or too long.
- An agent could not watch the screen for changes it did not cause (a dialog, a finished
  install), and a human who took over the VM window fought the agent's queued keys.

The VM loop already sees every virtio-gpu `RESOURCE_FLUSH` (command 0x0104), with its rectangle.
But Windows' `viogpudo` driver flushes the whole screen on every update (see the gotcha), so
flush rectangles say *when* the screen changed, not *where*.

## Decision

**Display sequence.** The VM loop counts GPU flushes (`display_seq`) and remembers the time of
the last one. `Stats` reports `display_seq`, `screen_still_ms` (ms since the last flush) and
`user_idle_ms` (ms since the last keyboard/mouse input in the VM window, -1 = never).
`VirtioGpu` keeps the union of flushed rectangles (`note_dirty` / `take_dirty_rect`).

**`WaitScreen` control command** (`vmm/control.xo`, handled in `vmm/machine.xo`):
`{since?, settle_ms?, timeout_ms?, path?, crop?, min_area?}`.

- It replies once the display changed after `since` (any change when `since` is absent) and
  then stayed still `settle_ms` (default 250), or at `timeout_ms` (default 5000, at most 120000).
- Reply: `{ok, changed, settled, waited_ms, display_seq, user_idle_ms, changed_rect?, image?}`.
- With `path`, the frame is written (JPEG for `.jpg`/`.jpeg`, else PNG) and `image` gives its
  size and rectangle.
- With `crop`, the changed rectangle comes from a **pixel diff** against the frame the caller
  last saw (the VM keeps the last frame it answered with, keyed by its `display_seq`), not
  from flush rectangles. The image is cropped to that rectangle. A change smaller than
  `min_area` pixels, or no visible change, re-arms the wait instead of replying, until the
  timeout.
- Waiters are checked every loop pass, so latency is one pass (8 ms headless, 16 ms GUI).

**MCP tools** (`mcp/mcp.xo`).

- `vm_type_text`, `vm_key_event`, `vm_mouse_move` and `vm_mouse_click` take `settle_ms` and
  `max_wait_ms`. With `settle_ms` they read `display_seq` before acting, act, then
  `WaitScreen(since=seq)`. They return the settled frame as an image block, so one call is
  "act and look".
- `vm_screenshot` takes `format` (`jpeg` default, or `png`).
- New tool **`vm_watch`** `{vm, since?, timeout_ms=30000, settle_ms=100, crop=true, min_area=100,
  format}`: returns when the screen visibly changes, with the change rectangle and a cropped
  image, or `changed: false` at the timeout. Without `since` it starts from the current
  `display_seq` (from Stats; an older VM that lacks it is an error). The MCP server now
  exposes 30 tools.

**User priority.** The GUI input loop stamps `last_user_input_ms`. If a human typed or moved
the mouse in the VM window after the agent's last `TypeText`, the VM drops the agent's queued
keys, releases every key the agent still holds down, and fails pending `TypeText` waits with
`{"ok":false,"interrupted":true}`. The MCP input tools refuse to act while the user has been
active in the last 1500 ms (`USER_PRIORITY_MS`), with a message to wait and retry.

## Consequences

- Measured on the same VM (v0.3.73 build plus this change):
  - `vm_screenshot`: 159 ms → 28 ms (JPEG, 276 KB).
  - "Open Start, then look" with `settle_ms=150`: 606 to 639 ms in one call, against 1159 ms
    for the naive key, 1 s sleep and PNG.
  - `vm_watch` reported the Start menu 543 ms after the key, cropped to 642x782 (57 KB, not
    the full screen).
  - On a still screen it returned `changed: false` at its 1.5 s timeout.
- The VM keeps one full frame (the last answered one) per VM for the pixel diff: 5.2 MB at
  1440x900.
- `settle_ms` is a quiet-time heuristic: a screen that animates continuously (a spinner)
  never settles and the call returns at `max_wait_ms` with `settled: false`. Callers get
  the frame anyway.
- User priority is unit-tested in its logic only. It cannot be driven end to end headless,
  because the takeover signal comes from the VM window.
- Measured on the 2D virtio-gpu path only; 3D (virgl) VMs are not yet measured.

## Revision 2026-12-18: `settle_area`

**Context.** A local vision loop (llm repo, `bin/metal vm-drive`) clicked Start and waited with
`settle_ms` 80. With Windows animations off the menu appeared in one frame 125 ms after the
click, yet the wait ended at ~600-700 ms: the 24x24 Start icon's press animation kept the
screen "busy" until ~520 ms, then the search box caret blinked. Any flush restarted the
settle clock.

**Decision.** `WaitScreen` takes `settle_area` (pixels). With it, the VM compares each new
frame with the waiter's previous one and only a change of at least that many differing
pixels is "the change" and restarts the clock. Pixels are counted, not boxed: the pointer
leaving its corner and the icon's press state are two small changes whose bounding box
spans most of the screen, and a box test settled one trial 38 ms after the click, before
the menu. The first frame compared is the caller's last look (`Screenshot` now records its
frame like `WaitScreen` does) when it is from before `since`, so a change that lands
before the request still counts. Replies add `change_ms`, when the last such change was
seen. MCP input tools and `vm_watch` take `settle_area` too (off by default).

**Consequences.** Start menu, cursor parked, cached target, `settle_ms` 80, trials after the
first (warm cache):

| Windows animations | `settle_area` | wait after click | whole loop (screenshot to confirmed) |
| --- | --- | --- | --- |
| on | none | 689-851 ms | 1141-1270 ms |
| off | none | 705-721 ms | 1081-1191 ms |
| on | 4096 | 343-408 ms | 809-907 ms |
| off | 4096 | 178-226 ms | 589-678 ms (10/10 first try) |

A waiter with `settle_area` costs a frame capture and a row compare per flush while it waits.

## Alternatives

- **Use flush rectangles for `changed_rect`:** useless on Windows, where every flush is full
  screen. Kept only as the "something changed" signal.
- **PNG with a faster setting:** PNG Speed is 50 ms and 1.9 MB, still 4x slower and 7x larger
  than JPEG q85. PNG stays available (`format: "png"`) for pixel-exact checks.
- **Stream frames continuously to the client:** MCP has no streaming tool results; a
  blocking `vm_watch` with a timeout gives the same latency without a protocol extension.
  A JSON-lines CLI stream for local engines remains possible later.
- **`min_area` for the settle clock too:** `min_area` compares against the caller's last
  frame, so once the big change happened every later frame still differs from it; it cannot
  tell when the screen stopped changing. Frame-to-frame comparison can.
- **Diff in the MCP server:** that would need the full frame sent over the control socket for
  every check. The VM already holds the frame.
