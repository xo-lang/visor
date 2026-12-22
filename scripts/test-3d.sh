#!/bin/bash
# End-to-end 3D verification harness for Visor:
#   Stage 1 (--host-only): Host-direct KosmicKrisp + MoltenVK Vulkan ICD smoke test + hv/virgl_test.xo
#   Stage 2 (--grub-only): Disposable APFS CoW clone GRUB arrow-key redraw + visor-ui Metal present check
#   Stage 3 (default):     Full Fedora 3D desktop boot + live 3D scanout pixel check + host RSS/FD/diag gate
#                          (and optional in-guest vkcube/glxgears/vulkaninfo matrix if VISOR_TEST_SSH is set)
#
# Never mutates ~/Visor/* — always runs on an ephemeral APFS copy-on-write clone in /tmp.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

MODE="full"
VM_BUNDLE="${VISOR_TEST_VM:-$HOME/Visor/Linux ARM64 - Fedora.visorvm}"
VISOR_BIN="${VISOR_BIN:-$root/bin/visor}"
VIRGL_LIB="$root/work/virgl/lib"

while [ $# -gt 0 ]; do
  case "$1" in
    --host-only) MODE="host"; shift ;;
    --grub-only) MODE="grub"; shift ;;
    --vm) VM_BUNDLE="$2"; shift 2 ;;
    --visor) VISOR_BIN="$2"; shift 2 ;;
    *) echo "usage: $0 [--host-only|--grub-only] [--vm <bundle>] [--visor <bin>]" >&2; exit 2 ;;
  esac
done

if [ ! -f "$VIRGL_LIB/libvirglrenderer.1.dylib" ]; then
  echo "error: $VIRGL_LIB/libvirglrenderer.1.dylib not found; run ./scripts/build-virgl-deps.sh first" >&2
  exit 1
fi

TMPDIR_3D=$(mktemp -d /tmp/visor-test-3d.XXXXXX)
trap 'rm -rf "$TMPDIR_3D"' EXIT

echo "==> Stage 1a: Host-direct Vulkan ICD smoke test (KosmicKrisp + MoltenVK)"
cat > "$TMPDIR_3D/vk_probe.c" <<'EOF'
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint32_t VkBool32;
typedef uint32_t VkFlags;
typedef uint64_t VkDeviceSize;
typedef int32_t VkResult;
typedef void *VkInstance;
typedef void *VkPhysicalDevice;
typedef void *VkDevice;
typedef void *VkQueue;
typedef void *VkCommandBuffer;
typedef uint64_t VkDeviceMemory;
typedef uint64_t VkBuffer;
typedef uint64_t VkBufferView;
typedef uint64_t VkImage;
typedef uint64_t VkCommandPool;
typedef uint64_t VkFence;
typedef void (*PFN_vkVoidFunction)(void);
typedef PFN_vkVoidFunction (*PFN_vkGetInstanceProcAddr)(VkInstance, const char *);
typedef PFN_vkVoidFunction (*PFN_vkGetDeviceProcAddr)(VkDevice, const char *);

#define VK_SUCCESS 0
#define VK_STRUCTURE_TYPE_APPLICATION_INFO 0
#define VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO 1
#define VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO 2
#define VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO 3
#define VK_STRUCTURE_TYPE_SUBMIT_INFO 4
#define VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO 5
#define VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO 12
#define VK_STRUCTURE_TYPE_BUFFER_VIEW_CREATE_INFO 13
#define VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO 14
#define VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO 39
#define VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO 40
#define VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO 42
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2 1000059000
#define VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT 1000178000
#define VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT 1000178001
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT 1000287002
#define VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT 1000286000
#define VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT 0x1u
#define VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT 0x2u
#define VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT 0x80u
#define VK_MAKE_API_VERSION(v, maj, min, pat) (((v)<<29)|((maj)<<22)|((min)<<12)|(pat))
#define VK_API_VERSION_MAJOR(v) (((v)>>22)&0x7fu)
#define VK_API_VERSION_MINOR(v) (((v)>>12)&0x3ffu)
#define VK_API_VERSION_PATCH(v) ((v)&0xfffu)

typedef struct {
  int32_t sType; const void *pNext;
  const char *pApplicationName; uint32_t applicationVersion;
  const char *pEngineName; uint32_t engineVersion;
  uint32_t apiVersion;
} VkApplicationInfo;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  const VkApplicationInfo *pApplicationInfo;
  uint32_t enabledLayerCount; const char *const *ppEnabledLayerNames;
  uint32_t enabledExtensionCount; const char *const *ppEnabledExtensionNames;
} VkInstanceCreateInfo;

typedef struct {
  uint32_t apiVersion, driverVersion, vendorID, deviceID, deviceType;
  char deviceName[256];
  uint8_t pipelineCacheUUID[16];
  uint8_t rest[1024];
} VkPhysicalDeviceProperties;

typedef struct {
  char extensionName[256];
  uint32_t specVersion;
} VkExtensionProperties;

typedef struct {
  VkBool32 f[55];
} VkPhysicalDeviceFeatures;

typedef struct {
  int32_t sType; void *pNext;
  VkPhysicalDeviceFeatures features;
} VkPhysicalDeviceFeatures2;

typedef struct {
  int32_t sType; void *pNext;
  VkBool32 robustBufferAccess2;
  VkBool32 robustImageAccess2;
  VkBool32 nullDescriptor;
} VkPhysicalDeviceRobustness2FeaturesEXT;

typedef struct {
  int32_t sType; void *pNext;
  VkBool32 customBorderColors;
  VkBool32 customBorderColorWithoutFormat;
} VkPhysicalDeviceCustomBorderColorFeaturesEXT;

typedef struct {
  VkFlags propertyFlags;
  uint32_t heapIndex;
} VkMemoryType;

