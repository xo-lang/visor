# Computer use: the guest cursor hides what it clicked, and a short settle ends mid-animation

**Observed 2026-12-18** (Windows 11 ARM64 guest, 2D virtio-gpu, 1440x900, Visor v0.3.73;
driven by a local Gemma 4 E4B loop through `visor vm ctl`, see ADR 0027).

## Symptom

- A loop that clicked the Start button, pressed Escape and looked again found the button 5/5
  times and then 0/5 times in a later run of the same loop: the model answered with other
  taskbar icons only.
- With `WaitScreen` `settle_ms` 20, every "is the Start menu open?" check after the click said
  no, although the click had worked. With `settle_ms` 40 the check said yes on frames where
  the menu was still sliding up (half drawn), 3 of 6 times.

## Cause

- The guest draws its own cursor into the framebuffer, so screenshots include it. After a
  click the arrow sits on the button it clicked, and Windows keeps the button in its hover
  state. Arrow plus hover highlight was enough for the model to stop recognizing the button.
  Escape does not move the cursor, so every later look saw the same thing.
- Windows animates the Start menu for ~600-700 ms after the click. Its frames come at a pace
  where a 20 ms quiet spell happens 60-115 ms in (the menu not yet visible), and a 40 ms one
  happens 170-350 ms in (part way up). 80 ms waited out the animation in 12 of 12 trials
  (670-710 ms); 150 ms took ~40 ms longer.

## Fix / workaround

- Park the cursor away from targets (`MouseMove` to `x` 32000, `y` 11000 in `abs` units: the
  right edge, a third down) before reading the screen. Park it right after the post-click
  frame is taken, so the hover fade ends while the model reads that frame.
- Use `settle_ms` >= 80 for Windows UI. When a check after a short settle says "not yet",
  wait for a longer quiet spell (300 ms) and look again before calling the click a miss.
  With that recheck, `settle_ms` 20 went from 1/6 to 6/6 trials.

- Most of the wait after a click is not the result: with animations off the Start menu is
  drawn 125 ms after the click, and the Start icon's own press animation (24x24 px) plus the
  search caret kept any quiet spell from starting until ~520 ms. `WaitScreen`'s
  `settle_area` (ADR 0027 revision) counts only changes of that many pixels; 4096 ended the
  wait ~200 ms after the click. Count changed pixels, not a bounding box: the pointer moving
  from its parked corner plus the icon's press state made one box over half the screen.

- A settle can end before content arrives: the Search panel's frame was drawn (a big
  change) at 95 ms and stayed blank long enough for an 80 ms quiet spell, so the frame
  returned at 180 ms was an empty panel. Confirm the result, and look again after a longer
  quiet spell when the confirmation says no (File Explorer's window took 654 ms to appear
  and needed that second look).

Implemented in the llm repo's `engine/metal/vm_drive.xo` (`bin/metal vm-drive`).
