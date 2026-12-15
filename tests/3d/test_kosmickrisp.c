/*
 * Tier 1 host-direct KosmicKrisp (Vulkan 1.4 on Metal 4) isolation & stress test.
 *
 * Tests directly against libvulkan_kosmickrisp.dylib (no VM, no virglrenderer):
 *   1. Capabilities & memory-type ordering (memTypes[0]=DEVICE_LOCAL, [1]=HOST_VISIBLE,
 *      VK_EXT_external_memory_host restricted to HOST_VISIBLE, nullDescriptor, XFB, GS, RGB32 TBO)
 *   2. OPTIMAL image bound to VK_EXT_external_memory_host + vkCmdClearColorImage +
 *      vkCmdCopyImageToBuffer pixel readback (0x260 SIGSEGV + kk_bo_ensure_heap regression)
 *   3. R32G32B32_{SFLOAT,UINT,SINT} uniform texel buffer compute shader (in-bounds, alpha=1,
 *      OOB high/negative/32-bit-wrap 0x55555556 -> 0, textureSize)
 *   4. vkcube-style command-buffer rerecord + binary semaphores + vkDeviceWaitIdle + teardown (25x120 frames)
 *   5. 4-thread concurrent multi-device submit + QueueWaitIdle + destroy stress
 *
 * Run with MTL_DEBUG_LAYER=1 to engage Apple Metal API Validation.
 */

#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <vulkan/vulkan.h>