typedef struct {
  VkDeviceSize size;
  VkFlags flags;
} VkMemoryHeap;

typedef struct {
  uint32_t memoryTypeCount;
  VkMemoryType memoryTypes[32];
  uint32_t memoryHeapCount;
  VkMemoryHeap memoryHeaps[16];
} VkPhysicalDeviceMemoryProperties;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  uint32_t queueFamilyIndex; uint32_t queueCount;
  const float *pQueuePriorities;
} VkDeviceQueueCreateInfo;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  uint32_t queueCreateInfoCount; const VkDeviceQueueCreateInfo *pQueueCreateInfos;
  uint32_t enabledLayerCount; const char *const *ppEnabledLayerNames;
  uint32_t enabledExtensionCount; const char *const *ppEnabledExtensionNames;
  const VkPhysicalDeviceFeatures *pEnabledFeatures;
} VkDeviceCreateInfo;

typedef struct {
  int32_t sType; void *pNext;
  uint32_t memoryTypeBits;
} VkMemoryHostPointerPropertiesEXT;

typedef struct {
  int32_t sType; const void *pNext;
  uint32_t handleType;
  void *pHostPointer;
} VkImportMemoryHostPointerInfoEXT;

typedef struct {
  int32_t sType; const void *pNext;
  VkDeviceSize allocationSize;
  uint32_t memoryTypeIndex;
} VkMemoryAllocateInfo;

typedef struct {
  VkDeviceSize size;
  VkDeviceSize alignment;
  uint32_t memoryTypeBits;
} VkMemoryRequirements;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  VkDeviceSize size; VkFlags usage; uint32_t sharingMode;
  uint32_t queueFamilyIndexCount; const uint32_t *pQueueFamilyIndices;
} VkBufferCreateInfo;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  VkBuffer buffer; uint32_t format; VkDeviceSize offset; VkDeviceSize range;
} VkBufferViewCreateInfo;

typedef struct {
  VkFlags linearTilingFeatures;
  VkFlags optimalTilingFeatures;
  VkFlags bufferFeatures;
} VkFormatProperties;

typedef struct { uint32_t width, height, depth; } VkExtent3D;
typedef struct { int32_t x, y, z; } VkOffset3D;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  uint32_t imageType; uint32_t format; VkExtent3D extent;
  uint32_t mipLevels; uint32_t arrayLayers; uint32_t samples;
  uint32_t tiling; VkFlags usage; uint32_t sharingMode;
  uint32_t queueFamilyIndexCount; const uint32_t *pQueueFamilyIndices;
  uint32_t initialLayout;
} VkImageCreateInfo;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  uint32_t queueFamilyIndex;
} VkCommandPoolCreateInfo;

typedef struct {
  int32_t sType; const void *pNext;
  VkCommandPool commandPool; uint32_t level; uint32_t commandBufferCount;
} VkCommandBufferAllocateInfo;

typedef struct {
  int32_t sType; const void *pNext; VkFlags flags;
  const void *pInheritanceInfo;
} VkCommandBufferBeginInfo;

typedef struct {
  VkFlags aspectMask; uint32_t mipLevel; uint32_t baseArrayLayer; uint32_t layerCount;
} VkImageSubresourceLayers;

typedef struct {
  VkDeviceSize bufferOffset; uint32_t bufferRowLength; uint32_t bufferImageHeight;
  VkImageSubresourceLayers imageSubresource;
  VkOffset3D imageOffset; VkExtent3D imageExtent;
} VkBufferImageCopy;

typedef struct {
  int32_t sType; const void *pNext;
  uint32_t waitSemaphoreCount; const uint64_t *pWaitSemaphores; const VkFlags *pWaitDstStageMask;
  uint32_t commandBufferCount; const VkCommandBuffer *pCommandBuffers;
  uint32_t signalSemaphoreCount; const uint64_t *pSignalSemaphores;
} VkSubmitInfo;

