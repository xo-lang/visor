# 0012: VirtIO-GPU Venus (Vulkan), Host-Visible Blobs, and Windows 11 3D Path

- **Status:** Accepted (2026-12-14)
- **Updates:** [0011-virtio-gpu-3d-virgl-angle-metal.md](0011-virtio-gpu-3d-virgl-angle-metal.md)

## Context

ADR 0011 introduced VirtIO-GPU 3D (VirGL + ANGLE on Metal) for Linux ARM64 guests, giving OpenGL ES 3.0 acceleration with zero-copy `IOSurface` presentation. Two gaps remained:

1. **Linux Vulkan & OpenGL 4.6 (Zink):** VirGL over ANGLE Metal caps at OpenGL ES 3.0 and does not accelerate Vulkan (`vulkaninfo` falls back to CPU `llvmpipe`).
2. **Windows 11 ARM64 3D (`viogpu3d.sys` + Triton/Neptune + Mesa Venus):** Open-source Windows WDDM 3D drivers for VirtIO-GPU (`utmapp/viogpu-wddm`, `PCI\VEN_1AF4&DEV_1050`) require `VIRTIO_GPU_F_VIRGL`, `VIRTIO_GPU_F_RESOURCE_BLOB`, `VIRTIO_GPU_F_CONTEXT_INIT`, `CAPSET_VENUS` (`id = 4`), and a host-visible PCI Shared Memory BAR (`VIRTIO_PCI_CAP_SHARED_MEMORY_CFG`).

## Decision

Extend Visor's VirtIO-GPU 3D stack with **Venus (Vulkan 1.4 on MoltenVK)**, **VirtIO-GPU blob resources**, **per-context async ring fences**, and a **1 GiB 64-bit host-visible PCI Shared Memory BAR**:

1. **64-bit PCIe Prefetchable MMIO & Shared Memory BAR (`board/pcie.xo`, `board/fdt.xo`, `board/acpi.xo`, `hv/visor_hv.c`):**
   - Expose a 2 GiB 64-bit PCIe MMIO window at `0x0c_0000_0000 .. 0x0c_7fff_ffff` (48 GiB, safely above <= 32 GiB guest RAM and inside Apple Silicon's default 36-bit IPA range) in both FDT `ranges` (`0x03000000`, matching QEMU `virt` / EDK2 `FdtPciPcdProducerLib`) and ACPI `PCI0._CRS` (`QWordMemory` tag `0x8a`).
   - Attach a 1 GiB 64-bit prefetchable BAR2/BAR3 and `VIRTIO_PCI_CAP_SHARED_MEMORY_CFG` (type `8`, `bar = 2`, `shmid = 1` / `VIRTIO_GPU_SHM_ID_HOST_VISIBLE`) to VirtIO-GPU slot 2 when Venus is active (<= 4 GiB so Windows `DxgkCbMapMemory` maps it cleanly).
   - Request `HV_IPA_GRANULE_4KB` dynamically via `dlsym("hv_vm_config_set_ipa_granule")` on macOS 26+ (falling back cleanly to default granule on macOS 15) so 4 KiB-aligned guest blob offsets map into Apple Silicon stage-2 page tables via `hv_vm_map` / `hv_vm_unmap`.

2. **Pure-Xo VirtIO-GPU 1.2 Blobs, Context-Init, and Async Ring Fences (`virtio/gpu.xo`):**
   - Advertise `VIRTIO_GPU_F_RESOURCE_BLOB` (bit 3), `VIRTIO_GPU_F_CONTEXT_INIT` (bit 4), and `num_capsets = 3` (`VIRGL` id=1, `VIRGL2` id=2, `VENUS` id=4) when Venus is active.
   - Implement `CTX_CREATE` with `context_init`, `RESOURCE_CREATE_BLOB` (`0x010c`), `RESOURCE_MAP_BLOB` (`0x0208` -> `RESP_OK_MAP_INFO 0x1106`), `RESOURCE_UNMAP_BLOB` (`0x0209`), and `SET_SCANOUT_BLOB` (`0x010d`).
   - Defer unretired per-context ring fences (`VIRTIO_GPU_FLAG_FENCE | VIRTIO_GPU_FLAG_INFO_RING_IDX`) into `VirtioGpu.pending_fences` and drain them from an event-driven `gpu_fence_task` fiber (`hv.virgl_wait_fence_event`) so Vulkan GPU work and timeline semaphores never stall `gpu_mu` or vCPUs.

3. **In-Process Venus Render Server + Bundled `libMoltenVK.dylib` (`scripts/build-virgl-deps.sh`, `hv/visor_virgl.c`, `scripts/package-app.sh`):**
   - Build `utmapp/virglrenderer` (pinned commit) with `-Dvenus=true -Dvulkan-dload=true -Drender-server-mode=thread -Drender-server-worker=thread`, keeping the Venus render server in-process (zero extra helper daemon) while retaining our `GL_ANGLE_texture_multisample` ES 3.0 MSAA patch.
   - Bundle arm64-thinned Khronos `libMoltenVK.dylib` (~5.0 MB, zero Homebrew/third-party dependencies) into `Visor.app/Contents/Frameworks/` alongside ANGLE, `libepoxy`, and `libvirglrenderer`.
   - `hv/visor_virgl.c` initializes `virglrenderer` with `VIRGL_RENDERER_USE_GLES | VIRGL_RENDERER_VENUS | VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_ASYNC_FENCE_CB` (`cbs.version = 3`), maps blobs directly into guest SHM BAR IPA via `vhv_shm_map_ptr`, and supports linear `SET_SCANOUT_BLOB` readback from mapped SHM, guest iovecs, or exported SHM fds.

4. **Windows 11 Opt-In 3D Toggle (`ui/visor_manager.m`, `vmm/machine.xo`):**
   - Keep `gpu_3d = false` by default on new Windows 11 presets so stock `viogpudo.sys` 2D installs work unchanged, while enabling the 3D checkbox and `--gpu-3d` CLI flag for Windows 11 VMs using `viogpu3d.sys` + Triton/Neptune.

## Consequences

- Linux ARM64 guests gain hardware-accelerated Vulkan 1.4 (`Virtio-GPU Venus` on Apple Silicon Metal via MoltenVK) alongside VirGL OpenGL ES 3.0, plus host-visible blob resources.
- Windows 11 ARM64 VMs can enable full VirtIO-GPU 3D (VirGL + Venus + Blobs + 1 GiB SHM BAR) to pair with signed `viogpu3d.sys` / Mesa Venus guest drivers.
- `Visor.app` grows by ~5.0 MB (`libMoltenVK.dylib` + Venus support in `libvirglrenderer.1.dylib`) while remaining 100% self-contained, zero-LLVM, and Hardened-Runtime notarizable.

## Update (2026-12-14): KosmicKrisp Vulkan 1.4 (Zink OpenGL 4.x) and Neptune/DXMT

- **Primary Venus ICD (`libvulkan_kosmickrisp.dylib`):** Bundled Mesa's KosmicKrisp Vulkan 1.4 Metal driver (preferred over `libMoltenVK.dylib` fallback on macOS 26+) built from pinned Mesa `main` (`42359bac12dc`, which includes `geometryShader = true` from MR `!44786`) plus [mesa-kosmickrisp-macos.patch](../../patches/mesa-kosmickrisp-macos.patch) (zero Homebrew runtime dependencies, `MTLTextureType2D` linear image fix, separate `DEVICE_LOCAL` vs `HOST_VISIBLE` memory types + lazy fallback `MTLHeap` for Venus host-imported `OPTIMAL` images, and M1–M5 `R32G32B32_{SFLOAT,UINT,SINT}` uniform texel buffer emulation via `3× R32_*` Metal texture buffers + NIR lowering for `txf`/`txs`) and [mesa-kosmickrisp-xfb-mr44928.patch](../../patches/mesa-kosmickrisp-xfb-mr44928.patch) (upstream MR `!44928` implementing `VK_EXT_transform_feedback`), with `MESA_KK_EXPERIMENTAL=custom_border` enabled in `hv/visor_virgl.c`. Together with `nullDescriptor = true` and `tessellationShader = true`, this unlocks full desktop **OpenGL 4.6** and **OpenGL ES 3.2** via guest Mesa Zink over Venus on M1–M5+ while keeping zero Homebrew runtime dependencies.
- **Neptune D3D11/DXGI (`libdxmt-native.dylib`, capset 7):** Bundled `utmapp/dxmt` with [dxmt-macos-shared-tex-init.patch](../../patches/dxmt-macos-shared-tex-init.patch) for Windows 11 WDDM (`viogpu3d.sys`) hardware D3D11 acceleration.
- **Native ARM64 Direct3D 12 (`libvkd3d-proton-d3d12.dylib` + `libvkd3d-proton-d3d12core.dylib` → KosmicKrisp Metal 4, zero Rosetta):** Ported `osy/vkd3d-proton` (`neptune` branch) to native `arm64` macOS via [vkd3d-proton-macos-neptune.patch](../../patches/vkd3d-proton-macos-neptune.patch) (~4.8 MB unpacked, zero Homebrew runtime dependencies, `VISOR_NO_D3D12=1` opt-out, macOS 15 gracefully falls back to DX11-only). Key pieces:
  - [mesa-kosmickrisp-single-texel-align.patch](../../patches/mesa-kosmickrisp-single-texel-align.patch) implements `storageTexelBufferOffsetSingleTexelAlignment` and `uniformTexelBufferOffsetSingleTexelAlignment` on Apple Silicon Metal's 16-byte `MTLTextureTypeTextureBuffer` alignment by rounding the Metal buffer view offset down to 16 B and shifting texel coordinates in NIR.
  - Zero-copy POSIX SHM shared textures (`CreateSharedHandle` → `dxn_shared_texture` backed by `VK_EXT_external_memory_host`) allow D3D12 render targets to present directly into DXMT (Windows DWM) and Visor's Metal scanout with zero CPU copies; `vkd3d_open_existing_heap_from_fd` imports guest SHM blobs into `ID3D12Heap` (`VKD3D_CONFIG=require_host_import`).
  - Neptune (`virglrenderer-macos-venus-angle.patch`) loads `libvkd3d-proton-d3d12.dylib` alongside `libdxmt-native.dylib`, advertises `VIRGL_RENDERER_CAPSET_NEPTUNE_CAP_D3D12`, and routes D3D12 fence `GATE_WAIT` events through `vkd3d_event_*` (`dxn_event_kqueue`) independently of DXMT's `dxmt_event_*`.
- **Isolated Tiers 1–3 Verification (`scripts/test-3d-isolated.sh`):** Host-direct C/C++ suites in `tests/3d/` (`test_kosmickrisp.c`, `test_dxmt.cpp`, `test_angle.c`, `test_d3d12.c` + `test_d3d12_dxmt_peer.cpp` verifying DXBC PSO draw + SHM heap import + D3D12→DXMT zero-copy presentation, and `test_virgl_server.c` asserting `CAP_D3D12=1`) plus async stalled-RPC VirtIO-GPU torture tests in `virtio/virtio_test.xo`, running under `MTL_DEBUG_LAYER=1` (and optional `--asan`) inside Stage 1c of `scripts/test-3d.sh` so Metal validation, shared-texture races, mixed Neptune/Venus init, and VirtIO-GPU lock-hierarchy bugs fail in `< 10 s` without booting a VM.