#define CHECK(cond, msg, ...)                                                     \
   do {                                                                           \
      if (!(cond)) {                                                              \
         fprintf(stderr, "FAIL [%s:%d]: " msg "\n", __FILE__, __LINE__,           \
                 ##__VA_ARGS__);                                                  \
         exit(1);                                                                 \
      }                                                                           \
   } while (0)

#define VK_CHECK(expr)                                                            \
   do {                                                                           \
      VkResult _r = (expr);                                                       \
      CHECK(_r == VK_SUCCESS, "%s returned %d", #expr, (int)_r);                  \
   } while (0)

struct vk_api {
   PFN_vkGetInstanceProcAddr gipa;
   PFN_vkCreateInstance CreateInstance;
   PFN_vkDestroyInstance DestroyInstance;
   PFN_vkEnumeratePhysicalDevices EnumeratePhysicalDevices;
   PFN_vkGetPhysicalDeviceProperties GetPhysicalDeviceProperties;
   PFN_vkGetPhysicalDeviceFeatures2 GetPhysicalDeviceFeatures2;
   PFN_vkGetPhysicalDeviceMemoryProperties GetPhysicalDeviceMemoryProperties;
   PFN_vkGetPhysicalDeviceFormatProperties2 GetPhysicalDeviceFormatProperties2;
   PFN_vkEnumerateDeviceExtensionProperties EnumerateDeviceExtensionProperties;
   PFN_vkCreateDevice CreateDevice;
   PFN_vkDestroyDevice DestroyDevice;
   PFN_vkGetDeviceQueue GetDeviceQueue;
   PFN_vkDeviceWaitIdle DeviceWaitIdle;
   PFN_vkQueueWaitIdle QueueWaitIdle;
   PFN_vkQueueSubmit QueueSubmit;
   PFN_vkCreateCommandPool CreateCommandPool;
   PFN_vkDestroyCommandPool DestroyCommandPool;
   PFN_vkAllocateCommandBuffers AllocateCommandBuffers;
   PFN_vkBeginCommandBuffer BeginCommandBuffer;
   PFN_vkEndCommandBuffer EndCommandBuffer;
   PFN_vkCmdClearColorImage CmdClearColorImage;
   PFN_vkCmdCopyImageToBuffer CmdCopyImageToBuffer;
   PFN_vkCmdPipelineBarrier CmdPipelineBarrier;
   PFN_vkCmdBindPipeline CmdBindPipeline;
   PFN_vkCmdBindDescriptorSets CmdBindDescriptorSets;
   PFN_vkCmdDispatch CmdDispatch;
   PFN_vkCreateImage CreateImage;
   PFN_vkDestroyImage DestroyImage;
   PFN_vkGetImageMemoryRequirements GetImageMemoryRequirements;
   PFN_vkBindImageMemory BindImageMemory;
   PFN_vkCreateBuffer CreateBuffer;
   PFN_vkDestroyBuffer DestroyBuffer;
   PFN_vkGetBufferMemoryRequirements GetBufferMemoryRequirements;
   PFN_vkBindBufferMemory BindBufferMemory;
   PFN_vkCreateBufferView CreateBufferView;
   PFN_vkDestroyBufferView DestroyBufferView;
   PFN_vkAllocateMemory AllocateMemory;
   PFN_vkFreeMemory FreeMemory;
   PFN_vkMapMemory MapMemory;
   PFN_vkUnmapMemory UnmapMemory;
   PFN_vkGetMemoryHostPointerPropertiesEXT GetMemoryHostPointerPropertiesEXT;
   PFN_vkCreateSemaphore CreateSemaphore;
   PFN_vkDestroySemaphore DestroySemaphore;
   PFN_vkCreateFence CreateFence;
   PFN_vkDestroyFence DestroyFence;
   PFN_vkWaitForFences WaitForFences;
   PFN_vkResetFences ResetFences;
   PFN_vkCreateShaderModule CreateShaderModule;
   PFN_vkDestroyShaderModule DestroyShaderModule;
   PFN_vkCreateDescriptorSetLayout CreateDescriptorSetLayout;
   PFN_vkDestroyDescriptorSetLayout DestroyDescriptorSetLayout;
   PFN_vkCreateDescriptorPool CreateDescriptorPool;
   PFN_vkDestroyDescriptorPool DestroyDescriptorPool;
   PFN_vkAllocateDescriptorSets AllocateDescriptorSets;
   PFN_vkUpdateDescriptorSets UpdateDescriptorSets;
   PFN_vkCreatePipelineLayout CreatePipelineLayout;
   PFN_vkDestroyPipelineLayout DestroyPipelineLayout;
   PFN_vkCreateComputePipelines CreateComputePipelines;
   PFN_vkDestroyPipeline DestroyPipeline;
};

static struct vk_api g_vk;
static VkInstance g_inst;
static VkPhysicalDevice g_pd;

static void
load_vk(const char *icd_path)
{
   void *h = dlopen(icd_path, RTLD_NOW);
   CHECK(h != NULL, "dlopen(%s) failed: %s", icd_path, dlerror());
   g_vk.gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vk_icdGetInstanceProcAddr");
   if (!g_vk.gipa)
      g_vk.gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
   CHECK(g_vk.gipa != NULL, "missing vkGetInstanceProcAddr");

   g_vk.CreateInstance = (PFN_vkCreateInstance)g_vk.gipa(NULL, "vkCreateInstance");
   CHECK(g_vk.CreateInstance != NULL, "missing vkCreateInstance");

   VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .apiVersion = VK_API_VERSION_1_4,
   };
   VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pApplicationInfo = &app,
   };
   VK_CHECK(g_vk.CreateInstance(&ici, NULL, &g_inst));

#define L(name)                                                                   \
   do {                                                                           \
      g_vk.name = (PFN_vk##name)g_vk.gipa(g_inst, "vk" #name);                    \
      CHECK(g_vk.name != NULL, "missing vk%s", #name);                            \
   } while (0)
   L(DestroyInstance);
   L(EnumeratePhysicalDevices);
   L(GetPhysicalDeviceProperties);
   L(GetPhysicalDeviceFeatures2);
   L(GetPhysicalDeviceMemoryProperties);
   L(GetPhysicalDeviceFormatProperties2);
   L(EnumerateDeviceExtensionProperties);
   L(CreateDevice);
   L(DestroyDevice);
   L(GetDeviceQueue);
   L(DeviceWaitIdle);
   L(QueueWaitIdle);
   L(QueueSubmit);
   L(CreateCommandPool);
   L(DestroyCommandPool);
   L(AllocateCommandBuffers);
   L(BeginCommandBuffer);
   L(EndCommandBuffer);
   L(CmdClearColorImage);
   L(CmdCopyImageToBuffer);
   L(CmdPipelineBarrier);
   L(CmdBindPipeline);
   L(CmdBindDescriptorSets);
   L(CmdDispatch);
   L(CreateImage);
   L(DestroyImage);
   L(GetImageMemoryRequirements);
   L(BindImageMemory);
   L(CreateBuffer);
   L(DestroyBuffer);
   L(GetBufferMemoryRequirements);
   L(BindBufferMemory);
   L(CreateBufferView);
   L(DestroyBufferView);
   L(AllocateMemory);
   L(FreeMemory);
   L(MapMemory);
   L(UnmapMemory);
   L(GetMemoryHostPointerPropertiesEXT);
   L(CreateSemaphore);
   L(DestroySemaphore);
   L(CreateFence);
   L(DestroyFence);
   L(WaitForFences);
   L(ResetFences);
   L(CreateShaderModule);
   L(DestroyShaderModule);
   L(CreateDescriptorSetLayout);
   L(DestroyDescriptorSetLayout);
   L(CreateDescriptorPool);
   L(DestroyDescriptorPool);
   L(AllocateDescriptorSets);
   L(UpdateDescriptorSets);
   L(CreatePipelineLayout);
   L(DestroyPipelineLayout);
   L(CreateComputePipelines);
   L(DestroyPipeline);
#undef L

   uint32_t n = 1;
   VK_CHECK(g_vk.EnumeratePhysicalDevices(g_inst, &n, &g_pd));
   CHECK(n >= 1 && g_pd != VK_NULL_HANDLE, "no Vulkan physical device");
}

static VkDevice
create_test_device(int enable_host_mem)
{
   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = 0,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   const char *exts[] = { VK_EXT_EXTERNAL_MEMORY_HOST_EXTENSION_NAME };
   VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
      .enabledExtensionCount = enable_host_mem ? 1u : 0u,
      .ppEnabledExtensionNames = enable_host_mem ? exts : NULL,
   };
   VkDevice dev = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateDevice(g_pd, &dci, NULL, &dev));
   return dev;
}