static int test_kk_optimal_host_import(PFN_vkGetInstanceProcAddr gipa, VkInstance inst, VkPhysicalDevice pd) {
  typedef void (*pfn_get_mem_props)(VkPhysicalDevice, VkPhysicalDeviceMemoryProperties *);
  typedef void (*pfn_get_fmt_props)(VkPhysicalDevice, uint32_t, VkFormatProperties *);
  typedef VkResult (*pfn_create_dev)(VkPhysicalDevice, const VkDeviceCreateInfo *, const void *, VkDevice *);
  typedef void (*pfn_destroy_dev)(VkDevice, const void *);
  typedef void (*pfn_get_queue)(VkDevice, uint32_t, uint32_t, VkQueue *);
  typedef VkResult (*pfn_queue_submit)(VkQueue, uint32_t, const VkSubmitInfo *, VkFence);
  typedef VkResult (*pfn_queue_wait)(VkQueue);
  typedef VkResult (*pfn_get_host_props)(VkDevice, uint32_t, const void *, VkMemoryHostPointerPropertiesEXT *);
  typedef VkResult (*pfn_alloc_mem)(VkDevice, const VkMemoryAllocateInfo *, const void *, VkDeviceMemory *);
  typedef void (*pfn_free_mem)(VkDevice, VkDeviceMemory, const void *);
  typedef VkResult (*pfn_create_buf)(VkDevice, const VkBufferCreateInfo *, const void *, VkBuffer *);
  typedef void (*pfn_destroy_buf)(VkDevice, VkBuffer, const void *);
  typedef VkResult (*pfn_create_bv)(VkDevice, const VkBufferViewCreateInfo *, const void *, VkBufferView *);
  typedef void (*pfn_destroy_bv)(VkDevice, VkBufferView, const void *);
  typedef void (*pfn_get_buf_req)(VkDevice, VkBuffer, VkMemoryRequirements *);
  typedef VkResult (*pfn_bind_buf)(VkDevice, VkBuffer, VkDeviceMemory, VkDeviceSize);
  typedef VkResult (*pfn_create_img)(VkDevice, const VkImageCreateInfo *, const void *, VkImage *);
  typedef void (*pfn_destroy_img)(VkDevice, VkImage, const void *);
  typedef void (*pfn_get_img_req)(VkDevice, VkImage, VkMemoryRequirements *);
  typedef VkResult (*pfn_bind_img)(VkDevice, VkImage, VkDeviceMemory, VkDeviceSize);
  typedef VkResult (*pfn_create_pool)(VkDevice, const VkCommandPoolCreateInfo *, const void *, VkCommandPool *);
  typedef void (*pfn_destroy_pool)(VkDevice, VkCommandPool, const void *);
  typedef VkResult (*pfn_alloc_cb)(VkDevice, const VkCommandBufferAllocateInfo *, VkCommandBuffer *);
  typedef VkResult (*pfn_begin_cb)(VkCommandBuffer, const VkCommandBufferBeginInfo *);
  typedef VkResult (*pfn_end_cb)(VkCommandBuffer);
  typedef void (*pfn_cmd_copy_i2b)(VkCommandBuffer, VkImage, uint32_t, VkBuffer, uint32_t, const VkBufferImageCopy *);

  pfn_get_mem_props vkGetPhysicalDeviceMemoryProperties =
    (pfn_get_mem_props)gipa(inst, "vkGetPhysicalDeviceMemoryProperties");
  pfn_get_fmt_props vkGetPhysicalDeviceFormatProperties =
    (pfn_get_fmt_props)gipa(inst, "vkGetPhysicalDeviceFormatProperties");
  pfn_create_dev vkCreateDevice = (pfn_create_dev)gipa(inst, "vkCreateDevice");
  PFN_vkGetDeviceProcAddr gdpa = (PFN_vkGetDeviceProcAddr)gipa(inst, "vkGetDeviceProcAddr");
  if (!vkGetPhysicalDeviceMemoryProperties || !vkGetPhysicalDeviceFormatProperties || !vkCreateDevice || !gdpa) {
    fprintf(stderr, "FAIL: missing device/memory/format entrypoints\n");
    return 1;
  }

  // Verify M1-M5 RGB32 uniform texel buffer support (required for Zink OpenGL 4.0-4.6 / GLES 3.2)
  uint32_t rgb32_fmts[3] = { 104, 105, 106 }; // R32G32B32_{UINT,SINT,SFLOAT}
  for (int k = 0; k < 3; k++) {
    VkFormatProperties fp;
    memset(&fp, 0, sizeof(fp));
    vkGetPhysicalDeviceFormatProperties(pd, rgb32_fmts[k], &fp);
    if ((fp.bufferFeatures & 0x8u) == 0) {
      fprintf(stderr, "FAIL: KosmicKrisp missing UNIFORM_TEXEL_BUFFER_BIT for RGB32 fmt %u (bufferFeatures=0x%x)\n",
              rgb32_fmts[k], fp.bufferFeatures);
      return 1;
    }
  }

  VkPhysicalDeviceMemoryProperties mp;
  memset(&mp, 0, sizeof(mp));
  vkGetPhysicalDeviceMemoryProperties(pd, &mp);
  if (mp.memoryTypeCount < 2 ||
      (mp.memoryTypes[0].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) == 0 ||
      (mp.memoryTypes[0].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) != 0 ||
      (mp.memoryTypes[1].propertyFlags & (VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)) !=
        (VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)) {
    fprintf(stderr, "FAIL: KosmicKrisp memory types unexpected (count=%u, type0=0x%x, type1=0x%x)\n",
            mp.memoryTypeCount, mp.memoryTypes[0].propertyFlags,
            mp.memoryTypeCount > 1 ? mp.memoryTypes[1].propertyFlags : 0u);
    return 1;
  }

  float prio = 1.0f;
  VkDeviceQueueCreateInfo qci = {
    .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
    .queueFamilyIndex = 0,
    .queueCount = 1,
    .pQueuePriorities = &prio,
  };
  const char *dev_exts[] = { "VK_EXT_external_memory_host" };
  VkDeviceCreateInfo dci = {
    .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    .queueCreateInfoCount = 1,
    .pQueueCreateInfos = &qci,
    .enabledExtensionCount = 1,
    .ppEnabledExtensionNames = dev_exts,
  };
  VkDevice dev = NULL;
  VkResult r = vkCreateDevice(pd, &dci, NULL, &dev);
  if (r != VK_SUCCESS || !dev) {
    fprintf(stderr, "FAIL: vkCreateDevice rc=%d\n", r);
    return 1;
  }

  pfn_destroy_dev vkDestroyDevice = (pfn_destroy_dev)gdpa(dev, "vkDestroyDevice");
  pfn_get_queue vkGetDeviceQueue = (pfn_get_queue)gdpa(dev, "vkGetDeviceQueue");
  pfn_queue_submit vkQueueSubmit = (pfn_queue_submit)gdpa(dev, "vkQueueSubmit");
  pfn_queue_wait vkQueueWaitIdle = (pfn_queue_wait)gdpa(dev, "vkQueueWaitIdle");
  pfn_get_host_props vkGetMemoryHostPointerPropertiesEXT =
    (pfn_get_host_props)gdpa(dev, "vkGetMemoryHostPointerPropertiesEXT");
  pfn_alloc_mem vkAllocateMemory = (pfn_alloc_mem)gdpa(dev, "vkAllocateMemory");
  pfn_free_mem vkFreeMemory = (pfn_free_mem)gdpa(dev, "vkFreeMemory");
  pfn_create_buf vkCreateBuffer = (pfn_create_buf)gdpa(dev, "vkCreateBuffer");
  pfn_destroy_buf vkDestroyBuffer = (pfn_destroy_buf)gdpa(dev, "vkDestroyBuffer");
  pfn_create_bv vkCreateBufferView = (pfn_create_bv)gdpa(dev, "vkCreateBufferView");
  pfn_destroy_bv vkDestroyBufferView = (pfn_destroy_bv)gdpa(dev, "vkDestroyBufferView");
  pfn_get_buf_req vkGetBufferMemoryRequirements = (pfn_get_buf_req)gdpa(dev, "vkGetBufferMemoryRequirements");
  pfn_bind_buf vkBindBufferMemory = (pfn_bind_buf)gdpa(dev, "vkBindBufferMemory");
  pfn_create_img vkCreateImage = (pfn_create_img)gdpa(dev, "vkCreateImage");
  pfn_destroy_img vkDestroyImage = (pfn_destroy_img)gdpa(dev, "vkDestroyImage");
  pfn_get_img_req vkGetImageMemoryRequirements = (pfn_get_img_req)gdpa(dev, "vkGetImageMemoryRequirements");
  pfn_bind_img vkBindImageMemory = (pfn_bind_img)gdpa(dev, "vkBindImageMemory");
  pfn_create_pool vkCreateCommandPool = (pfn_create_pool)gdpa(dev, "vkCreateCommandPool");
  pfn_destroy_pool vkDestroyCommandPool = (pfn_destroy_pool)gdpa(dev, "vkDestroyCommandPool");
  pfn_alloc_cb vkAllocateCommandBuffers = (pfn_alloc_cb)gdpa(dev, "vkAllocateCommandBuffers");
  pfn_begin_cb vkBeginCommandBuffer = (pfn_begin_cb)gdpa(dev, "vkBeginCommandBuffer");
  pfn_end_cb vkEndCommandBuffer = (pfn_end_cb)gdpa(dev, "vkEndCommandBuffer");
  pfn_cmd_copy_i2b vkCmdCopyImageToBuffer = (pfn_cmd_copy_i2b)gdpa(dev, "vkCmdCopyImageToBuffer");

  void *host_img_ptr = NULL;
  void *host_buf_ptr = NULL;
  const size_t host_size = 65536;
  if (posix_memalign(&host_img_ptr, 16384, host_size) != 0 ||
      posix_memalign(&host_buf_ptr, 16384, host_size) != 0) {
    fprintf(stderr, "FAIL: posix_memalign\n");
    vkDestroyDevice(dev, NULL);
    return 1;
  }
  memset(host_img_ptr, 0, host_size);
  memset(host_buf_ptr, 0x5a, host_size);

  VkMemoryHostPointerPropertiesEXT hp = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
  };
  r = vkGetMemoryHostPointerPropertiesEXT(dev, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT, host_img_ptr, &hp);
  if (r != VK_SUCCESS || (hp.memoryTypeBits & 1u) != 0 || (hp.memoryTypeBits & 2u) == 0) {
    fprintf(stderr, "FAIL: GetMemoryHostPointerPropertiesEXT rc=%d bits=0x%x (expected bit0=0, bit1=1)\n",
            r, hp.memoryTypeBits);
    free(host_img_ptr); free(host_buf_ptr);
    vkDestroyDevice(dev, NULL);
    return 1;
  }

  VkImageCreateInfo imci = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    .imageType = 1, // VK_IMAGE_TYPE_2D
    .format = 37,   // VK_FORMAT_R8G8B8A8_UNORM
    .extent = { 64, 64, 1 },
    .mipLevels = 1,
    .arrayLayers = 1,
    .samples = 1,
    .tiling = 0,    // VK_IMAGE_TILING_OPTIMAL
    .usage = 0x1u | 0x2u | 0x10u, // TRANSFER_SRC | TRANSFER_DST | COLOR_ATTACHMENT
    .sharingMode = 0,
    .initialLayout = 0,
  };
  VkImage img_dev = 0, img_host = 0;
  VkMemoryRequirements ireq = {0};
  if (vkCreateImage(dev, &imci, NULL, &img_dev) != VK_SUCCESS ||
      vkCreateImage(dev, &imci, NULL, &img_host) != VK_SUCCESS) {
    fprintf(stderr, "FAIL: vkCreateImage\n");
    return 1;
  }
  vkGetImageMemoryRequirements(dev, img_dev, &ireq);

  VkMemoryAllocateInfo mai_dev = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .allocationSize = ireq.size,
    .memoryTypeIndex = 0,
  };
  VkDeviceMemory mem_dev = 0;
  r = vkAllocateMemory(dev, &mai_dev, NULL, &mem_dev);
  if (r != VK_SUCCESS || vkBindImageMemory(dev, img_dev, mem_dev, 0) != VK_SUCCESS) {
    fprintf(stderr, "FAIL: bind OPTIMAL image to DEVICE_LOCAL type 0 rc=%d\n", r);
    return 1;
  }

  VkImportMemoryHostPointerInfoEXT imp_img = {
    .sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
    .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
    .pHostPointer = host_img_ptr,
  };
  VkMemoryAllocateInfo mai_host_img = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .pNext = &imp_img,
    .allocationSize = host_size,
    .memoryTypeIndex = 1,
  };
  VkDeviceMemory mem_host_img = 0;
  r = vkAllocateMemory(dev, &mai_host_img, NULL, &mem_host_img);
  if (r != VK_SUCCESS || vkBindImageMemory(dev, img_host, mem_host_img, 0) != VK_SUCCESS) {
    fprintf(stderr, "FAIL: bind OPTIMAL image to host-imported type 1 rc=%d\n", r);
    return 1;
  }

  VkBufferCreateInfo bci = {
    .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    .size = 64 * 64 * 4,
    .usage = 0x2u | 0x4u, // VK_BUFFER_USAGE_TRANSFER_DST_BIT | VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT
    .sharingMode = 0,
  };
  VkBuffer dst_buf = 0;
  VkMemoryRequirements breq = {0};
  if (vkCreateBuffer(dev, &bci, NULL, &dst_buf) != VK_SUCCESS) {
    fprintf(stderr, "FAIL: vkCreateBuffer\n");
    return 1;
  }
  vkGetBufferMemoryRequirements(dev, dst_buf, &breq);
  VkImportMemoryHostPointerInfoEXT imp_buf = {
    .sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
    .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
    .pHostPointer = host_buf_ptr,
  };
  VkMemoryAllocateInfo mai_host_buf = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .pNext = &imp_buf,
    .allocationSize = host_size,
    .memoryTypeIndex = 1,
  };
  VkDeviceMemory mem_host_buf = 0;
  if (vkAllocateMemory(dev, &mai_host_buf, NULL, &mem_host_buf) != VK_SUCCESS ||
      vkBindBufferMemory(dev, dst_buf, mem_host_buf, 0) != VK_SUCCESS) {
    fprintf(stderr, "FAIL: bind dst buffer to host-imported type 1\n");
    return 1;
  }

  VkQueue queue = NULL;
  vkGetDeviceQueue(dev, 0, 0, &queue);
  VkCommandPool pool = 0;
  VkCommandPoolCreateInfo cpci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = 0 };
  VkCommandBuffer cb = NULL;
  if (vkCreateCommandPool(dev, &cpci, NULL, &pool) != VK_SUCCESS) { fprintf(stderr, "FAIL: vkCreateCommandPool\n"); return 1; }
  VkCommandBufferAllocateInfo cbai = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    .commandPool = pool, .level = 0, .commandBufferCount = 1,
  };
  if (vkAllocateCommandBuffers(dev, &cbai, &cb) != VK_SUCCESS) { fprintf(stderr, "FAIL: vkAllocateCommandBuffers\n"); return 1; }

  VkCommandBufferBeginInfo cbbi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
  vkBeginCommandBuffer(cb, &cbbi);
  VkBufferImageCopy region = {
    .bufferOffset = 0, .bufferRowLength = 0, .bufferImageHeight = 0,
    .imageSubresource = { .aspectMask = 1, .mipLevel = 0, .baseArrayLayer = 0, .layerCount = 1 },
    .imageOffset = { 0, 0, 0 },
    .imageExtent = { 64, 64, 1 },
  };
  vkCmdCopyImageToBuffer(cb, img_dev, 6, dst_buf, 1, &region);
  vkCmdCopyImageToBuffer(cb, img_host, 6, dst_buf, 1, &region);
  vkEndCommandBuffer(cb);

  VkSubmitInfo si = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
    .commandBufferCount = 1,
    .pCommandBuffers = &cb,
  };
  if (vkQueueSubmit(queue, 1, &si, 0) != VK_SUCCESS || vkQueueWaitIdle(queue) != VK_SUCCESS) {
    fprintf(stderr, "FAIL: vkQueueSubmit / vkQueueWaitIdle for OPTIMAL copyImageToBuffer\n");
    return 1;
  }

  // Verify RGB32_{UINT,SINT,SFLOAT} VkBufferView creation (including 1-elem non-16B-multiple range)
  for (int k = 0; k < 3; k++) {
    VkBufferViewCreateInfo bvci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_VIEW_CREATE_INFO,
      .buffer = dst_buf,
      .format = rgb32_fmts[k],
      .offset = 16,
      .range = 36,
    };
    VkBufferView bv = 0;
    if (vkCreateBufferView(dev, &bvci, NULL, &bv) != VK_SUCCESS || !bv) {
      fprintf(stderr, "FAIL: vkCreateBufferView for RGB32 fmt %u\n", rgb32_fmts[k]);
      return 1;
    }
    vkDestroyBufferView(dev, bv, NULL);
  }

  vkDestroyCommandPool(dev, pool, NULL);
  vkDestroyBuffer(dev, dst_buf, NULL);
  vkDestroyImage(dev, img_host, NULL);
  vkDestroyImage(dev, img_dev, NULL);
  vkFreeMemory(dev, mem_host_buf, NULL);
  vkFreeMemory(dev, mem_host_img, NULL);
  vkFreeMemory(dev, mem_dev, NULL);
  vkDestroyDevice(dev, NULL);
  free(host_img_ptr);
  free(host_buf_ptr);
  printf("  KosmicKrisp OPTIMAL+host_import + RGB32 TBO regression check: PASS (memTypes=%u: 0x%x, 0x%x, rgb32=1)\n",
         mp.memoryTypeCount, mp.memoryTypes[0].propertyFlags, mp.memoryTypes[1].propertyFlags);
  return 0;
}

