# ADR 0007: Modern VirtIO-SND + Thin CoreAudio `AudioQueue` Output Shim

- **Status:** Accepted (2026-12-12)
- **Context:** Stage 3 requires low-latency stereo PCM audio playback from Windows 11 ARM64 and Linux ARM64 guests to macOS without pulling in a full Intel HDA codec emulator or bloating Objective-C/C glue code.
- **Decision:**
  - Implement a Modern **VirtIO-SND** device (OASIS VirtIO 1.2 Section 5.14, Device ID `25` / PCI `0x1059`, slot `00:0B.0`) in pure Xo (`virtio/snd.xo`) exposing 1 stereo S16LE playback stream (`44.1 kHz` / `48 kHz`) over a structural `AudioSink` interface.
  - Keep host macOS audio output to a thin ~100-line non-blocking `AudioToolbox` `AudioQueue` ring buffer (`vui_audio_open`, `vui_audio_write`, `vui_audio_close`) inside `ui/visor_ui.m`, linked into `libvisorui.dylib` via `-framework AudioToolbox`.
  - Default audio enabled in `--gui` mode (overrideable via `--audio` / `--no-audio`); saturated CoreAudio queues drop excess frames rather than blocking vCPU threads.
- **Consequences:**
  - All VirtIO-SND controlq (`PCM_INFO`, `CHMAP_INFO`, `PCM_SET_PARAMS`, `PCM_PREPARE`, `PCM_START`, `PCM_STOP`, `PCM_RELEASE`) and `txq` PCM streaming logic is memory-safe, pure Xo, and directly unit-testable with a fake `AudioSink` (`virtio/virtio_test.xo`).
  - Works with Linux mainline `virtio_snd` and Red Hat's `virtio-win` VirtIO-SND drivers.
- **Alternatives Considered:**
  - *Intel HDA emulation:* Complex multi-register CORB/RIRB/BDL state machine with no advantage over VirtIO-SND once `virtio-win` is installed.
  - *WASAPI-over-`virtio-vsock`:* Requires the guest agent running before any audio works and adds JSON/stream framing overhead; still possible as an optional fallback later if needed.