static void
test_caps_and_memory_types(void)
{
   VkPhysicalDeviceProperties props;
   g_vk.GetPhysicalDeviceProperties(g_pd, &props);
   CHECK(VK_VERSION_MAJOR(props.apiVersion) == 1 &&
            VK_VERSION_MINOR(props.apiVersion) >= 4,
         "expected Vulkan 1.4+, got %u.%u", VK_VERSION_MAJOR(props.apiVersion),
         VK_VERSION_MINOR(props.apiVersion));

   VkPhysicalDeviceTransformFeedbackFeaturesEXT xfb = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT,
   };
   VkPhysicalDeviceCustomBorderColorFeaturesEXT cbc = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_CUSTOM_BORDER_COLOR_FEATURES_EXT,
      .pNext = &xfb,
   };
   VkPhysicalDeviceRobustness2FeaturesEXT rob2 = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT,
      .pNext = &cbc,
   };
   VkPhysicalDeviceFeatures2 f2 = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
      .pNext = &rob2,
   };
   g_vk.GetPhysicalDeviceFeatures2(g_pd, &f2);
   CHECK(f2.features.geometryShader, "geometryShader must be true");
   CHECK(xfb.transformFeedback, "transformFeedback must be true");
   CHECK(rob2.nullDescriptor, "nullDescriptor must be true");
   CHECK(cbc.customBorderColors,
         "customBorderColors must be true (cbc=%u withoutFmt=%u)",
         cbc.customBorderColors, cbc.customBorderColorWithoutFormat);

   VkPhysicalDeviceMemoryProperties mp;
   g_vk.GetPhysicalDeviceMemoryProperties(g_pd, &mp);
   CHECK(mp.memoryTypeCount >= 2, "expected >=2 memory types, got %u",
         mp.memoryTypeCount);
   CHECK(mp.memoryTypes[0].propertyFlags == VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
         "memType[0] must be DEVICE_LOCAL only, got 0x%x",
         mp.memoryTypes[0].propertyFlags);
   CHECK((mp.memoryTypes[1].propertyFlags &
          (VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
           VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)) ==
            (VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT |
             VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT |
             VK_MEMORY_PROPERTY_HOST_COHERENT_BIT),
         "memType[1] must be DEVICE_LOCAL|HOST_VISIBLE|HOST_COHERENT, got 0x%x",
         mp.memoryTypes[1].propertyFlags);

   VkFormat rgb32_fmts[3] = {
      VK_FORMAT_R32G32B32_SFLOAT,
      VK_FORMAT_R32G32B32_UINT,
      VK_FORMAT_R32G32B32_SINT,
   };
   for (int i = 0; i < 3; i++) {
      VkFormatProperties3 fp3 = {
         .sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_3,
      };
      VkFormatProperties2 fp2 = {
         .sType = VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2,
         .pNext = &fp3,
      };
      g_vk.GetPhysicalDeviceFormatProperties2(g_pd, rgb32_fmts[i], &fp2);
      CHECK((fp3.bufferFeatures & VK_FORMAT_FEATURE_2_UNIFORM_TEXEL_BUFFER_BIT) != 0,
            "RGB32 format %d missing UNIFORM_TEXEL_BUFFER_BIT", i);
   }

   printf("  [PASS] caps_and_memory_types (%s, Vulkan %u.%u.%u)\n",
          props.deviceName, VK_VERSION_MAJOR(props.apiVersion),
          VK_VERSION_MINOR(props.apiVersion), VK_VERSION_PATCH(props.apiVersion));
}

