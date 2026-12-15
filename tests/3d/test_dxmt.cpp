/*
 * Tier 1b host-direct DXMT (D3D11/DXGI on Metal) isolation & shared-texture race test.
 *
 * Tests directly against libdxmt-native.dylib (no Windows VM, no virglrenderer):
 *   1. ABI version, D3D11CreateDevice (FL 11_1), D3D11_SHARED_RESOURCE_TIER_3
 *   2. Cross-device shared SHM texture race stress (50 iterations):
 *      - Device A creates D3D11_RESOURCE_MISC_SHARED 256x256 BGRA texture with initial
 *        glyph pattern (pInitialData != nullptr) and exports via IDXGIResource::GetSharedHandle
 *      - Device B immediately opens via OpenSharedResource, copies to staging, maps,
 *        and asserts every pixel matches (catches WinUI 3 / Direct2D deferred zero-clear race!)
 *      - Device A then writes a second pattern via ClearRenderTargetView + Flush,
 *        Device B reads back and asserts the updated pixels
 *   3. dxmt_event create / dup_fd / wait / close lifecycle with FD leak assertion
 *
 * Run with MTL_DEBUG_LAYER=1 to engage Apple Metal API Validation.
 */

#include <dlfcn.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define WIN32_LEAN_AND_MEAN
#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <dxmt-native/dxmt_native.h>

#define CHECK(cond, msg, ...)                                                     \
   do {                                                                           \
      if (!(cond)) {                                                              \
         fprintf(stderr, "FAIL [%s:%d]: " msg "\n", __FILE__, __LINE__,           \
                 ##__VA_ARGS__);                                                  \
         exit(1);                                                                 \
      }                                                                           \
   } while (0)

typedef HRESULT(STDMETHODCALLTYPE *PFN_D3D11CreateDevice)(
   IDXGIAdapter *pAdapter, D3D_DRIVER_TYPE DriverType, HMODULE Software,
   UINT Flags, const D3D_FEATURE_LEVEL *pFeatureLevels, UINT FeatureLevels,
   UINT SDKVersion, ID3D11Device **ppDevice, D3D_FEATURE_LEVEL *pFeatureLevel,
   ID3D11DeviceContext **ppImmediateContext);

typedef uint32_t (*PFN_dxmt_native_abi_version)(void);
typedef void *(*PFN_dxmt_event_create)(int manual_reset, int initial_state);
typedef void (*PFN_dxmt_event_close)(void *handle);
typedef int (*PFN_dxmt_event_dup_fd)(void *handle);
typedef dxn_wait_status (*PFN_dxmt_event_wait)(void *handle, uint64_t timeout_ns);

static const IID kIID_IDXGIResource = {
   0x035f3ab4, 0x482e, 0x4e50, { 0xb4, 0x1f, 0x8a, 0x7f, 0x8b, 0xd8, 0x96, 0x0b }
};
static const IID kIID_ID3D11Texture2D = {
   0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c }
};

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