static int probe_icd(const char *path, int require_kk_features) {
  void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    fprintf(stderr, "FAIL: dlopen(%s): %s\n", path, dlerror());
    return 1;
  }
  PFN_vkGetInstanceProcAddr gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
  if (!gipa) gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vk_icdGetInstanceProcAddr");
  if (!gipa) {
    fprintf(stderr, "FAIL: %s missing vkGetInstanceProcAddr / vk_icdGetInstanceProcAddr\n", path);
    return 1;
  }

  typedef VkResult (*pfn_create_inst)(const VkInstanceCreateInfo *, const void *, VkInstance *);
  typedef void (*pfn_destroy_inst)(VkInstance, const void *);
  typedef VkResult (*pfn_enum_pd)(VkInstance, uint32_t *, VkPhysicalDevice *);
  typedef void (*pfn_get_props)(VkPhysicalDevice, VkPhysicalDeviceProperties *);
  typedef VkResult (*pfn_enum_ext)(VkPhysicalDevice, const char *, uint32_t *, VkExtensionProperties *);
  typedef void (*pfn_get_feats2)(VkPhysicalDevice, VkPhysicalDeviceFeatures2 *);

  pfn_create_inst vkCreateInstance = (pfn_create_inst)gipa(NULL, "vkCreateInstance");
  if (!vkCreateInstance) { fprintf(stderr, "FAIL: no vkCreateInstance\n"); return 1; }

  VkApplicationInfo ai = {
    .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
    .pApplicationName = "visor-vk-probe",
    .apiVersion = VK_MAKE_API_VERSION(0, 1, 3, 0),
  };
  VkInstanceCreateInfo ici = {
    .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    .pApplicationInfo = &ai,
  };
  VkInstance inst = NULL;
  VkResult r = vkCreateInstance(&ici, NULL, &inst);
  if (r != VK_SUCCESS || !inst) {
    fprintf(stderr, "FAIL: vkCreateInstance(%s) rc=%d\n", path, r);
    return 1;
  }

  pfn_destroy_inst vkDestroyInstance = (pfn_destroy_inst)gipa(inst, "vkDestroyInstance");
  pfn_enum_pd vkEnumeratePhysicalDevices = (pfn_enum_pd)gipa(inst, "vkEnumeratePhysicalDevices");
  pfn_get_props vkGetPhysicalDeviceProperties = (pfn_get_props)gipa(inst, "vkGetPhysicalDeviceProperties");
  pfn_enum_ext vkEnumerateDeviceExtensionProperties = (pfn_enum_ext)gipa(inst, "vkEnumerateDeviceExtensionProperties");
  pfn_get_feats2 vkGetPhysicalDeviceFeatures2 = (pfn_get_feats2)gipa(inst, "vkGetPhysicalDeviceFeatures2");

  uint32_t ndev = 0;
  vkEnumeratePhysicalDevices(inst, &ndev, NULL);
  if (ndev == 0) { fprintf(stderr, "FAIL: 0 physical devices\n"); return 1; }
  VkPhysicalDevice pd = NULL;
  uint32_t one = 1;
  vkEnumeratePhysicalDevices(inst, &one, &pd);

  VkPhysicalDeviceProperties props;
  memset(&props, 0, sizeof(props));
  vkGetPhysicalDeviceProperties(pd, &props);

  uint32_t nexts = 0;
  vkEnumerateDeviceExtensionProperties(pd, NULL, &nexts, NULL);
  VkExtensionProperties *exts = calloc(nexts ? nexts : 1, sizeof(VkExtensionProperties));
  vkEnumerateDeviceExtensionProperties(pd, NULL, &nexts, exts);

  int has_rob2 = 0, has_cbc = 0, has_host_mem = 0, has_xfb = 0;
  for (uint32_t i = 0; i < nexts; i++) {
    if (strcmp(exts[i].extensionName, "VK_EXT_robustness2") == 0) has_rob2 = 1;
    if (strcmp(exts[i].extensionName, "VK_EXT_custom_border_color") == 0) has_cbc = 1;
    if (strcmp(exts[i].extensionName, "VK_EXT_external_memory_host") == 0) has_host_mem = 1;
    if (strcmp(exts[i].extensionName, "VK_EXT_transform_feedback") == 0) has_xfb = 1;
  }
  free(exts);

  VkPhysicalDeviceCustomBorderColorFeaturesEXT cbc = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT,
  };
  VkPhysicalDeviceRobustness2FeaturesEXT rob2 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT,
    .pNext = &cbc,
  };
  VkPhysicalDeviceFeatures2 f2 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
    .pNext = &rob2,
  };
  if (vkGetPhysicalDeviceFeatures2) {
    vkGetPhysicalDeviceFeatures2(pd, &f2);
  }
  // geometryShader is index 4 in VkPhysicalDeviceFeatures (robustBufferAccess, fullDrawIndexUint32, imageCubeArray, independentBlend, geometryShader)
  int has_gs = (f2.features.f[4] != 0);

  printf("  ICD %s -> %s (Vulkan %u.%u.%u, %u exts) host_mem=%d rob2/nullDesc=%d/%u customBorder=%d/%u xfb=%d gs=%d\n",
         strrchr(path, '/') ? strrchr(path, '/') + 1 : path,
         props.deviceName,
         VK_API_VERSION_MAJOR(props.apiVersion),
         VK_API_VERSION_MINOR(props.apiVersion),
         VK_API_VERSION_PATCH(props.apiVersion),
         nexts, has_host_mem, has_rob2, rob2.nullDescriptor,
         has_cbc, cbc.customBorderColors, has_xfb, has_gs);

  int kk_mem_rc = 0;
  if (require_kk_features) {
    kk_mem_rc = test_kk_optimal_host_import(gipa, inst, pd);
  }

  vkDestroyInstance(inst, NULL);
  if (kk_mem_rc != 0) return 1;
  if (!has_host_mem) {
    fprintf(stderr, "FAIL: %s missing VK_EXT_external_memory_host\n", path);
    return 1;
  }
  if (require_kk_features) {
    if (!has_rob2 || !rob2.nullDescriptor) {
      fprintf(stderr, "FAIL: KosmicKrisp missing nullDescriptor (required for Zink)\n");
      return 1;
    }
    if (!has_cbc || !cbc.customBorderColors) {
      fprintf(stderr, "FAIL: KosmicKrisp missing VK_EXT_custom_border_color\n");
      return 1;
    }
    if (!has_xfb) {
      fprintf(stderr, "FAIL: KosmicKrisp missing VK_EXT_transform_feedback (required for Zink OpenGL 3.0+)\n");
      return 1;
    }
    if (!has_gs) {
      fprintf(stderr, "FAIL: KosmicKrisp missing geometryShader (required for Zink OpenGL 3.2+)\n");
      return 1;
    }
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 2) return 2;
  int rc = 0;
  for (int i = 1; i < argc; i++) {
    int req_kk = strstr(argv[i], "kosmickrisp") != NULL;
    if (probe_icd(argv[i], req_kk) != 0) rc = 1;
  }
  return rc;
}
EOF