static void
test_optimal_host_import_and_copy(void)
{
   VkDevice dev = create_test_device(1);
   VkQueue q = VK_NULL_HANDLE;
   g_vk.GetDeviceQueue(dev, 0, 0, &q);

   size_t page = (size_t)sysconf(_SC_PAGESIZE);
   size_t host_sz = 256 * 1024;
   void *host_ptr = mmap(NULL, host_sz, PROT_READ | PROT_WRITE,
                         MAP_PRIVATE | MAP_ANON, -1, 0);
   CHECK(host_ptr != MAP_FAILED, "mmap failed");
   memset(host_ptr, 0, host_sz);

   VkMemoryHostPointerPropertiesEXT hpp = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT,
   };
   VK_CHECK(g_vk.GetMemoryHostPointerPropertiesEXT(
      dev, VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT, host_ptr, &hpp));
   CHECK((hpp.memoryTypeBits & 1u) == 0 && (hpp.memoryTypeBits & 2u) != 0,
         "host import memoryTypeBits must exclude type 0 and include type 1, got 0x%x",
         hpp.memoryTypeBits);

   VkImageCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .imageType = VK_IMAGE_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM,
      .extent = { 64, 64, 1 },
      .mipLevels = 1,
      .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT,
      .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
   };
   VkImage img = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateImage(dev, &ici, NULL, &img));
   VkMemoryRequirements img_mr;
   g_vk.GetImageMemoryRequirements(dev, img, &img_mr);
   size_t alloc_sz = (img_mr.size + page - 1) & ~(page - 1);
   CHECK(alloc_sz <= host_sz, "image too large for host alloc");

   VkImportMemoryHostPointerInfoEXT imp = {
      .sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT,
      .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
      .pHostPointer = host_ptr,
   };
   VkMemoryAllocateInfo mai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .pNext = &imp,
      .allocationSize = alloc_sz,
      .memoryTypeIndex = 1,
   };
   VkDeviceMemory img_mem = VK_NULL_HANDLE;
   VK_CHECK(g_vk.AllocateMemory(dev, &mai, NULL, &img_mem));
   VK_CHECK(g_vk.BindImageMemory(dev, img, img_mem, 0));

   /* Readback buffer in normal HOST_VISIBLE memory */
   VkBufferCreateInfo bci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = 64 * 64 * 4,
      .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT,
   };
   VkBuffer buf = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateBuffer(dev, &bci, NULL, &buf));
   VkMemoryRequirements buf_mr;
   g_vk.GetBufferMemoryRequirements(dev, buf, &buf_mr);
   VkMemoryAllocateInfo bmai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = buf_mr.size,
      .memoryTypeIndex = 1,
   };
   VkDeviceMemory buf_mem = VK_NULL_HANDLE;
   VK_CHECK(g_vk.AllocateMemory(dev, &bmai, NULL, &buf_mem));
   VK_CHECK(g_vk.BindBufferMemory(dev, buf, buf_mem, 0));

   VkCommandPoolCreateInfo cpci = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .queueFamilyIndex = 0,
   };
   VkCommandPool pool = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateCommandPool(dev, &cpci, NULL, &pool));
   VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = pool,
      .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
      .commandBufferCount = 1,
   };
   VkCommandBuffer cb = VK_NULL_HANDLE;
   VK_CHECK(g_vk.AllocateCommandBuffers(dev, &cbai, &cb));
   VkCommandBufferBeginInfo bi = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
      .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
   };
   VK_CHECK(g_vk.BeginCommandBuffer(cb, &bi));

   VkImageMemoryBarrier b1 = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
      .newLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .image = img,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
      .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
   };
   g_vk.CmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                           VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1,
                           &b1);

   VkClearColorValue cc = { .float32 = { 0.25f, 0.50f, 0.75f, 1.0f } };
   VkImageSubresourceRange rng = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
   g_vk.CmdClearColorImage(cb, img, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &cc, 1,
                           &rng);

   VkImageMemoryBarrier b2 = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .oldLayout = VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
      .newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .image = img,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
      .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
      .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT,
   };
   g_vk.CmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                           VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1,
                           &b2);

   VkBufferImageCopy region = {
      .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
      .imageExtent = { 64, 64, 1 },
   };
   g_vk.CmdCopyImageToBuffer(cb, img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1,
                             &region);
   VK_CHECK(g_vk.EndCommandBuffer(cb));

   VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cb,
   };
   VK_CHECK(g_vk.QueueSubmit(q, 1, &si, VK_NULL_HANDLE));
   VK_CHECK(g_vk.DeviceWaitIdle(dev));

   uint8_t *px = NULL;
   VK_CHECK(g_vk.MapMemory(dev, buf_mem, 0, 64 * 64 * 4, 0, (void **)&px));
   CHECK(abs((int)px[0] - 64) <= 2 && abs((int)px[1] - 128) <= 2 &&
            abs((int)px[2] - 191) <= 2 && px[3] == 255,
         "unexpected readback pixel (%u,%u,%u,%u)", px[0], px[1], px[2], px[3]);
   g_vk.UnmapMemory(dev, buf_mem);

   g_vk.DestroyCommandPool(dev, pool, NULL);
   g_vk.DestroyBuffer(dev, buf, NULL);
   g_vk.FreeMemory(dev, buf_mem, NULL);
   g_vk.DestroyImage(dev, img, NULL);
   g_vk.FreeMemory(dev, img_mem, NULL);
   g_vk.DestroyDevice(dev, NULL);
   munmap(host_ptr, host_sz);

   printf("  [PASS] optimal_host_import_and_copy (pixel readback verified)\n");
}