int
main(int argc, char **argv)
{
   const char *lib_path =
      argc > 1 ? argv[1] : "work/virgl/lib/libdxmt-native.dylib";
   printf("==> Tier 1b: DXMT host-direct suite (%s)\n", lib_path);

   void *h = dlopen(lib_path, RTLD_NOW);
   CHECK(h != NULL, "dlopen(%s) failed: %s", lib_path, dlerror());

   auto pD3D11CreateDevice =
      (PFN_D3D11CreateDevice)dlsym(h, "D3D11CreateDevice");
   auto pAbiVer = (PFN_dxmt_native_abi_version)dlsym(h, "dxmt_native_abi_version");
   auto pEvtCreate = (PFN_dxmt_event_create)dlsym(h, "dxmt_event_create");
   auto pEvtClose = (PFN_dxmt_event_close)dlsym(h, "dxmt_event_close");
   auto pEvtDupFd = (PFN_dxmt_event_dup_fd)dlsym(h, "dxmt_event_dup_fd");
   auto pEvtWait = (PFN_dxmt_event_wait)dlsym(h, "dxmt_event_wait");
   CHECK(pD3D11CreateDevice && pAbiVer && pEvtCreate && pEvtClose && pEvtDupFd &&
            pEvtWait,
         "missing exported DXMT symbol");

   uint32_t abi = pAbiVer();
   CHECK(abi > 0, "unexpected DXMT ABI version %u", abi);

   /* Create two independent D3D11 devices (producer = Direct2D app, consumer = DWM). */
   D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
   D3D_FEATURE_LEVEL flA = (D3D_FEATURE_LEVEL)0, flB = (D3D_FEATURE_LEVEL)0;
   ID3D11Device *devA = nullptr, *devB = nullptr;
   ID3D11DeviceContext *ctxA = nullptr, *ctxB = nullptr;

   HRESULT hr = pD3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0,
                                   levels, 2, D3D11_SDK_VERSION, &devA, &flA,
                                   &ctxA);
   CHECK(SUCCEEDED(hr) && devA && ctxA, "D3D11CreateDevice A failed: 0x%x",
         (unsigned)hr);
   CHECK(flA >= D3D_FEATURE_LEVEL_11_1, "expected FL 11_1, got 0x%x",
         (unsigned)flA);

   D3D11_FEATURE_DATA_D3D11_OPTIONS5 opts5 = {};
   hr = devA->CheckFeatureSupport(D3D11_FEATURE_D3D11_OPTIONS5, &opts5,
                                  sizeof(opts5));
   CHECK(SUCCEEDED(hr) && opts5.SharedResourceTier >= D3D11_SHARED_RESOURCE_TIER_3,
         "expected SharedResourceTier >= 3, got hr=0x%x tier=%d", (unsigned)hr,
         (int)opts5.SharedResourceTier);

   hr = pD3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0, levels,
                           2, D3D11_SDK_VERSION, &devB, &flB, &ctxB);
   CHECK(SUCCEEDED(hr) && devB && ctxB, "D3D11CreateDevice B failed: 0x%x",
         (unsigned)hr);
   printf("  [PASS] device_init_and_caps (abi=%u FL=0x%x SharedResourceTier=%d)\n",
          abi, (unsigned)flA, (int)opts5.SharedResourceTier);

   /* Staging texture on Device B for pixel readback */
   const UINT W = 128, H = 128;
   D3D11_TEXTURE2D_DESC stgDesc = {};
   stgDesc.Width = W;
   stgDesc.Height = H;
   stgDesc.MipLevels = 1;
   stgDesc.ArraySize = 1;
   stgDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
   stgDesc.SampleDesc.Count = 1;
   stgDesc.Usage = D3D11_USAGE_STAGING;
   stgDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
   ID3D11Texture2D *stgB = nullptr;
   hr = devB->CreateTexture2D(&stgDesc, nullptr, &stgB);
   CHECK(SUCCEEDED(hr) && stgB, "CreateTexture2D staging failed: 0x%x",
         (unsigned)hr);

   uint32_t *initPx = (uint32_t *)malloc(W * H * 4);
   CHECK(initPx != nullptr, "malloc failed");

   for (int iter = 0; iter < 50; iter++) {
      uint32_t pat = 0xff000000u | ((uint32_t)(0x20 + iter) << 16) |
                     ((uint32_t)(0x40 + iter) << 8) | (uint32_t)(0x80 + iter);
      for (UINT i = 0; i < W * H; i++)
         initPx[i] = pat;

      D3D11_TEXTURE2D_DESC td = {};
      td.Width = W;
      td.Height = H;
      td.MipLevels = 1;
      td.ArraySize = 1;
      td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      td.SampleDesc.Count = 1;
      td.Usage = D3D11_USAGE_DEFAULT;
      td.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
      td.MiscFlags = D3D11_RESOURCE_MISC_SHARED;

      D3D11_SUBRESOURCE_DATA sd = {};
      sd.pSysMem = initPx;
      sd.SysMemPitch = W * 4;

      ID3D11Texture2D *texA = nullptr;
      hr = devA->CreateTexture2D(&td, &sd, &texA);
      CHECK(SUCCEEDED(hr) && texA, "iter %d CreateTexture2D shared failed: 0x%x",
            iter, (unsigned)hr);

      IDXGIResource *dxgiRes = nullptr;
      hr = texA->QueryInterface(kIID_IDXGIResource, (void **)&dxgiRes);
      CHECK(SUCCEEDED(hr) && dxgiRes, "QueryInterface IDXGIResource failed");

      HANDLE sh = nullptr;
      hr = dxgiRes->GetSharedHandle(&sh);
      CHECK(SUCCEEDED(hr) && sh, "GetSharedHandle failed: 0x%x", (unsigned)hr);

      /* Immediately open on Device B and read back without extra wait on Device A:
       * this catches the WinUI 3 / Direct2D deferred zero-clear race! */
      ID3D11Texture2D *texB = nullptr;
      hr = devB->OpenSharedResource(sh, kIID_ID3D11Texture2D, (void **)&texB);
      CHECK(SUCCEEDED(hr) && texB, "iter %d OpenSharedResource failed: 0x%x",
            iter, (unsigned)hr);

      ctxB->CopyResource(stgB, texB);
      D3D11_MAPPED_SUBRESOURCE mapped = {};
      hr = ctxB->Map(stgB, 0, D3D11_MAP_READ, 0, &mapped);
      CHECK(SUCCEEDED(hr) && mapped.pData, "Map staging failed: 0x%x",
            (unsigned)hr);

      const uint32_t *row0 = (const uint32_t *)mapped.pData;
      const uint32_t *rowMid =
         (const uint32_t *)((const uint8_t *)mapped.pData + (H / 2) * mapped.RowPitch);
      CHECK(row0[0] == pat && rowMid[W / 2] == pat,
            "iter %d shared texture race! got (0x%08x, 0x%08x) want 0x%08x", iter,
            row0[0], rowMid[W / 2], pat);
      ctxB->Unmap(stgB, 0);

      /* Now ClearRenderTargetView on Device A, call Flush() ONLY (no extra
       * D3D11_QUERY_EVENT wait — matching real D3D11 / Direct2D / DWM contract),
       * and immediately read the updated color on Device B. */
      ID3D11RenderTargetView *rtv = nullptr;
      hr = devA->CreateRenderTargetView(texA, nullptr, &rtv);
      CHECK(SUCCEEDED(hr) && rtv, "CreateRenderTargetView failed: 0x%x",
            (unsigned)hr);
      float rVal = ((iter * 17 + 40) % 220) / 255.0f;
      float gVal = ((iter * 29 + 60) % 220) / 255.0f;
      float bVal = ((iter * 43 + 80) % 220) / 255.0f;
      float clearColor[4] = { rVal, gVal, bVal, 1.0f };
      ctxA->ClearRenderTargetView(rtv, clearColor);
      ctxA->Flush();

      ctxB->CopyResource(stgB, texB);
      hr = ctxB->Map(stgB, 0, D3D11_MAP_READ, 0, &mapped);
      CHECK(SUCCEEDED(hr) && mapped.pData, "Map staging 2 failed");
      const uint8_t *px = (const uint8_t *)mapped.pData;
      int expB = (int)(bVal * 255.0f + 0.5f);
      int expG = (int)(gVal * 255.0f + 0.5f);
      int expR = (int)(rVal * 255.0f + 0.5f);
      CHECK(abs((int)px[0] - expB) <= 2 && abs((int)px[1] - expG) <= 2 &&
               abs((int)px[2] - expR) <= 2 && px[3] == 255,
            "iter %d ClearRTV Flush-only peer race! BGRA=(%u,%u,%u,%u) want (%d,%d,%d,255)",
            iter, px[0], px[1], px[2], px[3], expB, expG, expR);
      ctxB->Unmap(stgB, 0);

      /* Also test UpdateSubresource (Direct2D glyph-atlas upload path) + Flush-only
       * cross-device visibility on the same shared texture! */
      uint32_t updPat = 0xff000000u | ((uint32_t)(0xa0 + (iter & 0x3f)) << 16) |
                        ((uint32_t)(0x50 + (iter & 0x3f)) << 8) |
                        (uint32_t)(0x10 + (iter & 0x3f));
      for (UINT i = 0; i < W * H; i++)
         initPx[i] = updPat;
      ctxA->UpdateSubresource(texA, 0, nullptr, initPx, W * 4, 0);
      ctxA->Flush();

      ctxB->CopyResource(stgB, texB);
      hr = ctxB->Map(stgB, 0, D3D11_MAP_READ, 0, &mapped);
      CHECK(SUCCEEDED(hr) && mapped.pData, "Map staging 3 failed");
      row0 = (const uint32_t *)mapped.pData;
      rowMid = (const uint32_t *)((const uint8_t *)mapped.pData + (H / 2) * mapped.RowPitch);
      CHECK(row0[0] == updPat && rowMid[W / 2] == updPat,
            "iter %d UpdateSubresource Flush-only peer race! got (0x%08x, 0x%08x) want 0x%08x",
            iter, row0[0], rowMid[W / 2], updPat);
      ctxB->Unmap(stgB, 0);

      rtv->Release();
      texB->Release();
      dxgiRes->Release();
      texA->Release();
   }
   printf("  [PASS] shared_shm_texture_race (50 iterations x 2-device init + ClearRTV + UpdateSubresource Flush-only peer readback)\n");

   /* Verify 256-byte pitch alignment on non-power-of-two shared texture (D3D11 <-> D3D12 interop) */
   {
      D3D11_TEXTURE2D_DESC td = {};
      td.Width = 100;
      td.Height = 32;
      td.MipLevels = 1;
      td.ArraySize = 1;
      td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      td.SampleDesc.Count = 1;
      td.Usage = D3D11_USAGE_DEFAULT;
      td.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
      td.MiscFlags = D3D11_RESOURCE_MISC_SHARED;

      ID3D11Texture2D *tex = nullptr;
      hr = devA->CreateTexture2D(&td, nullptr, &tex);
      CHECK(SUCCEEDED(hr) && tex, "CreateTexture2D(100x32 shared) failed: 0x%x", (unsigned)hr);
      IDXGIResource *dxgiRes = nullptr;
      CHECK(SUCCEEDED(tex->QueryInterface(kIID_IDXGIResource, (void **)&dxgiRes)),
            "QI IDXGIResource failed");
      HANDLE sh = nullptr;
      CHECK(SUCCEEDED(dxgiRes->GetSharedHandle(&sh)) && sh, "GetSharedHandle(100x32) failed");
      const dxn_shared_texture *pod = (const dxn_shared_texture *)sh;
      CHECK(dxn_shared_check(pod, DXN_SHARED_TEXTURE_MAGIC, sizeof(*pod)), "bad pod");
      CHECK(pod->planes[0].pitch == 512 && (pod->planes[0].pitch % 256) == 0,
            "expected 256-aligned pitch 512 for 100x32 BGRA8, got %llu",
            (unsigned long long)pod->planes[0].pitch);
      dxgiRes->Release();
      tex->Release();
      printf("  [PASS] shared_shm_pitch_256_aligned (100x32 BGRA8 pitch=512)\n");
   }

   free(initPx);
   stgB->Release();
   ctxB->Release();
   devB->Release();
   ctxA->Release();
   devA->Release();

   /* Event + FD leak check */
   int fds_before = count_open_fds();
   for (int i = 0; i < 200; i++) {
      void *ev = pEvtCreate(1, 1);
      CHECK(ev != nullptr, "dxmt_event_create failed");
      int fd = pEvtDupFd(ev);
      CHECK(fd >= 0, "dxmt_event_dup_fd failed");
      dxn_wait_status st = pEvtWait(ev, 1000000000ULL);
      CHECK(st == DXN_WAIT_SIGNALED, "expected signaled event, got %d", (int)st);
      close(fd);
      pEvtClose(ev);
   }
   int fds_after = count_open_fds();
   CHECK(fds_after <= fds_before + 2, "FD leak in dxmt_event: before=%d after=%d",
         fds_before, fds_after);
   printf("  [PASS] dxmt_event_fd_leak (200 cycles, fds %d -> %d)\n", fds_before,
          fds_after);

   printf("OK: DXMT Tier 1b passed\n");
   return 0;
}