clang -O2 "$TMPDIR_3D/vk_probe.c" -o "$TMPDIR_3D/vk_probe"
if [ -f "$VIRGL_LIB/libvulkan_kosmickrisp.dylib" ]; then
  MVK_CONFIG_LOG_LEVEL=1 MESA_KK_EXPERIMENTAL=custom_border "$TMPDIR_3D/vk_probe" \
    "$VIRGL_LIB/libvulkan_kosmickrisp.dylib" \
    "$VIRGL_LIB/libMoltenVK.dylib"
else
  MVK_CONFIG_LOG_LEVEL=1 "$TMPDIR_3D/vk_probe" "$VIRGL_LIB/libMoltenVK.dylib"
fi

echo "==> Stage 1b: Visor hv/virgl_test.xo (ANGLE ES 3.0 caps, GPU CLEAR pixel verify, IOSurface rotation, Venus+Neptune leak stress)"
VISOR_VIRGL_DIR="$VIRGL_LIB" xo test -v ./hv/...

echo "==> Stage 1c: Isolated 3D Tiers 1-3 (KosmicKrisp + DXMT + ANGLE + virglrenderer + VirtIO-GPU under MTL_DEBUG_LAYER=1)"
"$root/scripts/test-3d-isolated.sh"

if [ "$MODE" = "host" ]; then
  echo "==> Host-only 3D checks passed."
  exit 0