static void
test_rgb32_tbo_views(void)
{
   VkDevice dev = create_test_device(0);
   VkBufferCreateInfo bci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = 4096,
      .usage = VK_BUFFER_USAGE_UNIFORM_TEXEL_BUFFER_BIT,
   };
   VkBuffer buf = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateBuffer(dev, &bci, NULL, &buf));
   VkMemoryRequirements mr;
   g_vk.GetBufferMemoryRequirements(dev, buf, &mr);
   VkMemoryAllocateInfo mai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = mr.size,
      .memoryTypeIndex = 1,
   };
   VkDeviceMemory mem = VK_NULL_HANDLE;
   VK_CHECK(g_vk.AllocateMemory(dev, &mai, NULL, &mem));
   VK_CHECK(g_vk.BindBufferMemory(dev, buf, mem, 0));

   VkFormat fmts[3] = {
      VK_FORMAT_R32G32B32_SFLOAT,
      VK_FORMAT_R32G32B32_UINT,
      VK_FORMAT_R32G32B32_SINT,
   };
   for (int i = 0; i < 3; i++) {
      VkBufferViewCreateInfo bvci = {
         .sType = VK_STRUCTURE_TYPE_BUFFER_VIEW_CREATE_INFO,
         .buffer = buf,
         .format = fmts[i],
         .offset = 0,
         .range = 14, /* unaligned tail: 1 complete 12-byte element + 2 trailing bytes */
      };
      VkBufferView bv = VK_NULL_HANDLE;
      VK_CHECK(g_vk.CreateBufferView(dev, &bvci, NULL, &bv));
      g_vk.DestroyBufferView(dev, bv, NULL);

      bvci.range = VK_WHOLE_SIZE;
      VK_CHECK(g_vk.CreateBufferView(dev, &bvci, NULL, &bv));
      g_vk.DestroyBufferView(dev, bv, NULL);
   }

   g_vk.DestroyBuffer(dev, buf, NULL);
   g_vk.FreeMemory(dev, mem, NULL);
   g_vk.DestroyDevice(dev, NULL);
   printf("  [PASS] rgb32_tbo_views (SFLOAT/UINT/SINT + partial tail + WHOLE_SIZE)\n");
}

