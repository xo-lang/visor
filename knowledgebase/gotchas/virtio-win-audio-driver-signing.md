# Upstream `virtio-win` Lacks a WHQL-Signed `virtio-snd` Driver on Windows 11 ARM64

Status: Observed 2026-12-12 (resolved via pure-Xo USB Audio Class 1.0 on xHCI Port 5)

## Symptom

Attempting to load community `viosnd.sys` builds on Windows 11 ARM64 with Secure Boot enabled fails driver signature verification unless `bcdedit /set testsigning on` is enabled (which weakens Secure Boot and displays the Windows Test Mode watermark).

## Cause

While upstream Red Hat `virtio-win` ISOs ship Microsoft-signed ARM64 drivers for `viogpudo`, `vioscsi`/`viostor`, `netkvm`, `balloon`, `viofs`, `viosock`, and `vioinput`, an official WHQL-signed `virtio-snd` driver has historically lagged behind the rest of the suite.

## Fix / Workaround

Implemented a pure-Xo **USB Audio Class 1.0 (UAC1)** Full-Speed Stereo Speaker (`usb/uac1.xo`, 48 kHz 16-bit PCM, Feature Unit Mute + L/R Volume with Q15 dB attenuation, 192 B/ms Isochronous OUT on EP1 OUT) on xHCI Port 5 (`usb/xhci.xo`), bridged directly into Visor's CoreAudio HAL **`AudioUnit`** (`kAudioUnitSubType_DefaultOutput`) pull-callback with a 128 KiB circular ring buffer (`ui/visor_ui.m`). Windows 11 ARM64's built-in Microsoft inbox **`usbaudio.sys`** enumerates `"Visor USB Audio"` automatically with Secure Boot enabled and zero third-party drivers, while Linux guests can use either `snd-usb-audio` or `virtio-snd`.

**Isochronous `FrameID` pacing, pre-open, and `IDT=1` notes (2026-12-13):**
- Windows `USBXHCI.SYS` schedules Isochronous OUT TRBs with `SIA=0` and explicit 11-bit `FrameID`s ~5 ms ahead of `MFINDEX`, and sends Feature Unit `SET_CUR` (Mute/Volume) control payloads using xHCI Immediate Data (`IDT=1`, bit 6 of `TRB_DATA.ctrl`).
- Lazily opening CoreAudio on the first PCM chunk blocked the VMM loop for ~157 ms, causing `MFINDEX` to jump past the queued `FrameID`s and making `usbaudio.sys` abort after 30 ms of lead-in silence (`peak = 7`). Pre-opening the CoreAudio HAL `AudioUnit` at VM startup, gating `TRB_ISOCH` execution on `(cur_frame + 0x800 - frame_id) & 0x7ff < 1024`, decoding `TRB_DATA` `IDT=1`, clearing/stopping EP1 OUT on `TRB_CONFIG_EP` drop / `TRB_STOP_EP`, and ticking at 4 ms while `audio_alt_setting != 0` eliminated the stall.
- Replacing `AudioQueue` with CoreAudio HAL `AudioUnit` + 128 KiB ring buffer (24 ms pre-roll, automatic silence when idle) removes underrun glitches and idle stalls across long pauses. Verified live on Windows 11 ARM64 with back-to-back `tada.wav` playback (`3,320` consecutive frames / `637,440 B` at exact 1.00x real-time, peak sample `5,640`, clean `Alt 1 -> Alt 0` close).

**macOS Finder `-50` on relative `--share` paths (`ui/visor_ui.m`):** `vui_open_url` previously checked only `url[0] == '/'` to distinguish filesystem paths from URLs, so relative `--share` directories (such as `work/share_src`) were passed to `[NSURL URLWithString:]` and triggered Finder error `-50` (`paramErr`). `vui_open_url` now checks for `"://"` and resolves all non-URL paths with `realpath()` before constructing `[NSURL fileURLWithPath:]`.