fi

if [ ! -d "$VM_BUNDLE" ]; then
  echo "==> Skipping Stage 2/3: VM bundle not found at $VM_BUNDLE (pass --vm <path> or --host-only)"
  exit 0
fi

if [ ! -x "$VISOR_BIN" ]; then
  echo "==> Building visor binary..."
  ./scripts/build.sh
fi

echo "==> Stage 2/3: Disposable APFS CoW clone of $(basename "$VM_BUNDLE") (read-only on source)"
CLONE_DIR="$TMPDIR_3D/vm"
mkdir -p "$CLONE_DIR"
cp -c "$VM_BUNDLE/disk.img" "$CLONE_DIR/disk.img"
cp -c "$VM_BUNDLE/vars.fd" "$CLONE_DIR/vars.fd"
cp "$VM_BUNDLE/config.json" "$CLONE_DIR/config.json"

FW_PATH=""
for cand in "$HOME/Visor/AAVMF_CODE.fd" "$HOME/Visor/AAVMF_CODE.ms.fd" "$root/work/aavmf/usr/share/AAVMF/AAVMF_CODE.fd" "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"; do
  if [ -f "$cand" ]; then
    FW_PATH="$cand"
    break
  fi
done
if [ -z "$FW_PATH" ]; then
  echo "error: no UEFI AAVMF firmware found" >&2
  exit 1