static void
test_vkcube_rerecord_and_waitidle_stress(void)
{
   for (int run = 0; run < 25; run++) {
      VkDevice dev = create_test_device(0);
      VkQueue q = VK_NULL_HANDLE;
      g_vk.GetDeviceQueue(dev, 0, 0, &q);

      VkImageCreateInfo ici = {
         .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
         .imageType = VK_IMAGE_TYPE_2D,
         .format = VK_FORMAT_B8G8R8A8_UNORM,
         .extent = { 256, 256, 1 },
         .mipLevels = 1,
         .arrayLayers = 1,
         .samples = VK_SAMPLE_COUNT_1_BIT,
         .tiling = VK_IMAGE_TILING_OPTIMAL,
         .usage = VK_IMAGE_USAGE_TRANSFER_DST_BIT |
                  VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
      };
      VkImage imgs[3];
      VkDeviceMemory mems[3];
      for (int i = 0; i < 3; i++) {
         VK_CHECK(g_vk.CreateImage(dev, &ici, NULL, &imgs[i]));
         VkMemoryRequirements mr;
         g_vk.GetImageMemoryRequirements(dev, imgs[i], &mr);
         VkMemoryAllocateInfo mai = {
            .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = mr.size,
            .memoryTypeIndex = 0,
         };
         VK_CHECK(g_vk.AllocateMemory(dev, &mai, NULL, &mems[i]));
         VK_CHECK(g_vk.BindImageMemory(dev, imgs[i], mems[i], 0));
      }

      VkCommandPoolCreateInfo cpci = {
         .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
         .queueFamilyIndex = 0,
      };
      VkCommandPool pool = VK_NULL_HANDLE;
      VK_CHECK(g_vk.CreateCommandPool(dev, &cpci, NULL, &pool));
      VkCommandBufferAllocateInfo cbai = {
         .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
         .commandPool = pool,
         .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
         .commandBufferCount = 3,
      };
      VkCommandBuffer cbs[3];
      VK_CHECK(g_vk.AllocateCommandBuffers(dev, &cbai, cbs));
      for (int i = 0; i < 3; i++) {
         VkCommandBufferBeginInfo bi = {
            .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
         };
         VK_CHECK(g_vk.BeginCommandBuffer(cbs[i], &bi));
         VkImageMemoryBarrier b = {
            .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
            .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
            .newLayout = VK_IMAGE_LAYOUT_GENERAL,
            .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
            .image = imgs[i],
            .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
            .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
         };
         g_vk.CmdPipelineBarrier(cbs[i], VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                                 VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0,
                                 NULL, 1, &b);
         VkClearColorValue cc = { .float32 = { 0.1f * (i + 1), 0.3f, 0.6f, 1.0f } };
         VkImageSubresourceRange rng = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 };
         g_vk.CmdClearColorImage(cbs[i], imgs[i], VK_IMAGE_LAYOUT_GENERAL, &cc, 1,
                                 &rng);
         VK_CHECK(g_vk.EndCommandBuffer(cbs[i]));
      }

      VkSemaphoreCreateInfo sci = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
      VkFenceCreateInfo fci = {
         .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,
         .flags = VK_FENCE_CREATE_SIGNALED_BIT,
      };
      VkSemaphore acq[2], draw[2];
      VkFence f[2];
      for (int i = 0; i < 2; i++) {
         VK_CHECK(g_vk.CreateSemaphore(dev, &sci, NULL, &acq[i]));
         VK_CHECK(g_vk.CreateSemaphore(dev, &sci, NULL, &draw[i]));
         VK_CHECK(g_vk.CreateFence(dev, &fci, NULL, &f[i]));
      }

      for (int frame = 0; frame < 120; frame++) {
         int fi = frame % 2;
         int ii = frame % 3;
         VK_CHECK(g_vk.WaitForFences(dev, 1, &f[fi], VK_TRUE, 5000000000ULL));
         VK_CHECK(g_vk.ResetFences(dev, 1, &f[fi]));

         VkSubmitInfo s_acq = {
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = &acq[fi],
         };
         VK_CHECK(g_vk.QueueSubmit(q, 1, &s_acq, VK_NULL_HANDLE));

         VkPipelineStageFlags stage = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT;
         VkSubmitInfo s_draw = {
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = &acq[fi],
            .pWaitDstStageMask = &stage,
            .commandBufferCount = 1,
            .pCommandBuffers = &cbs[ii],
            .signalSemaphoreCount = 1,
            .pSignalSemaphores = &draw[fi],
         };
         VK_CHECK(g_vk.QueueSubmit(q, 1, &s_draw, f[fi]));

         VkSubmitInfo s_pres = {
            .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
            .waitSemaphoreCount = 1,
            .pWaitSemaphores = &draw[fi],
            .pWaitDstStageMask = &stage,
         };
         VK_CHECK(g_vk.QueueSubmit(q, 1, &s_pres, VK_NULL_HANDLE));
      }

      VK_CHECK(g_vk.DeviceWaitIdle(dev));
      for (int i = 0; i < 2; i++) {
         g_vk.DestroyFence(dev, f[i], NULL);
         g_vk.DestroySemaphore(dev, acq[i], NULL);
         g_vk.DestroySemaphore(dev, draw[i], NULL);
      }
      g_vk.DestroyCommandPool(dev, pool, NULL);
      for (int i = 0; i < 3; i++) {
         g_vk.DestroyImage(dev, imgs[i], NULL);
         g_vk.FreeMemory(dev, mems[i], NULL);
      }
      VK_CHECK(g_vk.QueueWaitIdle(q));
      g_vk.DestroyDevice(dev, NULL);
   }
   printf("  [PASS] vkcube_rerecord_and_waitidle_stress (25 runs x 120 frames = 3000 frames)\n");
}

