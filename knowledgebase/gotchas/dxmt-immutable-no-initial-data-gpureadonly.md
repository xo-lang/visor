# DXMT `GpuReadonly` on Neptune IMMUTABLE Resources Races Their Upload (Blank UAC / WinUI Text and Fills)

**Status:** Observed 2026-12-15

## Symptom

Windows 11 ARM64 guest with VirtIO-GPU 3D (Neptune D3D11 on DXMT):

- About 10 to 35% of User Account Control prompts open with the question text ("Do you want to allow this app..."), app name, publisher line, and the grey header/footer fills all missing. The app icon, the dialog title, and the Yes/No buttons still render.
- The dialog never recovers (still blank after 6 s and after hovering), because DWM composes the static content once.
- Same class of failure as the earlier File Explorer / Start Menu text loss: every DirectComposition text run and solid-colour fill disappears together.
- Happens at 60 Hz too; it is not a 120 Hz pacing issue.

## Cause

DirectComposition seeds each shared surface atlas with a **1x1 opaque white swatch** at texel (0,0). DWM samples that swatch, tinted, for every text run and solid-colour fill of the app's visual tree.

`consent.exe` creates the swatch as a `D3D11_USAGE_IMMUTABLE` 1x1 `B8G8R8A8_UNORM` texture and immediately calls `CopySubresourceRegion` into the shared 704x320 atlas. Neptune cannot serialize `pInitialData` (`npt_protocol_host_id3d11device.h`: "D3D11_SUBRESOURCE_DATA is not serializable"), so on the host the guest driver issues:

1. `CreateTexture2D(IMMUTABLE, pInitialData = NULL)`
2. `UpdateSubresource(swatch, 0xffffffff)` (illegal on real D3D11, but how Neptune delivers initial data)
3. `CopySubresourceRegion(atlas @ (0,0), swatch)`

DXMT marks every `IMMUTABLE` allocation `TextureAllocationFlag::GpuReadonly` (and `BufferAllocationFlag::GpuReadonly` for buffers). `ArgumentEncodingContext::access()` skips all fence tracking for `GpuReadonly`, on the assumption that the contents never change after creation. The `UpdateSubresource` blit and the `CopySubresourceRegion` blit then land in separate, **untracked** Metal blit encoders with no `MTLFence` between them. The GPU overlaps them, and the copy reads the swatch before the upload lands, writing `(0,0,0,0)` into atlas texel (0,0). DWM then tints a transparent texel, so all text and fills vanish.

How it was pinned down (in a disposable APFS clone of the Windows VM, driven through Visor's control socket with 30 to 60 UAC prompts per build):

- Waiting for the GPU after every DXMT command buffer (`cpu_coherent.wait`) did **not** help: the race is inside one command buffer.
- Host-side shared-texture tracing showed identical create/import/write/read ordering between good and blank prompts.
- Content hashes of the surfaces DWM read differed only in the 704x320 BGRA atlas: 3606 vs 3602 nonzero bytes. A raw dump diff showed exactly one texel: (0,0) = `ff ff ff ff` (good) vs `00 00 00 00` (blank).
- API logging showed that texel is written only by the 1x1 IMMUTABLE swatch copy, whose data (`ffffffff`) arrives via `UpdateSubresource` after a no-init create.

## Fix

[`patches/dxmt-macos-immutable-upload-tracking.patch`](../../patches/dxmt-macos-immutable-upload-tracking.patch) (applied by `scripts/build-virgl-deps.sh`): set `GpuReadonly` only when `Usage == IMMUTABLE && pInitialData != nullptr`, in `d3d11_texture_device.cpp`, `d3d11_texture_linear.cpp`, and `d3d11_buffer.cpp`, and never on the macOS shared-memory path (`d3d11_texture_shared_native.cpp`), where peers can also write the surface. An immutable resource created without initial data can only be filled later on the GPU timeline, so it keeps normal hazard tracking. Under Neptune this applies to every IMMUTABLE resource, which also covers immutable vertex/index/constant buffers initialized the same way.

Verified: 0 blank of 60 and 0 of 40 UAC prompts (official build), versus 10 to 35% blank before. Regression test `immutable_update_then_copy` in `tests/3d/test_dxmt.cpp` (48 swatches per command buffer interleaved with large uploads) reads `0x00000000` on the unfixed library every run and passes on the fixed one.

## Notes

- Any host D3D path that relies on `pInitialData` for correctness or ordering is suspect under Neptune, because the guest always sends `NULL` and uploads afterwards.
- The earlier `dxmt-shared-texture-init-race.md` fixes (shared zero-init race, `Flush()` drain) were real but did not cover this; that is why text loss kept coming back intermittently.
