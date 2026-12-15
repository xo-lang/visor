/*
 * Helper for Tier 1d (tests/3d/test_d3d12.c): imports a dxn_shared_texture exported
 * by vkd3d-proton (D3D12 on KosmicKrisp) into libdxmt-native.dylib (D3D11 on Metal)
 * via ID3D11Device::OpenSharedResource, copies to a staging texture, and verifies
 * every sampled pixel matches — proving zero-copy D3D12 -> DXMT DWM presentation.
 */

#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define WIN32_LEAN_AND_MEAN
#include <d3d11_1.h>
#include <dxgi1_2.h>
#include <dxmt-native/dxmt_native.h>

typedef HRESULT(STDMETHODCALLTYPE *PFN_D3D11CreateDevice)(
   IDXGIAdapter *pAdapter, D3D_DRIVER_TYPE DriverType, HMODULE Software,
   UINT Flags, const D3D_FEATURE_LEVEL *pFeatureLevels, UINT FeatureLevels,
   UINT SDKVersion, ID3D11Device **ppDevice, D3D_FEATURE_LEVEL *pFeatureLevel,
   ID3D11DeviceContext **ppImmediateContext);

static const IID kIID_ID3D11Texture2D = {
   0x6f15aaf2, 0xd208, 0x4e89, { 0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c }
};

extern "C" int
dxmt_peer_verify_shared_texture(const char *dxmt_path, void *shared_handle,
                                uint32_t width, uint32_t height,
                                uint8_t exp_b, uint8_t exp_g,
                                uint8_t exp_r, uint8_t exp_a)
{
   void *h = dlopen(dxmt_path, RTLD_NOW | RTLD_LOCAL);
   if (!h) {
      fprintf(stderr, "dxmt_peer: dlopen(%s) failed: %s\n", dxmt_path, dlerror());
      return -1;
   }
   auto pCreate = (PFN_D3D11CreateDevice)dlsym(h, "D3D11CreateDevice");
   if (!pCreate) {
      fprintf(stderr, "dxmt_peer: D3D11CreateDevice missing\n");
      return -1;
   }

   D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };
   D3D_FEATURE_LEVEL fl = (D3D_FEATURE_LEVEL)0;
   ID3D11Device *dev = nullptr;
   ID3D11DeviceContext *ctx = nullptr;
   HRESULT hr = pCreate(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0,
                        levels, 2, D3D11_SDK_VERSION, &dev, &fl, &ctx);
   if (FAILED(hr) || !dev || !ctx) {
      fprintf(stderr, "dxmt_peer: D3D11CreateDevice failed hr=0x%08x\n", (unsigned)hr);
      return -1;
   }

   ID3D11Texture2D *shared_tex = nullptr;
   hr = dev->OpenSharedResource(shared_handle, kIID_ID3D11Texture2D, (void **)&shared_tex);
   if (FAILED(hr) || !shared_tex) {
      fprintf(stderr, "dxmt_peer: OpenSharedResource failed hr=0x%08x\n", (unsigned)hr);
      ctx->Release();
      dev->Release();
      return -1;
   }

   D3D11_TEXTURE2D_DESC sd = {};
   sd.Width = width;
   sd.Height = height;
   sd.MipLevels = 1;
   sd.ArraySize = 1;
   sd.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
   sd.SampleDesc.Count = 1;
   sd.Usage = D3D11_USAGE_STAGING;
   sd.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
   ID3D11Texture2D *staging = nullptr;
   hr = dev->CreateTexture2D(&sd, nullptr, &staging);
   if (FAILED(hr) || !staging) {
      fprintf(stderr, "dxmt_peer: CreateTexture2D(STAGING) failed hr=0x%08x\n", (unsigned)hr);
      shared_tex->Release();
      ctx->Release();
      dev->Release();
      return -1;
   }

   ctx->CopyResource(staging, shared_tex);
   ctx->Flush();

   D3D11_MAPPED_SUBRESOURCE mapped = {};
   hr = ctx->Map(staging, 0, D3D11_MAP_READ, 0, &mapped);
   int rc = 0;
   if (FAILED(hr) || !mapped.pData) {
      fprintf(stderr, "dxmt_peer: Map failed hr=0x%08x\n", (unsigned)hr);
      rc = -1;
   } else {
      for (uint32_t y = 0; y < height && rc == 0; y += 31) {
         const uint8_t *row = (const uint8_t *)mapped.pData + y * mapped.RowPitch;
         for (uint32_t x = 0; x < width; x += 31) {
            const uint8_t *px = row + x * 4;
            if (abs((int)px[0] - (int)exp_b) > 1 ||
                abs((int)px[1] - (int)exp_g) > 1 ||
                abs((int)px[2] - (int)exp_r) > 1 ||
                px[3] != exp_a) {
               fprintf(stderr, "dxmt_peer: pixel[%u,%u] got (%u,%u,%u,%u) want (%u,%u,%u,%u)\n",
                       x, y, px[0], px[1], px[2], px[3], exp_b, exp_g, exp_r, exp_a);
               rc = -1;
               break;
            }
         }
      }
      ctx->Unmap(staging, 0);
   }

   staging->Release();
   shared_tex->Release();
   ctx->Release();
   dev->Release();
   return rc;
}
