# DXMT Native SHM Shared-Texture Deferred Zero-Init Race (Missing Windows 11 WinUI 3 / Direct2D Text)

**Status:** Observed 2026-12-14

## Symptom

Under Windows 11 ARM64 with VirtIO-GPU 3D (Neptune + `libdxmt-native.dylib`), WinUI 3 / Direct2D text and glyphs intermittently disappear and remain blank:

- File Explorer tab titles (`Home`, `Desktop`), tab close `×`, new-tab `+`, CommandBar labels (`New ⌄`, `Sort ⌄`, `View ⌄`, `Details`), and Quick Access folder labels vanish while icons and classic Win32 GDI text (left navigation tree, status bar, search box) remain visible.
- Start Menu app labels (`Microsoft Edge`, `Settings`, `Photos`, `Calculator`, `Recent` entries, username, power icon) and the taskbar clock/weather vanish after redraws.
- Toggling Windows Transparency Effects forces surface recreation so some labels reappear while others stay blank.

## Cause

In `utmapp/dxmt` (`src/d3d11/d3d11_texture_device.cpp`, `#ifndef _WIN32` native SHM shared-texture branch), `CreateDeviceTextureInternal` allocated a fresh anonymous POSIX SHM linear texture via `AllocateShmLinearTexture2D()` and then called `initialize(std::move(shm_allocation))` **without flushing or waiting on `ResourceInitializer`**:

1. `Explorer.EXE` / `StartMenuExperienceHost.exe` creates shared Direct2D glyph-atlas and composition textures (`DXGI_FORMAT_A8_UNORM`, `DXGI_FORMAT_R8G8B8A8_UNORM`, `DXGI_FORMAT_B8G8R8A8_UNORM`) on one D3D11 device (Device A).
2. `initialize()` queues a deferred `initRenderTargetWithZero` GPU clear on Device A's `ResourceInitializer` queue and returns immediately without waiting.
3. A peer device or process (Direct2D's D3D11 device or `dwm.exe`) opens the shared texture via `OpenSharedResource` and renders/caches text glyphs into it on its own `MTLCommandQueue`.
4. When Device A later submits unrelated work, `ResourceInitializer::flushToWait()` executes the delayed `initRenderTargetWithZero` clear against the already-populated shared glyph atlas, wiping its contents to all zeros. Because Direct2D still believes those glyphs are cached in the atlas, every label backed by that atlas renders blank permanently.

(Upstream `3Shain/dxmt` fixed the analogous race on the Wine `_WIN32` branch in commit `7ef898c2` and enabled `D3D11_SHARED_RESOURCE_TIER_3` in `faa73e4a`.)

## Fix

Tracked in [dxmt-macos-shared-tex-init.patch](../../patches/dxmt-macos-shared-tex-init.patch) and applied by [build-virgl-deps.sh](../../scripts/build-virgl-deps.sh):

- When `pInitialData != nullptr`, call `initialize(std::move(shm_allocation))` followed immediately by `initializer.wait(initializer.flushToWait())` so initial data is committed before any peer context can open the shared texture.
- When `pInitialData == nullptr`, call `texture->rename(std::move(shm_allocation))` directly — `dxn_shm_create()` already returns OS zero-filled memory (`ftruncate`), eliminating both the race and a redundant GPU clear.
- Advertise `D3D11_SHARED_RESOURCE_TIER_3` in `MTLD3D11Inspection` (`src/d3d11/d3d11_inspection.cpp`).
- **Cross-queue `Flush()` GPU sync race (2026-12-15):** macOS native shared textures are backed by untracked POSIX SHM buffers (`WMTResourceHazardTrackingModeUntracked`). Because Metal has no implicit cross-queue synchronization across separate `MTLCommandQueue`s, an asynchronous `Flush()` on Context A (Direct2D / WinUI 3) returned before `dxmt-encode-thread` and the GPU finished writing glyphs, letting Context B (`dwm.exe`) composite and cache blank tiles (especially visible at 120 Hz). `ArgumentEncodingContext::access` now records the latest chunk sequence that wrote to any `TextureAllocationFlag::Shared` texture, and `Flush1()` drains `encoded_seq_` + `cpu_coherent` through that sequence (zero GPU stall on private rendering).
- **256-byte shared-texture row-pitch parity & macOS `ID3D12Device::OpenSharedHandle`:** `AllocateShmLinearTexture2D` aligns newly exported shared texture pitches to at least 256 bytes (`D3D12_TEXTURE_DATA_PITCH_ALIGNMENT`) to match KosmicKrisp's linear `rowPitch`, and `vkd3d-proton` implements macOS `ID3D12Device::OpenSharedHandle` for `dxn_shared_texture` handles so D3D11 ↔ D3D12 shared-texture interop works zero-copy.

## Follow-up (2026-12-15)

The fixes above did not stop intermittent text loss (still visible in UAC prompts). The remaining root cause was a different race: DXMT skipped hazard tracking on Neptune `IMMUTABLE` resources that are filled by `UpdateSubresource` after a no-init create. See [dxmt-immutable-no-initial-data-gpureadonly.md](dxmt-immutable-no-initial-data-gpureadonly.md).