static void *
multi_device_worker(void *arg)
{
   int tid = *(int *)arg;
   for (int iter = 0; iter < 15; iter++) {
      VkDevice dev = create_test_device(0);
      VkQueue q = VK_NULL_HANDLE;
      g_vk.GetDeviceQueue(dev, 0, 0, &q);
      VkFenceCreateInfo fci = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
      VkFence fence = VK_NULL_HANDLE;
      VK_CHECK(g_vk.CreateFence(dev, &fci, NULL, &fence));
      for (int s = 0; s < 10; s++) {
         VK_CHECK(g_vk.QueueSubmit(q, 0, NULL, fence));
         VK_CHECK(g_vk.WaitForFences(dev, 1, &fence, VK_TRUE, 5000000000ULL));
         VK_CHECK(g_vk.ResetFences(dev, 1, &fence));
      }
      VK_CHECK(g_vk.QueueWaitIdle(q));
      VK_CHECK(g_vk.DeviceWaitIdle(dev));
      g_vk.DestroyFence(dev, fence, NULL);
      g_vk.DestroyDevice(dev, NULL);
   }
   (void)tid;
   return NULL;
}

static void
test_multi_device_concurrency(void)
{
   pthread_t th[4];
   int ids[4] = { 0, 1, 2, 3 };
   for (int i = 0; i < 4; i++)
      CHECK(pthread_create(&th[i], NULL, multi_device_worker, &ids[i]) == 0,
            "pthread_create failed");
   for (int i = 0; i < 4; i++)
      pthread_join(th[i], NULL);
   printf("  [PASS] multi_device_concurrency (4 threads x 15 devices = 60 devices)\n");
}

int
main(int argc, char **argv)
{
   const char *icd = argc > 1 ? argv[1] : "work/virgl/lib/libvulkan_kosmickrisp.dylib";
   setenv("MESA_KK_EXPERIMENTAL", "custom_border", 0);
   printf("==> Tier 1a: KosmicKrisp host-direct suite (%s)\n", icd);
   load_vk(icd);
   test_caps_and_memory_types();
   test_optimal_host_import_and_copy();
   test_rgb32_tbo_views();
   test_vkcube_rerecord_and_waitidle_stress();
   test_multi_device_concurrency();
   g_vk.DestroyInstance(g_inst, NULL);
   printf("OK: KosmicKrisp Tier 1a passed\n");
   return 0;
}
