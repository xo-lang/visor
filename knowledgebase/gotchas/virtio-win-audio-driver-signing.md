# Upstream `virtio-win` Lacks a WHQL-Signed `virtio-snd` Driver on Windows 11 ARM64

Status: Anticipated (2026-12-12)

## Symptom

Attempting to load community `viosnd.sys` builds on Windows 11 ARM64 with Secure Boot enabled fails driver signature verification unless `bcdedit /set testsigning on` is enabled (which weakens Secure Boot and displays the Windows Test Mode watermark).

## Cause

While upstream Red Hat `virtio-win` ISOs ship Microsoft-signed ARM64 drivers for `viogpudo`, `vioscsi`/`viostor`, `netkvm`, `balloon`, `viofs`, `viosock`, and `vioinput`, an official WHQL-signed `virtio-snd` driver has historically lagged behind the rest of the suite.

## Fix / Workaround

Do not depend on unsigned `viosnd.sys` for Stage 3 audio. Choose one of:
1. Expose a minimal **Intel HDA** PCI audio device or **USB Audio Class** device under xHCI (both use Windows 11 ARM64's built-in Microsoft-signed inbox drivers), or
2. Stream audio directly from the Windows Xo guest agent (WASAPI) over `virtio-vsock` to macOS `CoreAudio`.
