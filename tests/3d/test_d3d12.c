/*
 * Tier 1d host-direct native arm64 Direct3D 12 (vkd3d-proton -> KosmicKrisp Vulkan 1.4 / Metal 4)
 * isolation & D3D12 -> DXMT cross-API zero-copy presentation test.
 *
 * Tests directly against libvkd3d-proton-d3d12.dylib + libvulkan_kosmickrisp.dylib +
 * libdxmt-native.dylib (no Windows VM, no virglrenderer, zero Rosetta, zero D3DMetal):
 *   1. vkd3d_native_abi_version == DXN_ABI_VERSION, D3D12CreateDevice(FL_11_0), SM >= 6.0
 *   2. Shared linear render target (D3D12_HEAP_FLAG_SHARED | DXN_MISC_LINEAR_EXPORT):
 *      - ClearRenderTargetView #1 -> Signal -> vkd3d_event_create / poll(vkd3d_event_dup_fd)
 *      - Verify exact rendered BGRA pixels directly in exported POSIX SHM fd
 *      - Open exported dxn_shared_texture in DXMT (ID3D11Device::OpenSharedResource) and
 *        verify D3D11 DWM peer reads the exact same zero-copy pixels
 *      - ClearRenderTargetView #2 (new color) -> Signal -> verify DXMT sees updated pixels
 *   3. Zero-copy SHM heap import (vkd3d_open_existing_heap_from_fd with require_host_import):
 *      - Write pattern to POSIX SHM fd -> import as ID3D12Heap -> CreatePlacedResource ->
 *        CopyBufferRegion to readback buffer -> assert exact byte match
 *   4. vkd3d_event create / dup_fd / close lifecycle (100x) with FD-leak assertion
 *
 * Run with MTL_DEBUG_LAYER=1 to engage Apple Metal API Validation.
 */

#define COBJMACROS
#define CINTERFACE
#define INITGUID
#define WIDL_C_INLINE_WRAPPERS

#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include <vkd3d_windows.h>
#include <vkd3d_d3d12.h>
#include <vkd3d_native_shared.h>
#include <directx-native/dxn_shm.h>

