# Upstream `virtio-win` Lacks a WHQL-Signed `virtio-snd` Driver on Windows 11 ARM64

Status: Observed 2026-12-12 (resolved via pure-Xo USB Audio Class 1.0 on xHCI Port 5)

## Symptom

Attempting to load community `viosnd.sys` builds on Windows 11 ARM64 with Secure Boot enabled fails driver signature verification unless `bcdedit /set testsigning on` is enabled (which weakens Secure Boot and displays the Windows Test Mode watermark).

## Cause

While upstream Red Hat `virtio-win` ISOs ship Microsoft-signed ARM64 drivers for `viogpudo`, `vioscsi`/`viostor`, `netkvm`, `balloon`, `viofs`, `viosock`, and `vioinput`, an official WHQL-signed `virtio-snd` driver has historically lagged behind the rest of the suite.

## Fix / Workaround

Implemented a pure-Xo **USB Audio Class 1.0 (UAC1)** Full-Speed Stereo Speaker (`usb/uac1.xo`, 48 kHz 16-bit PCM, Feature Unit Mute + L/R Volume, 192 B/ms Isochronous OUT on EP1 OUT) on xHCI Port 5 (`usb/xhci.xo`), bridged directly into Visor's CoreAudio `AudioQueue` (`ui/visor_ui.m`). Windows 11 ARM64's built-in Microsoft inbox **`usbaudio.sys`** enumerates `"Visor USB Audio"` automatically with Secure Boot enabled and zero third-party drivers, while Linux guests can use either `snd-usb-audio` or `virtio-snd`.