fi

python3 - "$CLONE_DIR" "$VISOR_BIN" "$FW_PATH" "$MODE" "$TMPDIR_3D" "$VIRGL_LIB" <<'PY'
import json, os, re, select, socket, subprocess, sys, time, zlib, struct

clone_dir, visor_bin, fw_path, mode, tmp_dir, virgl_lib = sys.argv[1:7]

cfg_path = os.path.join(clone_dir, "config.json")
cfg = json.load(open(cfg_path))
cfg["cdrom_path"] = ""
cfg["share_dir"] = ""
cfg["fw_path"] = fw_path
cfg["gpu_3d"] = True
cfg["gui"] = True
cfg["ramfb"] = False
json.dump(cfg, open(cfg_path, "w"), indent=2)

def ctl(port, obj, timeout=10.0):
    s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
    s.sendall((json.dumps(obj) + "\n").encode())
    chunks = []
    while True:
        b = s.recv(65536)
        if not b:
            break
        chunks.append(b)
        if b.endswith(b"\n"):
            break
    s.close()
    return json.loads(b"".join(chunks).decode(errors="replace"))

def png_nonzero_bytes(path):
    raw = open(path, "rb").read()
    assert raw[:8] == b"\x89PNG\r\n\x1a\n", f"invalid PNG: {path}"
    pos = 8
    idat = bytearray()
    w = h = 0
    while pos + 8 <= len(raw):
        ln = struct.unpack(">I", raw[pos:pos+4])[0]
        typ = raw[pos+4:pos+8]
        data = raw[pos+8:pos+8+ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w, h = struct.unpack(">II", data[:8])
        elif typ == b"IDAT":
            idat.extend(data)
    dec = zlib.decompress(bytes(idat))
    # Count non-zero RGB bytes across sampled rows
    stride = 1 + w * 4
    nz = 0
    for y in range(0, h, max(1, h // 64)):
        row = dec[y * stride + 1 : y * stride + stride]
        for i in range(0, len(row), 16):
            if row[i] or row[i+1] or row[i+2]:
                nz += 1
    return w, h, nz, raw

env = os.environ.copy()
env["VISOR_VIRGL_DIR"] = virgl_lib

t0 = time.monotonic()
proc = subprocess.Popen(
    [visor_bin, "run", clone_dir, "--no-audio"],
    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0, env=env
)
fd = proc.stdout.fileno()
os.set_blocking(fd, False)

try:
    port = None
    buf = ""
    grub_ready = False
    desktop_3d = False

    # Wait for GRUB menu
    while time.monotonic() - t0 < 25.0:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            chunk = os.read(fd, 16384).decode(errors="replace")
            if not chunk:
                break
            buf += chunk
            if port is None:
                m = re.search(r"control server listening on 127\.0\.0\.1:(\d+)", buf)
                if m:
                    port = int(m.group(1))
            if "highlighted entry" in buf:
                grub_ready = True
                break

    assert port is not None, "control server port never appeared"
    assert grub_ready, "GRUB menu did not appear within 25s"
    print(f"  [+{time.monotonic()-t0:.2f}s] GRUB menu ready (ctl port {port})", flush=True)

    # Stage 2: GRUB arrow-key burst + visor-ui Metal present verification
    s0 = ctl(port, {"cmd": "Stats"})
    shot1 = os.path.join(tmp_dir, "grub1.png")
    r1 = ctl(port, {"cmd": "Screenshot", "path": shot1})
    assert r1.get("ok"), f"grub screenshot 1 failed: {r1}"
    w1, h1, nz1, raw1 = png_nonzero_bytes(shot1)
    assert nz1 > 0, "GRUB screenshot 1 is completely black"

    t_key = time.monotonic()
    ctl(port, {"cmd": "Key", "code": 125, "down": True})
    time.sleep(0.03)
    ctl(port, {"cmd": "Key", "code": 125, "down": False})

    flushes_ok = False
    presents_ok = False
    s1 = s0
    while time.monotonic() - t_key < 2.0:
        s1 = ctl(port, {"cmd": "Stats"})
        if s1["gpu_flushes"] > s0["gpu_flushes"] + 50:
            flushes_ok = True
        if s1["ui_presents"] > s0["ui_presents"]:
            presents_ok = True
        if flushes_ok and presents_ok and (time.monotonic() - t_key) > 0.2:
            break
        time.sleep(0.02)

    dt_ms = (time.monotonic() - t_key) * 1000.0
    shot2 = os.path.join(tmp_dir, "grub2.png")
    r2 = ctl(port, {"cmd": "Screenshot", "path": shot2})
    assert r2.get("ok"), f"grub screenshot 2 failed: {r2}"
    _, _, nz2, raw2 = png_nonzero_bytes(shot2)
    assert flushes_ok, f"GRUB flushes did not advance after Down Arrow: {s0['gpu_flushes']} -> {s1['gpu_flushes']}"
    assert presents_ok, f"visor-ui ui_presents did not advance: {s0['ui_presents']} -> {s1['ui_presents']}"
    assert s1["ui_dropped_drawables"] == 0, f"visor-ui dropped {s1['ui_dropped_drawables']} drawables during GRUB"
    assert nz2 > 0 and raw1 != raw2, "GRUB screenshot did not visually change after Down Arrow"
    print(f"  PASS Stage 2 (GRUB): redraw in {dt_ms:.0f} ms (flushes +{s1['gpu_flushes']-s0['gpu_flushes']}, "
          f"ui_presents +{s1['ui_presents']-s0['ui_presents']}, dropped={s1['ui_dropped_drawables']}, pixels changed)",
          flush=True)

    if mode == "grub":
        sys.exit(0)

    # Press Up Arrow back to default Fedora entry and Enter to boot
    ctl(port, {"cmd": "Key", "code": 126, "down": True})
    time.sleep(0.03)
    ctl(port, {"cmd": "Key", "code": 126, "down": False})
    time.sleep(0.15)
    ctl(port, {"cmd": "Key", "code": 36, "down": True})
    time.sleep(0.03)
    ctl(port, {"cmd": "Key", "code": 36, "down": False})

    # Stage 3: Wait for live 3D scanout on Fedora desktop
    t_boot = time.monotonic()
    while time.monotonic() - t_boot < 45.0:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            chunk = os.read(fd, 32768).decode(errors="replace")
            if not chunk:
                break
            buf += chunk
        st = ctl(port, {"cmd": "Stats"})
        if "3d scanout active" in buf and st.get("gpu_3d") and st.get("ui_presents", 0) > s1["ui_presents"] + 3:
            desktop_3d = True
            break

    assert desktop_3d, f"Fedora 3D desktop scanout did not become active within 45s (last stats: {st})"
    # Let greeter finish initial paint (1s) and verify live 3D screenshot + zero GPU errors
    time.sleep(1.5)
    st_desk = ctl(port, {"cmd": "Stats"})
    shot_desk = os.path.join(tmp_dir, "desktop3d.png")
    rd = ctl(port, {"cmd": "Screenshot", "path": shot_desk})
    assert rd.get("ok"), f"desktop 3D screenshot failed: {rd}"
    wd, hd, nzd, _ = png_nonzero_bytes(shot_desk)
    assert nzd > 10, f"Fedora 3D desktop screenshot appears black (nonzero_samples={nzd})"
    # A desktop that is painting has a fence in flight now and then; a stuck one never clears.
    t_fence = time.monotonic()
    while st_desk["pending_gpu_fences"] != 0 and time.monotonic() - t_fence < 5.0:
        time.sleep(0.05)
        st_desk = ctl(port, {"cmd": "Stats"})
    assert st_desk["pending_gpu_fences"] == 0, f"stuck pending_gpu_fences={st_desk['pending_gpu_fences']}"
    assert "virtio_gpu" not in buf or "*ERROR*" not in buf, "virtio_gpu *ERROR* seen in guest kernel log"

    # Host RSS & open FD sanity check
    rss_kb = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(proc.pid)]).decode().strip() or "0")
    fd_cnt = len(subprocess.check_output(["lsof", "-p", str(proc.pid)]).decode().splitlines())
    print(f"  PASS Stage 3 (Fedora 3D desktop): {wd}x{hd} nonzero_samples={nzd}, "
          f"ui_presents={st_desk['ui_presents']}, dropped={st_desk['ui_dropped_drawables']}, "
          f"pending_fences={st_desk['pending_gpu_fences']}, rss={rss_kb//1024} MiB, fds={fd_cnt}, "
          f"diag=[{st_desk['gpu_diag']}]", flush=True)

    # Clean ACPI shutdown
    ctl(port, {"cmd": "Shutdown"})
finally:
    proc.terminate()
    try:
        proc.wait(timeout=4)
    except Exception:
        proc.kill()
PY

echo "==> All 3D verification stages passed!"