#define CHECK(cond, msg, ...)                                                     \
   do {                                                                           \
      if (!(cond)) {                                                              \
         fprintf(stderr, "FAIL [%s:%d]: " msg "\n", __FILE__, __LINE__,           \
                 ##__VA_ARGS__);                                                  \
         exit(1);                                                                 \
      }                                                                           \
   } while (0)

typedef HRESULT (*PFN_D3D12CreateDevice)(IUnknown *, D3D_FEATURE_LEVEL, REFIID, void **);
typedef HRESULT (*PFN_D3D12SerializeRootSignature)(const D3D12_ROOT_SIGNATURE_DESC *,
                                                   D3D_ROOT_SIGNATURE_VERSION,
                                                   ID3DBlob **, ID3DBlob **);
typedef uint32_t (*PFN_vkd3d_abi)(void);
typedef void *(*PFN_vkd3d_evt_create)(int, int);
typedef void (*PFN_vkd3d_evt_close)(void *);
typedef int (*PFN_vkd3d_evt_dup_fd)(void *);
typedef HRESULT (*PFN_vkd3d_open_heap_fd)(void *, int, uint64_t, uint64_t,
                                          uint32_t, uint32_t, const void *, void **);

extern int dxmt_peer_verify_shared_texture(const char *dxmt_path, void *shared_handle,
                                           uint32_t width, uint32_t height,
                                           uint8_t exp_b, uint8_t exp_g,
                                           uint8_t exp_r, uint8_t exp_a);
extern int dxmt_peer_create_shared_texture(const char *dxmt_path, uint32_t width, uint32_t height,
                                           float r, float g, float b, float a,
                                           void **out_handle, void **out_owner);
extern void dxmt_peer_release_shared_texture(void *owner_ptr);

static int
count_open_fds(void)
{
   int n = 0;
   for (int fd = 0; fd < 1024; fd++) {
      if (fcntl(fd, F_GETFD) != -1)
         n++;
   }
   return n;
}

static void
wait_fence_via_event(ID3D12Fence *fence, uint64_t value,
                     PFN_vkd3d_evt_create pEvtCreate,
                     PFN_vkd3d_evt_close pEvtClose,
                     PFN_vkd3d_evt_dup_fd pEvtDup)
{
   void *evt = pEvtCreate(1, 0);
   CHECK(evt != NULL, "vkd3d_event_create failed");
   int wait_fd = pEvtDup(evt);
   CHECK(wait_fd >= 0, "vkd3d_event_dup_fd failed");
   HRESULT hr = ID3D12Fence_SetEventOnCompletion(fence, value, evt);
   CHECK(SUCCEEDED(hr), "SetEventOnCompletion(%llu) failed hr=0x%08x",
         (unsigned long long)value, (unsigned)hr);
   struct pollfd pfd = { .fd = wait_fd, .events = POLLIN };
   int prc = poll(&pfd, 1, 5000);
   CHECK(prc == 1 && (pfd.revents & POLLIN), "poll(fence=%llu) failed prc=%d",
         (unsigned long long)value, prc);
   CHECK(ID3D12Fence_GetCompletedValue(fence) >= value,
         "fence completed value %llu < %llu",
         (unsigned long long)ID3D12Fence_GetCompletedValue(fence),
         (unsigned long long)value);
   close(wait_fd);
   pEvtClose(evt);
}

int
main(int argc, char **argv)
{
   const char *lib_dir = argc > 1 ? argv[1] : "work/virgl/lib";
   char d3d12_path[512], kk_path[512], dxmt_path[512];
   snprintf(d3d12_path, sizeof(d3d12_path), "%s/libvkd3d-proton-d3d12.dylib", lib_dir);
   snprintf(kk_path, sizeof(kk_path), "%s/libvulkan_kosmickrisp.dylib", lib_dir);
   snprintf(dxmt_path, sizeof(dxmt_path), "%s/libdxmt-native.dylib", lib_dir);

   printf("==> Tier 1d: Native ARM64 D3D12 (vkd3d-proton -> KosmicKrisp) suite (%s)\n", d3d12_path);

   setenv("MESA_KK_EXPERIMENTAL", "custom_border", 0);
   setenv("VKD3D_VULKAN_LIB", kk_path, 1);
   setenv("VKD3D_CONFIG", "require_host_import", 1);
   setenv("VKD3D_SHADER_CACHE_PATH", "0", 1);
   setenv("VKD3D_DEBUG", "none", 0);
   setenv("DXMT_LOG_PATH", "none", 0);
   setenv("DXMT_LOG_LEVEL", "error", 0);

   void *h = dlopen(d3d12_path, RTLD_NOW | RTLD_LOCAL);
   CHECK(h != NULL, "dlopen(%s) failed: %s", d3d12_path, dlerror());

   PFN_vkd3d_abi pAbi = (PFN_vkd3d_abi)dlsym(h, "vkd3d_native_abi_version");
   PFN_D3D12CreateDevice pCreate = (PFN_D3D12CreateDevice)dlsym(h, "D3D12CreateDevice");
   PFN_D3D12SerializeRootSignature pSerRS =
      (PFN_D3D12SerializeRootSignature)dlsym(h, "D3D12SerializeRootSignature");
   PFN_vkd3d_evt_create pEvtCreate = (PFN_vkd3d_evt_create)dlsym(h, "vkd3d_event_create");
   PFN_vkd3d_evt_close pEvtClose = (PFN_vkd3d_evt_close)dlsym(h, "vkd3d_event_close");
   PFN_vkd3d_evt_dup_fd pEvtDup = (PFN_vkd3d_evt_dup_fd)dlsym(h, "vkd3d_event_dup_fd");
   PFN_vkd3d_open_heap_fd pOpenHeap = (PFN_vkd3d_open_heap_fd)dlsym(h, "vkd3d_open_existing_heap_from_fd");
   CHECK(pAbi && pCreate && pSerRS && pEvtCreate && pEvtClose && pEvtDup && pOpenHeap,
         "missing exported vkd3d-proton symbol");
   CHECK(pAbi() == DXN_ABI_VERSION, "vkd3d ABI %u != %u", pAbi(), DXN_ABI_VERSION);

   ID3D12Device *dev = NULL;
   HRESULT hr = pCreate(NULL, D3D_FEATURE_LEVEL_12_1, &IID_ID3D12Device, (void **)&dev);
   CHECK(SUCCEEDED(hr) && dev, "D3D12CreateDevice(FL_12_1) failed hr=0x%08x", (unsigned)hr);

   D3D12_FEATURE_DATA_SHADER_MODEL sm = { D3D_SHADER_MODEL_6_7 };
   hr = ID3D12Device_CheckFeatureSupport(dev, D3D12_FEATURE_SHADER_MODEL, &sm, sizeof(sm));
   CHECK(SUCCEEDED(hr) && sm.HighestShaderModel >= D3D_SHADER_MODEL_6_0,
         "unexpected shader model 0x%x hr=0x%08x", (unsigned)sm.HighestShaderModel, (unsigned)hr);

   D3D12_FEATURE_DATA_D3D12_OPTIONS opts;
   memset(&opts, 0, sizeof(opts));
   hr = ID3D12Device_CheckFeatureSupport(dev, D3D12_FEATURE_D3D12_OPTIONS, &opts, sizeof(opts));
   CHECK(SUCCEEDED(hr), "CheckFeatureSupport(D3D12_OPTIONS) failed hr=0x%08x", (unsigned)hr);
   CHECK(opts.ROVsSupported == TRUE, "expected ROVsSupported=TRUE (KosmicKrisp Metal ROG)");
   CHECK(opts.ConservativeRasterizationTier >= D3D12_CONSERVATIVE_RASTERIZATION_TIER_1,
         "expected ConservativeRasterizationTier >= 1, got %d", (int)opts.ConservativeRasterizationTier);
   CHECK(opts.CrossAdapterRowMajorTextureSupported == TRUE,
         "expected CrossAdapterRowMajorTextureSupported=TRUE");

   const D3D_FEATURE_LEVEL req_fls[] = {
      D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_11_1,
      D3D_FEATURE_LEVEL_12_0, D3D_FEATURE_LEVEL_12_1,
   };
   D3D12_FEATURE_DATA_FEATURE_LEVELS fl_data = {
      .NumFeatureLevels = 4,
      .pFeatureLevelsRequested = req_fls,
      .MaxSupportedFeatureLevel = 0,
   };
   hr = ID3D12Device_CheckFeatureSupport(dev, D3D12_FEATURE_FEATURE_LEVELS, &fl_data, sizeof(fl_data));
   CHECK(SUCCEEDED(hr) && fl_data.MaxSupportedFeatureLevel == D3D_FEATURE_LEVEL_12_1,
         "expected MaxSupportedFeatureLevel=0x%x, got 0x%x hr=0x%08x",
         (unsigned)D3D_FEATURE_LEVEL_12_1, (unsigned)fl_data.MaxSupportedFeatureLevel, (unsigned)hr);

   printf("  [PASS] device_caps (ABI=%u, FL_12_1, ROVs=%d, ConsRast=T%d, RowMajor=%d, ShaderModel=0x%x)\n",
          pAbi(), (int)opts.ROVsSupported, (int)opts.ConservativeRasterizationTier,
          (int)opts.CrossAdapterRowMajorTextureSupported, (unsigned)sm.HighestShaderModel);

   D3D12_COMMAND_QUEUE_DESC qdesc = { .Type = D3D12_COMMAND_LIST_TYPE_DIRECT };
   ID3D12CommandQueue *queue = NULL;
   CHECK(SUCCEEDED(ID3D12Device_CreateCommandQueue(dev, &qdesc, &IID_ID3D12CommandQueue, (void **)&queue)),
         "CreateCommandQueue failed");
   ID3D12CommandAllocator *alloc = NULL;
   CHECK(SUCCEEDED(ID3D12Device_CreateCommandAllocator(dev, D3D12_COMMAND_LIST_TYPE_DIRECT,
                                                       &IID_ID3D12CommandAllocator, (void **)&alloc)),
         "CreateCommandAllocator failed");
   ID3D12GraphicsCommandList *cmd = NULL;
   CHECK(SUCCEEDED(ID3D12Device_CreateCommandList(dev, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, alloc, NULL,
                                                  &IID_ID3D12GraphicsCommandList, (void **)&cmd)),
         "CreateCommandList failed");
   ID3D12Fence *fence = NULL;
   CHECK(SUCCEEDED(ID3D12Device_CreateFence(dev, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence)),
         "CreateFence failed");

   /* 1. Shared linear render target + ClearRenderTargetView + SHM & DXMT peer verification */
   const uint32_t W = 128, H = 128;
   D3D12_HEAP_PROPERTIES def_heap = { .Type = D3D12_HEAP_TYPE_DEFAULT };
   D3D12_RESOURCE_DESC rt_desc = {
      .Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D,
      .Width = W, .Height = H, .DepthOrArraySize = 1, .MipLevels = 1,
      .Format = DXGI_FORMAT_B8G8R8A8_UNORM,
      .SampleDesc = { 1, 0 },
      .Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN,
      .Flags = D3D12_RESOURCE_FLAG_ALLOW_RENDER_TARGET,
   };
   ID3D12Resource *rt = NULL;
   hr = ID3D12Device_CreateCommittedResource(dev, &def_heap,
                                             D3D12_HEAP_FLAG_SHARED | DXN_MISC_LINEAR_EXPORT,
                                             &rt_desc, D3D12_RESOURCE_STATE_RENDER_TARGET,
                                             NULL, &IID_ID3D12Resource, (void **)&rt);
   CHECK(SUCCEEDED(hr) && rt, "CreateCommittedResource(SHARED|LINEAR) failed hr=0x%08x", (unsigned)hr);

   HANDLE sh = NULL;
   hr = ID3D12Device_CreateSharedHandle(dev, (ID3D12DeviceChild *)rt, NULL, 0x10000000u, NULL, &sh);
   CHECK(SUCCEEDED(hr) && sh, "CreateSharedHandle failed hr=0x%08x", (unsigned)hr);
   dxn_shared_texture *sdesc = (dxn_shared_texture *)sh;
   CHECK(dxn_shared_check(sdesc, DXN_SHARED_TEXTURE_MAGIC, sizeof(*sdesc)), "bad dxn_shared_texture");
   CHECK(sdesc->fd >= 0 && sdesc->plane_count == 1 && sdesc->planes[0].pitch >= W * 4, "bad shared plane");

   D3D12_DESCRIPTOR_HEAP_DESC rtv_hd = { .Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV, .NumDescriptors = 1 };
   ID3D12DescriptorHeap *rtv_heap = NULL;
   CHECK(SUCCEEDED(ID3D12Device_CreateDescriptorHeap(dev, &rtv_hd, &IID_ID3D12DescriptorHeap, (void **)&rtv_heap)),
         "CreateDescriptorHeap failed");
   D3D12_CPU_DESCRIPTOR_HANDLE rtv_cpu = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(rtv_heap);
   ID3D12Device_CreateRenderTargetView(dev, rt, NULL, rtv_cpu);

   /* Clear #1: RGBA=(0.25, 0.50, 0.75, 1.0) -> BGRA=(191, 128, 64, 255) */
   float clear1[4] = { 0.25f, 0.50f, 0.75f, 1.0f };
   ID3D12GraphicsCommandList_ClearRenderTargetView(cmd, rtv_cpu, clear1, 0, NULL);
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(1) failed");
   ID3D12CommandList *lists[1] = { (ID3D12CommandList *)cmd };
   ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
   CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 1)), "Signal(1) failed");
   wait_fence_via_event(fence, 1, pEvtCreate, pEvtClose, pEvtDup);

   /* Verify pixels directly in exported POSIX SHM fd */
   uint8_t *rt_map = (uint8_t *)mmap(NULL, sdesc->planes[0].offset + sdesc->size,
                                     PROT_READ, MAP_SHARED, sdesc->fd, 0);
   CHECK(rt_map != MAP_FAILED, "mmap exported RT fd failed");
   for (uint32_t y = 0; y < H; y += 31) {
      const uint8_t *px = rt_map + sdesc->planes[0].offset + y * sdesc->planes[0].pitch;
      CHECK(abs((int)px[0] - 191) <= 1 && abs((int)px[1] - 128) <= 1 &&
            abs((int)px[2] - 64) <= 1 && px[3] == 255,
            "SHM pixel[0,%u] mismatch (%u,%u,%u,%u)", y, px[0], px[1], px[2], px[3]);
   }
   munmap(rt_map, sdesc->planes[0].offset + sdesc->size);

   /* Verify DXMT D3D11 peer (DWM path) imports & samples exact same pixels */
   CHECK(dxmt_peer_verify_shared_texture(dxmt_path, sh, W, H, 191, 128, 64, 255) == 0,
         "DXMT peer verification #1 failed");

   /* Clear #2: RGBA=(0.80, 0.20, 0.40, 1.0) -> BGRA=(102, 51, 204, 255) */
   CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset failed");
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, NULL)), "Cmd Reset failed");
   float clear2[4] = { 0.80f, 0.20f, 0.40f, 1.0f };
   ID3D12GraphicsCommandList_ClearRenderTargetView(cmd, rtv_cpu, clear2, 0, NULL);
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(2) failed");
   ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
   CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 2)), "Signal(2) failed");
   wait_fence_via_event(fence, 2, pEvtCreate, pEvtClose, pEvtDup);

   CHECK(dxmt_peer_verify_shared_texture(dxmt_path, sh, W, H, 102, 51, 204, 255) == 0,
         "DXMT peer verification #2 failed");
   printf("  [PASS] shared_linear_rt_to_dxmt_zero_copy (2 clears + SHM + DXMT D3D11 peer verified)\n");

   /* 1b. Real D3D12 Graphics PSO + DXBC VS/PS shader DrawInstanced -> DXMT zero-copy peer */
   static const DWORD vs_fullscreen_dxbc[] = {
      0x43425844, 0xf900d25e, 0x68bfefa7, 0xa63ac0a7, 0xa476af7a, 0x00000001, 0x0000018c, 0x00000003,
      0x0000002c, 0x00000060, 0x00000094, 0x4e475349, 0x0000002c, 0x00000001, 0x00000008, 0x00000020,
      0x00000000, 0x00000006, 0x00000001, 0x00000000, 0x00000101, 0x565f5653, 0x65747265, 0x00444978,
      0x4e47534f, 0x0000002c, 0x00000001, 0x00000008, 0x00000020, 0x00000000, 0x00000001, 0x00000003,
      0x00000000, 0x0000000f, 0x505f5653, 0x7469736f, 0x006e6f69, 0x58454853, 0x000000f0, 0x00010050,
      0x0000003c, 0x0100086a, 0x04000060, 0x00101012, 0x00000000, 0x00000006, 0x04000067, 0x001020f2,
      0x00000000, 0x00000001, 0x02000068, 0x00000001, 0x0b00008c, 0x00100012, 0x00000000, 0x00004001,
      0x00000001, 0x00004001, 0x00000001, 0x0010100a, 0x00000000, 0x00004001, 0x00000000, 0x07000001,
      0x00100042, 0x00000000, 0x0010100a, 0x00000000, 0x00004001, 0x00000002, 0x05000056, 0x00100032,
      0x00000000, 0x00100086, 0x00000000, 0x0f000032, 0x00102032, 0x00000000, 0x00100046, 0x00000000,
      0x00004002, 0x40000000, 0xc0000000, 0x00000000, 0x00000000, 0x00004002, 0xbf800000, 0x3f800000,
      0x00000000, 0x00000000, 0x08000036, 0x001020c2, 0x00000000, 0x00004002, 0x00000000, 0x00000000,
      0x00000000, 0x3f800000, 0x0100003e,
   };
   static const DWORD ps_green_dxbc[] = {
      0x43425844, 0x8a4a8140, 0x5eba8e0b, 0x714e0791, 0xb4b8eed2, 0x00000001, 0x000000d8, 0x00000003,
      0x0000002c, 0x00000060, 0x00000094, 0x4e475349, 0x0000002c, 0x00000001, 0x00000008, 0x00000020,
      0x00000000, 0x00000001, 0x00000003, 0x00000000, 0x0000000f, 0x505f5653, 0x7469736f, 0x006e6f69,
      0x4e47534f, 0x0000002c, 0x00000001, 0x00000008, 0x00000020, 0x00000000, 0x00000000, 0x00000003,
      0x00000000, 0x0000000f, 0x545f5653, 0x65677261, 0xabab0074, 0x58454853, 0x0000003c, 0x00000050,
      0x0000000f, 0x0100086a, 0x03000065, 0x001020f2, 0x00000000, 0x08000036, 0x001020f2, 0x00000000,
      0x00004002, 0x00000000, 0x3f800000, 0x00000000, 0x3f800000, 0x0100003e,
   };

   D3D12_ROOT_SIGNATURE_DESC rs_desc = { 0 };
   ID3DBlob *rs_blob = NULL, *rs_err = NULL;
   hr = pSerRS(&rs_desc, D3D_ROOT_SIGNATURE_VERSION_1_0, &rs_blob, &rs_err);
   CHECK(SUCCEEDED(hr) && rs_blob, "D3D12SerializeRootSignature failed hr=0x%08x", (unsigned)hr);
   ID3D12RootSignature *rs = NULL;
   hr = ID3D12Device_CreateRootSignature(dev, 0,
                                         ID3D10Blob_GetBufferPointer(rs_blob),
                                         ID3D10Blob_GetBufferSize(rs_blob),
                                         &IID_ID3D12RootSignature, (void **)&rs);
   CHECK(SUCCEEDED(hr) && rs, "CreateRootSignature failed hr=0x%08x", (unsigned)hr);
   ID3D10Blob_Release(rs_blob);
   if (rs_err) ID3D10Blob_Release(rs_err);

   D3D12_GRAPHICS_PIPELINE_STATE_DESC pso_desc;
   memset(&pso_desc, 0, sizeof(pso_desc));
   pso_desc.pRootSignature = rs;
   pso_desc.VS.pShaderBytecode = vs_fullscreen_dxbc;
   pso_desc.VS.BytecodeLength = sizeof(vs_fullscreen_dxbc);
   pso_desc.PS.pShaderBytecode = ps_green_dxbc;
   pso_desc.PS.BytecodeLength = sizeof(ps_green_dxbc);
   pso_desc.BlendState.RenderTarget[0].RenderTargetWriteMask = D3D12_COLOR_WRITE_ENABLE_ALL;
   pso_desc.SampleMask = UINT32_MAX;
   pso_desc.RasterizerState.FillMode = D3D12_FILL_MODE_SOLID;
   pso_desc.RasterizerState.CullMode = D3D12_CULL_MODE_NONE;
   pso_desc.PrimitiveTopologyType = D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE;
   pso_desc.NumRenderTargets = 1;
   pso_desc.RTVFormats[0] = DXGI_FORMAT_B8G8R8A8_UNORM;
   pso_desc.SampleDesc.Count = 1;

   ID3D12PipelineState *pso = NULL;
   hr = ID3D12Device_CreateGraphicsPipelineState(dev, &pso_desc, &IID_ID3D12PipelineState, (void **)&pso);
   CHECK(SUCCEEDED(hr) && pso, "CreateGraphicsPipelineState failed hr=0x%08x", (unsigned)hr);

   CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset(draw) failed");
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, pso)), "Cmd Reset(draw) failed");
   D3D12_VIEWPORT vp = { 0.0f, 0.0f, (float)W, (float)H, 0.0f, 1.0f };
   D3D12_RECT sc = { 0, 0, (LONG)W, (LONG)H };
   ID3D12GraphicsCommandList_SetGraphicsRootSignature(cmd, rs);
   ID3D12GraphicsCommandList_RSSetViewports(cmd, 1, &vp);
   ID3D12GraphicsCommandList_RSSetScissorRects(cmd, 1, &sc);
   ID3D12GraphicsCommandList_OMSetRenderTargets(cmd, 1, &rtv_cpu, FALSE, NULL);
   ID3D12GraphicsCommandList_IASetPrimitiveTopology(cmd, D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
   ID3D12GraphicsCommandList_DrawInstanced(cmd, 3, 1, 0, 0);
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(draw) failed");
   ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
   CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 10)), "Signal(draw) failed");
   wait_fence_via_event(fence, 10, pEvtCreate, pEvtClose, pEvtDup);

   /* Pure green RGBA(0,1,0,1) -> BGRA(0,255,0,255) verified through DXMT D3D11 peer */
   CHECK(dxmt_peer_verify_shared_texture(dxmt_path, sh, W, H, 0, 255, 0, 255) == 0,
         "DXMT peer verification (DXBC shader DrawInstanced) failed");
   ID3D12PipelineState_Release(pso);
   ID3D12RootSignature_Release(rs);
   printf("  [PASS] graphics_pso_dxbc_draw_to_dxmt (DXBC -> SPIR-V -> KosmicKrisp MSL -> DXMT green)\n");

   /* 1c. macOS ID3D12Device::OpenSharedHandle (D3D12 -> D3D12 AND DXMT D3D11 -> D3D12) */
   {
      /* D3D12 -> D3D12 import of the green RT handle `sh` */
      ID3D12Resource *imp12 = NULL;
      hr = ID3D12Device_OpenSharedHandle(dev, sh, &IID_ID3D12Resource, (void **)&imp12);
      CHECK(SUCCEEDED(hr) && imp12, "OpenSharedHandle(D3D12->D3D12) failed hr=0x%08x", (unsigned)hr);

      D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp12 = { 0 };
      UINT nrows12 = 0;
      UINT64 rowbytes12 = 0, total12 = 0;
      ID3D12Device_GetCopyableFootprints(dev, &rt_desc, 0, 1, 0, &fp12, &nrows12, &rowbytes12, &total12);

      D3D12_HEAP_PROPERTIES rb_hp = { .Type = D3D12_HEAP_TYPE_READBACK };
      D3D12_RESOURCE_DESC rb_desc = {
         .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER,
         .Width = total12, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1,
         .Format = DXGI_FORMAT_UNKNOWN, .SampleDesc = { 1, 0 },
         .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
      };
      ID3D12Resource *rb12 = NULL;
      CHECK(SUCCEEDED(ID3D12Device_CreateCommittedResource(dev, &rb_hp, D3D12_HEAP_FLAG_NONE,
                                                           &rb_desc, D3D12_RESOURCE_STATE_COPY_DEST,
                                                           NULL, &IID_ID3D12Resource, (void **)&rb12)),
            "CreateCommittedResource(readback imp12) failed");

      CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset(imp12) failed");
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, NULL)), "Cmd Reset(imp12) failed");
      D3D12_TEXTURE_COPY_LOCATION cl_dst12 = {
         .pResource = rb12, .Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .PlacedFootprint = fp12,
      };
      D3D12_TEXTURE_COPY_LOCATION cl_src12 = {
         .pResource = imp12, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = 0,
      };
      ID3D12GraphicsCommandList_CopyTextureRegion(cmd, &cl_dst12, 0, 0, 0, &cl_src12, NULL);
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(imp12) failed");
      ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
      CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 11)), "Signal(imp12) failed");
      wait_fence_via_event(fence, 11, pEvtCreate, pEvtClose, pEvtDup);

      void *rb_ptr = NULL;
      CHECK(SUCCEEDED(ID3D12Resource_Map(rb12, 0, NULL, &rb_ptr)) && rb_ptr, "Map(rb12) failed");
      const uint8_t *px12 = (const uint8_t *)rb_ptr + (H / 2) * fp12.Footprint.RowPitch + (W / 2) * 4;
      CHECK(px12[0] == 0 && px12[1] == 255 && px12[2] == 0 && px12[3] == 255,
            "OpenSharedHandle(D3D12->D3D12) pixel mismatch BGRA=(%u,%u,%u,%u)",
            px12[0], px12[1], px12[2], px12[3]);
      ID3D12Resource_Unmap(rb12, 0, NULL);
      ID3D12Resource_Release(rb12);
      ID3D12Resource_Release(imp12);

      /* DXMT (D3D11) -> D3D12 import on non-power-of-two 100x32 BGRA8 */
      const uint32_t DW = 100, DH = 32;
      void *d11_sh = NULL, *d11_owner = NULL;
      CHECK(dxmt_peer_create_shared_texture(dxmt_path, DW, DH, 0.40f, 0.60f, 0.80f, 1.0f,
                                            &d11_sh, &d11_owner) == 0,
            "dxmt_peer_create_shared_texture failed");
      ID3D12Resource *imp11 = NULL;
      hr = ID3D12Device_OpenSharedHandle(dev, d11_sh, &IID_ID3D12Resource, (void **)&imp11);
      CHECK(SUCCEEDED(hr) && imp11, "OpenSharedHandle(DXMT D3D11->D3D12 100x32) failed hr=0x%08x", (unsigned)hr);

      D3D12_RESOURCE_DESC d11_desc = {
         .Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D,
         .Width = DW, .Height = DH, .DepthOrArraySize = 1, .MipLevels = 1,
         .Format = DXGI_FORMAT_B8G8R8A8_UNORM, .SampleDesc = { 1, 0 },
         .Layout = D3D12_TEXTURE_LAYOUT_UNKNOWN,
      };
      D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp11 = { 0 };
      UINT nrows11 = 0;
      UINT64 rowbytes11 = 0, total11 = 0;
      ID3D12Device_GetCopyableFootprints(dev, &d11_desc, 0, 1, 0, &fp11, &nrows11, &rowbytes11, &total11);
      D3D12_RESOURCE_DESC rb11_desc = rb_desc;
      rb11_desc.Width = total11;
      ID3D12Resource *rb11 = NULL;
      CHECK(SUCCEEDED(ID3D12Device_CreateCommittedResource(dev, &rb_hp, D3D12_HEAP_FLAG_NONE,
                                                           &rb11_desc, D3D12_RESOURCE_STATE_COPY_DEST,
                                                           NULL, &IID_ID3D12Resource, (void **)&rb11)),
            "CreateCommittedResource(readback imp11) failed");

      CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset(imp11) failed");
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, NULL)), "Cmd Reset(imp11) failed");
      D3D12_TEXTURE_COPY_LOCATION cl_dst11 = {
         .pResource = rb11, .Type = D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, .PlacedFootprint = fp11,
      };
      D3D12_TEXTURE_COPY_LOCATION cl_src11 = {
         .pResource = imp11, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = 0,
      };
      ID3D12GraphicsCommandList_CopyTextureRegion(cmd, &cl_dst11, 0, 0, 0, &cl_src11, NULL);
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(imp11) failed");
      ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
      CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 12)), "Signal(imp11) failed");
      wait_fence_via_event(fence, 12, pEvtCreate, pEvtClose, pEvtDup);

      void *rb11_ptr = NULL;
      CHECK(SUCCEEDED(ID3D12Resource_Map(rb11, 0, NULL, &rb11_ptr)) && rb11_ptr, "Map(rb11) failed");
      for (uint32_t y = 0; y < DH; y += 7) {
         const uint8_t *px = (const uint8_t *)rb11_ptr + y * fp11.Footprint.RowPitch + (DW - 1) * 4;
         /* RGBA(0.40, 0.60, 0.80, 1.0) -> BGRA(204, 153, 102, 255) */
         CHECK(abs((int)px[0] - 204) <= 2 && abs((int)px[1] - 153) <= 2 &&
               abs((int)px[2] - 102) <= 2 && px[3] == 255,
               "OpenSharedHandle(DXMT->D3D12) pixel[99,%u] mismatch BGRA=(%u,%u,%u,%u)",
               y, px[0], px[1], px[2], px[3]);
      }
      ID3D12Resource_Unmap(rb11, 0, NULL);
      ID3D12Resource_Release(rb11);
      ID3D12Resource_Release(imp11);
      dxmt_peer_release_shared_texture(d11_owner);
      printf("  [PASS] open_shared_handle_interop (D3D12->D3D12 + DXMT D3D11 100x32->D3D12 zero-copy verified)\n");
   }

   /* 2. Zero-copy SHM heap import (vkd3d_open_existing_heap_from_fd + CreatePlacedResource) */
   const uint64_t heap_sz = 65536;
   int shm_fd = dxn_shm_create(heap_sz);
   CHECK(shm_fd >= 0, "dxn_shm_create failed");
   uint32_t *shm_u32 = (uint32_t *)mmap(NULL, heap_sz, PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
   CHECK(shm_u32 != MAP_FAILED, "mmap shm failed");
   for (uint32_t i = 0; i < 64; i++)
      shm_u32[i] = 0xD3120000u + i;

   ID3D12Heap *imp_heap = NULL;
   hr = pOpenHeap(dev, shm_fd, 0, heap_sz, D3D12_HEAP_TYPE_UPLOAD,
                  D3D12_HEAP_FLAG_ALLOW_ONLY_BUFFERS, &IID_ID3D12Heap, (void **)&imp_heap);
   CHECK(SUCCEEDED(hr) && imp_heap, "vkd3d_open_existing_heap_from_fd failed hr=0x%08x", (unsigned)hr);

   D3D12_RESOURCE_DESC buf_desc = {
      .Dimension = D3D12_RESOURCE_DIMENSION_BUFFER,
      .Width = 256, .Height = 1, .DepthOrArraySize = 1, .MipLevels = 1,
      .Format = DXGI_FORMAT_UNKNOWN, .SampleDesc = { 1, 0 },
      .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
   };
   ID3D12Resource *src_buf = NULL, *dst_buf = NULL;
   CHECK(SUCCEEDED(ID3D12Device_CreatePlacedResource(dev, imp_heap, 0, &buf_desc,
                                                     D3D12_RESOURCE_STATE_GENERIC_READ, NULL,
                                                     &IID_ID3D12Resource, (void **)&src_buf)),
         "CreatePlacedResource failed");
   D3D12_HEAP_PROPERTIES rb_heap = { .Type = D3D12_HEAP_TYPE_READBACK };
   CHECK(SUCCEEDED(ID3D12Device_CreateCommittedResource(dev, &rb_heap, D3D12_HEAP_FLAG_NONE,
                                                        &buf_desc, D3D12_RESOURCE_STATE_COPY_DEST,
                                                        NULL, &IID_ID3D12Resource, (void **)&dst_buf)),
         "CreateCommittedResource(READBACK) failed");

   CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset(3) failed");
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, NULL)), "Cmd Reset(3) failed");
   ID3D12GraphicsCommandList_CopyBufferRegion(cmd, dst_buf, 0, src_buf, 0, 256);
   CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(3) failed");
   ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
   CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 20)), "Signal(heap) failed");
   wait_fence_via_event(fence, 20, pEvtCreate, pEvtClose, pEvtDup);

   uint32_t *rb_ptr = NULL;
   CHECK(SUCCEEDED(ID3D12Resource_Map(dst_buf, 0, NULL, (void **)&rb_ptr)) && rb_ptr, "Map readback failed");
   for (uint32_t i = 0; i < 64; i++) {
      CHECK(rb_ptr[i] == 0xD3120000u + i, "readback[%u]=0x%08x != 0x%08x",
            i, rb_ptr[i], 0xD3120000u + i);
   }
   ID3D12Resource_Unmap(dst_buf, 0, NULL);
   printf("  [PASS] open_existing_heap_from_fd (zero-copy SHM placed buffer CopyBufferRegion)\n");

   ID3D12Resource_Release(dst_buf);
   ID3D12Resource_Release(src_buf);
   ID3D12Heap_Release(imp_heap);
   munmap(shm_u32, heap_sz);
   close(shm_fd);

   /* 2b. ROW_MAJOR 2D texture on CPU-visible CUSTOM heap (committed Map + placed SHM zero-copy) */
   {
      const uint32_t RW = 100, RH = 16; /* 100*4=400 B -> 256-aligned pitch=512 B */
      D3D12_HEAP_PROPERTIES cpu_heap = {
         .Type = D3D12_HEAP_TYPE_CUSTOM,
         .CPUPageProperty = D3D12_CPU_PAGE_PROPERTY_WRITE_BACK,
         .MemoryPoolPreference = D3D12_MEMORY_POOL_L0,
      };
      D3D12_RESOURCE_DESC rm_desc = {
         .Dimension = D3D12_RESOURCE_DIMENSION_TEXTURE2D,
         .Width = RW, .Height = RH, .DepthOrArraySize = 1, .MipLevels = 1,
         .Format = DXGI_FORMAT_R8G8B8A8_UNORM,
         .SampleDesc = { 1, 0 },
         .Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
         .Flags = D3D12_RESOURCE_FLAG_ALLOW_CROSS_ADAPTER,
      };

      D3D12_PLACED_SUBRESOURCE_FOOTPRINT fp = { 0 };
      UINT nrows = 0;
      UINT64 row_sz = 0, total_bytes = 0;
      ID3D12Device_GetCopyableFootprints(dev, &rm_desc, 0, 1, 0, &fp, &nrows, &row_sz, &total_bytes);
      CHECK(fp.Footprint.RowPitch == 512 && nrows == RH && row_sz == RW * 4,
            "unexpected ROW_MAJOR footprint pitch=%u rows=%u row_sz=%llu",
            fp.Footprint.RowPitch, nrows, (unsigned long long)row_sz);

      ID3D12Resource *rm_src = NULL, *rm_dst = NULL;
      hr = ID3D12Device_CreateCommittedResource(dev, &cpu_heap, D3D12_HEAP_FLAG_NONE,
                                                &rm_desc, D3D12_RESOURCE_STATE_COMMON,
                                                NULL, &IID_ID3D12Resource, (void **)&rm_src);
      CHECK(SUCCEEDED(hr) && rm_src, "CreateCommittedResource(ROW_MAJOR, CUSTOM CPU-visible) failed hr=0x%08x", (unsigned)hr);

      /* Also verify without ALLOW_CROSS_ADAPTER (Neptune UMD probe) */
      D3D12_RESOURCE_DESC rm_dst_desc = rm_desc;
      rm_dst_desc.Flags = D3D12_RESOURCE_FLAG_NONE;
      hr = ID3D12Device_CreateCommittedResource(dev, &cpu_heap, D3D12_HEAP_FLAG_NONE,
                                                &rm_dst_desc, D3D12_RESOURCE_STATE_COMMON,
                                                NULL, &IID_ID3D12Resource, (void **)&rm_dst);
      CHECK(SUCCEEDED(hr) && rm_dst, "CreateCommittedResource(ROW_MAJOR no cross-adapter) failed hr=0x%08x", (unsigned)hr);

      uint8_t *src_map = NULL;
      hr = ID3D12Resource_Map(rm_src, 0, NULL, (void **)&src_map);
      CHECK(SUCCEEDED(hr) && src_map, "Map(ROW_MAJOR) failed hr=0x%08x", (unsigned)hr);
      for (uint32_t y = 0; y < RH; y++) {
         uint32_t *row = (uint32_t *)(src_map + (size_t)y * fp.Footprint.RowPitch);
         for (uint32_t x = 0; x < RW; x++)
            row[x] = 0xFF000000u | ((y & 0xFFu) << 16) | ((x & 0xFFu) << 8) | ((x ^ y) & 0xFFu);
      }
      ID3D12Resource_Unmap(rm_src, 0, NULL);

      CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset(rm) failed");
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, NULL)), "Cmd Reset(rm) failed");
      D3D12_TEXTURE_COPY_LOCATION cl_dst = {
         .pResource = rm_dst, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = 0,
      };
      D3D12_TEXTURE_COPY_LOCATION cl_src = {
         .pResource = rm_src, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = 0,
      };
      ID3D12GraphicsCommandList_CopyTextureRegion(cmd, &cl_dst, 0, 0, 0, &cl_src, NULL);
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(rm) failed");
      ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
      CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 21)), "Signal(rm) failed");
      wait_fence_via_event(fence, 21, pEvtCreate, pEvtClose, pEvtDup);

      uint8_t *dst_map = NULL;
      hr = ID3D12Resource_Map(rm_dst, 0, NULL, (void **)&dst_map);
      CHECK(SUCCEEDED(hr) && dst_map, "Map(ROW_MAJOR dst) failed hr=0x%08x", (unsigned)hr);
      for (uint32_t y = 0; y < RH; y++) {
         const uint32_t *row = (const uint32_t *)(dst_map + (size_t)y * fp.Footprint.RowPitch);
         for (uint32_t x = 0; x < RW; x++) {
            uint32_t exp = 0xFF000000u | ((y & 0xFFu) << 16) | ((x & 0xFFu) << 8) | ((x ^ y) & 0xFFu);
            CHECK(row[x] == exp, "ROW_MAJOR committed pixel[%u,%u]=0x%08x != 0x%08x", x, y, row[x], exp);
         }
      }
      ID3D12Resource_Unmap(rm_dst, 0, NULL);

      /* Placed ROW_MAJOR 2D texture on imported SHM heap (zero-copy Neptune path) */
      const uint64_t t_heap_sz = 131072;
      int t_shm_fd = dxn_shm_create(t_heap_sz);
      CHECK(t_shm_fd >= 0, "dxn_shm_create(tex) failed");
      uint8_t *t_shm = (uint8_t *)mmap(NULL, t_heap_sz, PROT_READ | PROT_WRITE, MAP_SHARED, t_shm_fd, 0);
      CHECK(t_shm != MAP_FAILED, "mmap(tex shm) failed");
      memset(t_shm, 0, t_heap_sz);

      ID3D12Heap *tex_heap = NULL;
      hr = pOpenHeap(dev, t_shm_fd, 0, t_heap_sz, D3D12_HEAP_TYPE_CUSTOM,
                     D3D12_HEAP_FLAG_NONE, &IID_ID3D12Heap, (void **)&tex_heap);
      CHECK(SUCCEEDED(hr) && tex_heap, "open_existing_heap_from_fd(CUSTOM) failed hr=0x%08x", (unsigned)hr);

      ID3D12Resource *placed_rm = NULL;
      hr = ID3D12Device_CreatePlacedResource(dev, tex_heap, 0, &rm_dst_desc,
                                             D3D12_RESOURCE_STATE_COMMON, NULL,
                                             &IID_ID3D12Resource, (void **)&placed_rm);
      CHECK(SUCCEEDED(hr) && placed_rm, "CreatePlacedResource(ROW_MAJOR on SHM heap) failed hr=0x%08x", (unsigned)hr);

      CHECK(SUCCEEDED(ID3D12CommandAllocator_Reset(alloc)), "Alloc Reset(rm2) failed");
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Reset(cmd, alloc, NULL)), "Cmd Reset(rm2) failed");
      D3D12_TEXTURE_COPY_LOCATION cl_placed = {
         .pResource = placed_rm, .Type = D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX, .SubresourceIndex = 0,
      };
      ID3D12GraphicsCommandList_CopyTextureRegion(cmd, &cl_placed, 0, 0, 0, &cl_src, NULL);
      CHECK(SUCCEEDED(ID3D12GraphicsCommandList_Close(cmd)), "Close(rm2) failed");
      ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
      CHECK(SUCCEEDED(ID3D12CommandQueue_Signal(queue, fence, 22)), "Signal(rm2) failed");
      wait_fence_via_event(fence, 22, pEvtCreate, pEvtClose, pEvtDup);

      for (uint32_t y = 0; y < RH; y++) {
         const uint32_t *row = (const uint32_t *)(t_shm + (size_t)y * fp.Footprint.RowPitch);
         for (uint32_t x = 0; x < RW; x++) {
            uint32_t exp = 0xFF000000u | ((y & 0xFFu) << 16) | ((x & 0xFFu) << 8) | ((x ^ y) & 0xFFu);
            CHECK(row[x] == exp, "ROW_MAJOR placed SHM pixel[%u,%u]=0x%08x != 0x%08x", x, y, row[x], exp);
         }
      }

      ID3D12Resource_Release(placed_rm);
      ID3D12Heap_Release(tex_heap);
      munmap(t_shm, t_heap_sz);
      close(t_shm_fd);
      ID3D12Resource_Release(rm_dst);
      ID3D12Resource_Release(rm_src);
      printf("  [PASS] row_major_cpu_visible_texture (100x16 pitch=512 committed Map + placed SHM zero-copy verified)\n");
   }

   /* 3. Event FD leak stress (100x create/dup/close) */
   int fds_before = count_open_fds();
   for (int i = 0; i < 100; i++) {
      void *ev = pEvtCreate(1, 0);
      CHECK(ev != NULL, "event_create(%d) failed", i);
      int fd = pEvtDup(ev);
      CHECK(fd >= 0, "event_dup_fd(%d) failed", i);
      close(fd);
      pEvtClose(ev);
   }
   int fds_after = count_open_fds();
   CHECK(fds_after <= fds_before + 2, "FD leak in vkd3d_event loop: before=%d after=%d",
         fds_before, fds_after);
   printf("  [PASS] vkd3d_event_fd_lifecycle (100 iterations, fds %d -> %d)\n",
          fds_before, fds_after);

   ID3D12DescriptorHeap_Release(rtv_heap);
   ID3D12Resource_Release(rt);
   ID3D12Fence_Release(fence);
   ID3D12GraphicsCommandList_Release(cmd);
   ID3D12CommandAllocator_Release(alloc);
   ID3D12CommandQueue_Release(queue);
   ID3D12Device_Release(dev);

   printf("==> Tier 1d: Native ARM64 D3D12 suite PASSED\n");
   return 0;
}
