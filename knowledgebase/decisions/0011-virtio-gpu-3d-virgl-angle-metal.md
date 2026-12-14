# 0011: VirtIO-GPU 3D Acceleration via VirGL and ANGLE on Metal (Linux Guests)

- **Status:** Accepted (2026-12-14)
- **Updates:** [0004-2d-retina-desktop-scope-no-3d-gaming.md](0004-2d-retina-desktop-scope-no-3d-gaming.md) (keeps Windows 11 on 2D; adds optional hardware-accelerated 3D desktop rendering for Linux ARM64 guests)

## Context

Modern Linux Wayland compositors (GNOME Mutter, KDE Plasma `kwin_wayland`, Firefox) require OpenGL ES / OpenGL acceleration to stay responsive. Without VirtIO-GPU 3D (`VIRTIO_GPU_F_VIRGL`), Mesa falls back to `llvmpipe` software rendering on guest vCPUs, consuming 40–70% CPU for basic compositing and causing mouse/input lag.

## Decision

Implement **VirtIO-GPU 3D (VirGL)** for Linux ARM64 guests using a lean, zero-LLVM native Metal stack:

1. **Pure-Xo VirtIO-GPU 3D protocol (`virtio/gpu.xo`):**
   - Advertise `VIRTIO_GPU_F_VIRGL` (bit 0) alongside `VIRTIO_GPU_F_EDID` and `num_capsets = 2` (`VIRGL` id=1, `VIRGL2` id=2) when 3D is enabled, with 256-entry control virtqueues.
   - Implement `GET_CAPSET_INFO`, `GET_CAPSET`, `CTX_CREATE/DESTROY`, `CTX_ATTACH/DETACH_RESOURCE`, `RESOURCE_CREATE_3D`, `TRANSFER_TO/FROM_HOST_3D`, `SUBMIT_3D`, and synchronous `VIRTIO_GPU_FLAG_FENCE` completion behind a pluggable `VirglBackend` interface (100% unit-testable in pure Xo with a mock backend).
   - Keep UEFI boot (`VirtioGpuDxe`) and guests that do not negotiate `VIRTIO_GPU_F_VIRGL` on the zero-overhead C 2D surface pool; route commands to `VirglBackend` only once the guest negotiates `VIRTIO_GPU_F_VIRGL`.
   - Keep Windows 11 presets strictly on 2D (`viogpudo.sys` is a 2D KMDOD driver).

2. **Thin `dlopen`-based C shim (`hv/visor_virgl.c`) + dedicated renderer thread:**
   - Dynamically loads `libGLESv2.dylib`, `libEGL.dylib`, `libepoxy.0.dylib`, and `libvirglrenderer.1.dylib` at runtime (`Visor.app/Contents/Frameworks/`, `work/virgl/lib/`, or `VISOR_VIRGL_DIR`). If absent, Visor builds cleanly without external headers and falls back gracefully to 2D.
   - Executes all EGL, GLES3, and `virglrenderer` calls on a single dedicated `pthread` to guarantee strict EGL thread affinity across Xo's M:N scheduler.
   - Creates an ANGLE Metal `EGLDisplay` (`EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE`), shares all `virglrenderer` GLES 3.0 contexts with a root context, and resolves guest scatter-gather backing pages directly into `struct iovec` arrays via `vhv_resolve_gpa_ptr`.
   - Presents 3D scanouts zero-copy GPU-to-GPU via a double-buffered global `IOSurface` (`BGRA8`) swapchain: ANGLE Metal hardware-blits the scanout texture (`glBlitFramebuffer`, handling `VIRGL_RESOURCE_Y_0_TOP` Y-flip and RGBA-to-BGRA conversion on the GPU) into an `EGL_IOSURFACE_ANGLE` client buffer, sends only the 32-bit `IOSurfaceID` over IPC (`VUI_IOSURF_MAGIC`), and `visor-ui` wraps it in a cached `MTLTexture` to blit directly into `CAMetalDrawable` completely outside `gpu_mu`. `glReadPixels` remains only for PNG screenshots and as a fallback.

3. **Lean reproducible build (`scripts/build-virgl-deps.sh`) and app bundling:**
   - Bundles 4 arm64 dylibs (~11.2 MB total, zero LLVM, zero X11, zero Homebrew dependencies): ANGLE (`libEGL.dylib`, `libGLESv2.dylib`), macOS-EGL-patched `libepoxy.0.dylib`, and headless `libvirglrenderer.1.dylib` (`-Dplatforms= -Dvenus=false`) patched to wire `GL_ANGLE_texture_multisample` (`glTexStorage2DMultisampleANGLE` / `glGetMultisamplefvANGLE`) so Mesa exposes full OpenGL ES 3.0 / OpenGL 3.0+ with MSAA (unlocking Firefox WebRender and modern 3D apps).
   - Packaged into `Visor.app/Contents/Frameworks/` by `scripts/package-app.sh` and Developer-ID signed with Hardened Runtime by `scripts/sign-macos.sh`.

4. **Per-VM toggle:**
   - `VmConfig.gpu_3d` (default `true` for new `linux-uefi` / `linux-direct` presets, `false` for `windows11`), CLI `--gpu-3d` / `--no-gpu-3d`, and an AppKit checkbox in `ui/visor_manager.m`.

## Consequences

- Linux guests running KDE Plasma, GNOME, and WebGL/browsers use Apple Silicon's Metal GPU via Mesa `virgl` -> `virglrenderer` -> ANGLE Metal instead of CPU `llvmpipe`.
- `Visor.app` grows by ~11.2 MB (compressed ~4 MB) while keeping zero third-party runtime dependencies outside `Visor.app/Contents/Frameworks/`.
- Existing 2D VMs, Windows 11 VMs, and headless agent sandboxes remain completely unaffected.
