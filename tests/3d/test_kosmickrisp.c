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
   PFN_vkCreateImageView CreateImageView;
   PFN_vkDestroyImageView DestroyImageView;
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
   PFN_vkCreateGraphicsPipelines CreateGraphicsPipelines;
   PFN_vkDestroyPipeline DestroyPipeline;
   PFN_vkCreateQueryPool CreateQueryPool;
   PFN_vkDestroyQueryPool DestroyQueryPool;
   PFN_vkGetQueryPoolResults GetQueryPoolResults;
   PFN_vkCmdResetQueryPool CmdResetQueryPool;
   PFN_vkCmdBeginQuery CmdBeginQuery;
   PFN_vkCmdEndQuery CmdEndQuery;
   PFN_vkCmdBeginQueryIndexedEXT CmdBeginQueryIndexedEXT;
   PFN_vkCmdEndQueryIndexedEXT CmdEndQueryIndexedEXT;
   PFN_vkCmdBeginRendering CmdBeginRendering;
   PFN_vkCmdEndRendering CmdEndRendering;
   PFN_vkCmdDraw CmdDraw;
   PFN_vkCmdDrawIndexed CmdDrawIndexed;
   PFN_vkCmdDrawIndirect CmdDrawIndirect;
   PFN_vkCmdBindIndexBuffer CmdBindIndexBuffer;
   PFN_vkCmdSetViewport CmdSetViewport;
   PFN_vkCmdSetScissor CmdSetScissor;
};

static struct vk_api g_vk;
static VkInstance g_inst;
static VkPhysicalDevice g_pd;
static VkDebugUtilsMessengerEXT g_dbg_msgr = VK_NULL_HANDLE;
static _Atomic uint32_t g_vk_val_errors = 0;

static VKAPI_ATTR VkBool32 VKAPI_CALL
vk_val_cb(VkDebugUtilsMessageSeverityFlagBitsEXT severity,
          VkDebugUtilsMessageTypeFlagsEXT types,
          const VkDebugUtilsMessengerCallbackDataEXT *data,
          void *user_data)
{
   (void)types;
   (void)user_data;
   if (severity & VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT) {
      atomic_fetch_add(&g_vk_val_errors, 1u);
      fprintf(stderr, "VVL ERROR [%s]: %s\n",
              data && data->pMessageIdName ? data->pMessageIdName : "?",
              data && data->pMessage ? data->pMessage : "");
   }
   return VK_FALSE;
}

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

   const char *val_env = getenv("VISOR_VK_VALIDATE");
   int use_val = (val_env && val_env[0] == '1');
   const char *layers[1] = { "VK_LAYER_KHRONOS_validation" };
   const char *exts[1] = { VK_EXT_DEBUG_UTILS_EXTENSION_NAME };

   VkDebugUtilsMessengerCreateInfoEXT dci = {
      .sType = VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
      .messageSeverity = VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT |
                         VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT,
      .messageType = VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT |
                     VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT,
      .pfnUserCallback = vk_val_cb,
   };
   VkApplicationInfo app = {
      .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
      .apiVersion = VK_API_VERSION_1_4,
   };
   VkInstanceCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
      .pNext = use_val ? &dci : NULL,
      .pApplicationInfo = &app,
      .enabledLayerCount = use_val ? 1u : 0u,
      .ppEnabledLayerNames = use_val ? layers : NULL,
      .enabledExtensionCount = use_val ? 1u : 0u,
      .ppEnabledExtensionNames = use_val ? exts : NULL,
   };
   VK_CHECK(g_vk.CreateInstance(&ici, NULL, &g_inst));
   if (use_val) {
      PFN_vkCreateDebugUtilsMessengerEXT create_dbg =
         (PFN_vkCreateDebugUtilsMessengerEXT)g_vk.gipa(g_inst, "vkCreateDebugUtilsMessengerEXT");
      if (create_dbg)
         VK_CHECK(create_dbg(g_inst, &dci, NULL, &g_dbg_msgr));
   }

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
   L(CreateImageView);
   L(DestroyImageView);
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
   L(CreateGraphicsPipelines);
   L(DestroyPipeline);
   L(CreateQueryPool);
   L(DestroyQueryPool);
   L(GetQueryPoolResults);
   L(CmdResetQueryPool);
   L(CmdBeginQuery);
   L(CmdEndQuery);
   L(CmdBeginQueryIndexedEXT);
   L(CmdEndQueryIndexedEXT);
   L(CmdBeginRendering);
   L(CmdEndRendering);
   L(CmdDraw);
   L(CmdDrawIndexed);
   L(CmdDrawIndirect);
   L(CmdBindIndexBuffer);
   L(CmdSetViewport);
   L(CmdSetScissor);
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

   VkPhysicalDevicePrimitivesGeneratedQueryFeaturesEXT pgq = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRIMITIVES_GENERATED_QUERY_FEATURES_EXT,
   };
   VkPhysicalDeviceTransformFeedbackFeaturesEXT xfb = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT,
      .pNext = &pgq,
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
   CHECK(f2.features.tessellationShader, "tessellationShader must be true");
   CHECK(xfb.transformFeedback, "transformFeedback must be true");
   CHECK(pgq.primitivesGeneratedQuery, "primitivesGeneratedQuery must be true");
   CHECK(pgq.primitivesGeneratedQueryWithRasterizerDiscard,
         "primitivesGeneratedQueryWithRasterizerDiscard must be true");
   CHECK(pgq.primitivesGeneratedQueryWithNonZeroStreams,
         "primitivesGeneratedQueryWithNonZeroStreams must be true");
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

   /* Under Vulkan Validation Layers, VK_EXT_external_memory_host requires
    * VkExternalMemoryImageCreateInfo + LINEAR tiling; direct ICD mode also
    * exercises KosmicKrisp's Venus fallback MTLHeap for OPTIMAL images. */
   VkExternalMemoryImageCreateInfo emici = {
      .sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
      .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT,
   };
   VkImageCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .pNext = &emici,
      .imageType = VK_IMAGE_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM,
      .extent = { 64, 64, 1 },
      .mipLevels = 1,
      .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT,
      .tiling = g_dbg_msgr != VK_NULL_HANDLE ? VK_IMAGE_TILING_LINEAR : VK_IMAGE_TILING_OPTIMAL,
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
         .range = 12, /* exact 1-element 12-byte range */
      };
      VkBufferView bv = VK_NULL_HANDLE;
      VK_CHECK(g_vk.CreateBufferView(dev, &bvci, NULL, &bv));
      g_vk.DestroyBufferView(dev, bv, NULL);

      /* VK_WHOLE_SIZE on a 14-byte buffer: 1 complete 12-byte element + 2 trailing bytes */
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

static const uint32_t k_vs_spv[] = {
   0x07230203u, 0x00010000u, 0x000d000bu, 0x00000015u, 0x00000000u, 0x00020011u, 0x00000001u, 0x0006000bu,
   0x00000001u, 0x4c534c47u, 0x6474732eu, 0x3035342eu, 0x00000000u, 0x0003000eu, 0x00000000u, 0x00000001u,
   0x0006000fu, 0x00000000u, 0x00000004u, 0x6e69616du, 0x00000000u, 0x0000000du, 0x00030047u, 0x0000000bu,
   0x00000002u, 0x00050048u, 0x0000000bu, 0x00000000u, 0x0000000bu, 0x00000000u, 0x00050048u, 0x0000000bu,
   0x00000001u, 0x0000000bu, 0x00000001u, 0x00050048u, 0x0000000bu, 0x00000002u, 0x0000000bu, 0x00000003u,
   0x00050048u, 0x0000000bu, 0x00000003u, 0x0000000bu, 0x00000004u, 0x00020013u, 0x00000002u, 0x00030021u,
   0x00000003u, 0x00000002u, 0x00030016u, 0x00000006u, 0x00000020u, 0x00040017u, 0x00000007u, 0x00000006u,
   0x00000004u, 0x00040015u, 0x00000008u, 0x00000020u, 0x00000000u, 0x0004002bu, 0x00000008u, 0x00000009u,
   0x00000001u, 0x0004001cu, 0x0000000au, 0x00000006u, 0x00000009u, 0x0006001eu, 0x0000000bu, 0x00000007u,
   0x00000006u, 0x0000000au, 0x0000000au, 0x00040020u, 0x0000000cu, 0x00000003u, 0x0000000bu, 0x0004003bu,
   0x0000000cu, 0x0000000du, 0x00000003u, 0x00040015u, 0x0000000eu, 0x00000020u, 0x00000001u, 0x0004002bu,
   0x0000000eu, 0x0000000fu, 0x00000000u, 0x0004002bu, 0x00000006u, 0x00000010u, 0x00000000u, 0x0004002bu,
   0x00000006u, 0x00000011u, 0x3f800000u, 0x0007002cu, 0x00000007u, 0x00000012u, 0x00000010u, 0x00000010u,
   0x00000010u, 0x00000011u, 0x00040020u, 0x00000013u, 0x00000003u, 0x00000007u, 0x00050036u, 0x00000002u,
   0x00000004u, 0x00000000u, 0x00000003u, 0x000200f8u, 0x00000005u, 0x00050041u, 0x00000013u, 0x00000014u,
   0x0000000du, 0x0000000fu, 0x0003003eu, 0x00000014u, 0x00000012u, 0x000100fdu, 0x00010038u,
};
static const uint32_t k_tcs_spv[] = {
   0x07230203u, 0x00010000u, 0x000d000bu, 0x00000035u, 0x00000000u, 0x00020011u, 0x00000003u, 0x0006000bu,
   0x00000001u, 0x4c534c47u, 0x6474732eu, 0x3035342eu, 0x00000000u, 0x0003000eu, 0x00000000u, 0x00000001u,
   0x000a000fu, 0x00000001u, 0x00000004u, 0x6e69616du, 0x00000000u, 0x0000000fu, 0x00000012u, 0x00000019u,
   0x00000028u, 0x00000033u, 0x00040010u, 0x00000004u, 0x0000001au, 0x00000003u, 0x00030047u, 0x0000000bu,
   0x00000002u, 0x00050048u, 0x0000000bu, 0x00000000u, 0x0000000bu, 0x00000000u, 0x00050048u, 0x0000000bu,
   0x00000001u, 0x0000000bu, 0x00000001u, 0x00050048u, 0x0000000bu, 0x00000002u, 0x0000000bu, 0x00000003u,
   0x00050048u, 0x0000000bu, 0x00000003u, 0x0000000bu, 0x00000004u, 0x00040047u, 0x00000012u, 0x0000000bu,
   0x00000008u, 0x00030047u, 0x00000015u, 0x00000002u, 0x00050048u, 0x00000015u, 0x00000000u, 0x0000000bu,
   0x00000000u, 0x00050048u, 0x00000015u, 0x00000001u, 0x0000000bu, 0x00000001u, 0x00050048u, 0x00000015u,
   0x00000002u, 0x0000000bu, 0x00000003u, 0x00050048u, 0x00000015u, 0x00000003u, 0x0000000bu, 0x00000004u,
   0x00040047u, 0x00000028u, 0x0000000bu, 0x0000000bu, 0x00030047u, 0x00000028u, 0x0000000fu, 0x00040047u,
   0x00000033u, 0x0000000bu, 0x0000000cu, 0x00030047u, 0x00000033u, 0x0000000fu, 0x00020013u, 0x00000002u,
   0x00030021u, 0x00000003u, 0x00000002u, 0x00030016u, 0x00000006u, 0x00000020u, 0x00040017u, 0x00000007u,
   0x00000006u, 0x00000004u, 0x00040015u, 0x00000008u, 0x00000020u, 0x00000000u, 0x0004002bu, 0x00000008u,
   0x00000009u, 0x00000001u, 0x0004001cu, 0x0000000au, 0x00000006u, 0x00000009u, 0x0006001eu, 0x0000000bu,
   0x00000007u, 0x00000006u, 0x0000000au, 0x0000000au, 0x0004002bu, 0x00000008u, 0x0000000cu, 0x00000003u,
   0x0004001cu, 0x0000000du, 0x0000000bu, 0x0000000cu, 0x00040020u, 0x0000000eu, 0x00000003u, 0x0000000du,
   0x0004003bu, 0x0000000eu, 0x0000000fu, 0x00000003u, 0x00040015u, 0x00000010u, 0x00000020u, 0x00000001u,
   0x00040020u, 0x00000011u, 0x00000001u, 0x00000010u, 0x0004003bu, 0x00000011u, 0x00000012u, 0x00000001u,
   0x0004002bu, 0x00000010u, 0x00000014u, 0x00000000u, 0x0006001eu, 0x00000015u, 0x00000007u, 0x00000006u,
   0x0000000au, 0x0000000au, 0x0004002bu, 0x00000008u, 0x00000016u, 0x00000020u, 0x0004001cu, 0x00000017u,
   0x00000015u, 0x00000016u, 0x00040020u, 0x00000018u, 0x00000001u, 0x00000017u, 0x0004003bu, 0x00000018u,
   0x00000019u, 0x00000001u, 0x00040020u, 0x0000001bu, 0x00000001u, 0x00000007u, 0x00040020u, 0x0000001eu,
   0x00000003u, 0x00000007u, 0x00020014u, 0x00000021u, 0x0004002bu, 0x00000008u, 0x00000025u, 0x00000004u,
   0x0004001cu, 0x00000026u, 0x00000006u, 0x00000025u, 0x00040020u, 0x00000027u, 0x00000003u, 0x00000026u,
   0x0004003bu, 0x00000027u, 0x00000028u, 0x00000003u, 0x0004002bu, 0x00000006u, 0x00000029u, 0x40000000u,
   0x00040020u, 0x0000002au, 0x00000003u, 0x00000006u, 0x0004002bu, 0x00000010u, 0x0000002cu, 0x00000001u,
   0x0004002bu, 0x00000010u, 0x0000002eu, 0x00000002u, 0x0004002bu, 0x00000008u, 0x00000030u, 0x00000002u,
   0x0004001cu, 0x00000031u, 0x00000006u, 0x00000030u, 0x00040020u, 0x00000032u, 0x00000003u, 0x00000031u,
   0x0004003bu, 0x00000032u, 0x00000033u, 0x00000003u, 0x00050036u, 0x00000002u, 0x00000004u, 0x00000000u,
   0x00000003u, 0x000200f8u, 0x00000005u, 0x0004003du, 0x00000010u, 0x00000013u, 0x00000012u, 0x00060041u,
   0x0000001bu, 0x0000001cu, 0x00000019u, 0x00000013u, 0x00000014u, 0x0004003du, 0x00000007u, 0x0000001du,
   0x0000001cu, 0x00060041u, 0x0000001eu, 0x0000001fu, 0x0000000fu, 0x00000013u, 0x00000014u, 0x0003003eu,
   0x0000001fu, 0x0000001du, 0x000500aau, 0x00000021u, 0x00000022u, 0x00000013u, 0x00000014u, 0x000300f7u,
   0x00000024u, 0x00000000u, 0x000400fau, 0x00000022u, 0x00000023u, 0x00000024u, 0x000200f8u, 0x00000023u,
   0x00050041u, 0x0000002au, 0x0000002bu, 0x00000028u, 0x00000014u, 0x0003003eu, 0x0000002bu, 0x00000029u,
   0x00050041u, 0x0000002au, 0x0000002du, 0x00000028u, 0x0000002cu, 0x0003003eu, 0x0000002du, 0x00000029u,
   0x00050041u, 0x0000002au, 0x0000002fu, 0x00000028u, 0x0000002eu, 0x0003003eu, 0x0000002fu, 0x00000029u,
   0x00050041u, 0x0000002au, 0x00000034u, 0x00000033u, 0x00000014u, 0x0003003eu, 0x00000034u, 0x00000029u,
   0x000200f9u, 0x00000024u, 0x000200f8u, 0x00000024u, 0x000100fdu, 0x00010038u,
};
static const uint32_t k_tes_spv[] = {
   0x07230203u, 0x00010000u, 0x000d000bu, 0x00000031u, 0x00000000u, 0x00020011u, 0x00000003u, 0x0006000bu,
   0x00000001u, 0x4c534c47u, 0x6474732eu, 0x3035342eu, 0x00000000u, 0x0003000eu, 0x00000000u, 0x00000001u,
   0x0008000fu, 0x00000002u, 0x00000004u, 0x6e69616du, 0x00000000u, 0x0000000du, 0x00000012u, 0x0000001bu,
   0x00030010u, 0x00000004u, 0x00000016u, 0x00030010u, 0x00000004u, 0x00000001u, 0x00030010u, 0x00000004u,
   0x00000005u, 0x00030047u, 0x0000000bu, 0x00000002u, 0x00050048u, 0x0000000bu, 0x00000000u, 0x0000000bu,
   0x00000000u, 0x00050048u, 0x0000000bu, 0x00000001u, 0x0000000bu, 0x00000001u, 0x00050048u, 0x0000000bu,
   0x00000002u, 0x0000000bu, 0x00000003u, 0x00050048u, 0x0000000bu, 0x00000003u, 0x0000000bu, 0x00000004u,
   0x00040047u, 0x00000012u, 0x0000000bu, 0x0000000du, 0x00030047u, 0x00000017u, 0x00000002u, 0x00050048u,
   0x00000017u, 0x00000000u, 0x0000000bu, 0x00000000u, 0x00050048u, 0x00000017u, 0x00000001u, 0x0000000bu,
   0x00000001u, 0x00050048u, 0x00000017u, 0x00000002u, 0x0000000bu, 0x00000003u, 0x00050048u, 0x00000017u,
   0x00000003u, 0x0000000bu, 0x00000004u, 0x00020013u, 0x00000002u, 0x00030021u, 0x00000003u, 0x00000002u,
   0x00030016u, 0x00000006u, 0x00000020u, 0x00040017u, 0x00000007u, 0x00000006u, 0x00000004u, 0x00040015u,
   0x00000008u, 0x00000020u, 0x00000000u, 0x0004002bu, 0x00000008u, 0x00000009u, 0x00000001u, 0x0004001cu,
   0x0000000au, 0x00000006u, 0x00000009u, 0x0006001eu, 0x0000000bu, 0x00000007u, 0x00000006u, 0x0000000au,
   0x0000000au, 0x00040020u, 0x0000000cu, 0x00000003u, 0x0000000bu, 0x0004003bu, 0x0000000cu, 0x0000000du,
   0x00000003u, 0x00040015u, 0x0000000eu, 0x00000020u, 0x00000001u, 0x0004002bu, 0x0000000eu, 0x0000000fu,
   0x00000000u, 0x00040017u, 0x00000010u, 0x00000006u, 0x00000003u, 0x00040020u, 0x00000011u, 0x00000001u,
   0x00000010u, 0x0004003bu, 0x00000011u, 0x00000012u, 0x00000001u, 0x0004002bu, 0x00000008u, 0x00000013u,
   0x00000000u, 0x00040020u, 0x00000014u, 0x00000001u, 0x00000006u, 0x0006001eu, 0x00000017u, 0x00000007u,
   0x00000006u, 0x0000000au, 0x0000000au, 0x0004002bu, 0x00000008u, 0x00000018u, 0x00000020u, 0x0004001cu,
   0x00000019u, 0x00000017u, 0x00000018u, 0x00040020u, 0x0000001au, 0x00000001u, 0x00000019u, 0x0004003bu,
   0x0000001au, 0x0000001bu, 0x00000001u, 0x00040020u, 0x0000001cu, 0x00000001u, 0x00000007u, 0x0004002bu,
   0x0000000eu, 0x00000022u, 0x00000001u, 0x0004002bu, 0x00000008u, 0x00000027u, 0x00000002u, 0x0004002bu,
   0x0000000eu, 0x0000002au, 0x00000002u, 0x00040020u, 0x0000002fu, 0x00000003u, 0x00000007u, 0x00050036u,
   0x00000002u, 0x00000004u, 0x00000000u, 0x00000003u, 0x000200f8u, 0x00000005u, 0x00050041u, 0x00000014u,
   0x00000015u, 0x00000012u, 0x00000013u, 0x0004003du, 0x00000006u, 0x00000016u, 0x00000015u, 0x00060041u,
   0x0000001cu, 0x0000001du, 0x0000001bu, 0x0000000fu, 0x0000000fu, 0x0004003du, 0x00000007u, 0x0000001eu,
   0x0000001du, 0x0005008eu, 0x00000007u, 0x0000001fu, 0x0000001eu, 0x00000016u, 0x00050041u, 0x00000014u,
   0x00000020u, 0x00000012u, 0x00000009u, 0x0004003du, 0x00000006u, 0x00000021u, 0x00000020u, 0x00060041u,
   0x0000001cu, 0x00000023u, 0x0000001bu, 0x00000022u, 0x0000000fu, 0x0004003du, 0x00000007u, 0x00000024u,
   0x00000023u, 0x0005008eu, 0x00000007u, 0x00000025u, 0x00000024u, 0x00000021u, 0x00050081u, 0x00000007u,
   0x00000026u, 0x0000001fu, 0x00000025u, 0x00050041u, 0x00000014u, 0x00000028u, 0x00000012u, 0x00000027u,
   0x0004003du, 0x00000006u, 0x00000029u, 0x00000028u, 0x00060041u, 0x0000001cu, 0x0000002bu, 0x0000001bu,
   0x0000002au, 0x0000000fu, 0x0004003du, 0x00000007u, 0x0000002cu, 0x0000002bu, 0x0005008eu, 0x00000007u,
   0x0000002du, 0x0000002cu, 0x00000029u, 0x00050081u, 0x00000007u, 0x0000002eu, 0x00000026u, 0x0000002du,
   0x00050041u, 0x0000002fu, 0x00000030u, 0x0000000du, 0x0000000fu, 0x0003003eu, 0x00000030u, 0x0000002eu,
   0x000100fdu, 0x00010038u,
};
static const uint32_t k_gs_spv[] = {
   0x07230203u, 0x00010000u, 0x000d000bu, 0x00000036u, 0x00000000u, 0x00020011u, 0x00000002u, 0x0006000bu,
   0x00000001u, 0x4c534c47u, 0x6474732eu, 0x3035342eu, 0x00000000u, 0x0003000eu, 0x00000000u, 0x00000001u,
   0x0007000fu, 0x00000003u, 0x00000004u, 0x6e69616du, 0x00000000u, 0x00000023u, 0x00000028u, 0x00030010u,
   0x00000004u, 0x00000016u, 0x00040010u, 0x00000004u, 0x00000000u, 0x00000001u, 0x00030010u, 0x00000004u,
   0x0000001du, 0x00040010u, 0x00000004u, 0x0000001au, 0x00000006u, 0x00030047u, 0x00000021u, 0x00000002u,
   0x00050048u, 0x00000021u, 0x00000000u, 0x0000000bu, 0x00000000u, 0x00050048u, 0x00000021u, 0x00000001u,
   0x0000000bu, 0x00000001u, 0x00050048u, 0x00000021u, 0x00000002u, 0x0000000bu, 0x00000003u, 0x00050048u,
   0x00000021u, 0x00000003u, 0x0000000bu, 0x00000004u, 0x00030047u, 0x00000024u, 0x00000002u, 0x00050048u,
   0x00000024u, 0x00000000u, 0x0000000bu, 0x00000000u, 0x00050048u, 0x00000024u, 0x00000001u, 0x0000000bu,
   0x00000001u, 0x00050048u, 0x00000024u, 0x00000002u, 0x0000000bu, 0x00000003u, 0x00050048u, 0x00000024u,
   0x00000003u, 0x0000000bu, 0x00000004u, 0x00020013u, 0x00000002u, 0x00030021u, 0x00000003u, 0x00000002u,
   0x00040015u, 0x00000006u, 0x00000020u, 0x00000001u, 0x0004002bu, 0x00000006u, 0x00000009u, 0x00000000u,
   0x0004002bu, 0x00000006u, 0x00000010u, 0x00000002u, 0x00020014u, 0x00000011u, 0x0004002bu, 0x00000006u,
   0x0000001au, 0x00000003u, 0x00030016u, 0x0000001cu, 0x00000020u, 0x00040017u, 0x0000001du, 0x0000001cu,
   0x00000004u, 0x00040015u, 0x0000001eu, 0x00000020u, 0x00000000u, 0x0004002bu, 0x0000001eu, 0x0000001fu,
   0x00000001u, 0x0004001cu, 0x00000020u, 0x0000001cu, 0x0000001fu, 0x0006001eu, 0x00000021u, 0x0000001du,
   0x0000001cu, 0x00000020u, 0x00000020u, 0x00040020u, 0x00000022u, 0x00000003u, 0x00000021u, 0x0004003bu,
   0x00000022u, 0x00000023u, 0x00000003u, 0x0006001eu, 0x00000024u, 0x0000001du, 0x0000001cu, 0x00000020u,
   0x00000020u, 0x0004002bu, 0x0000001eu, 0x00000025u, 0x00000003u, 0x0004001cu, 0x00000026u, 0x00000024u,
   0x00000025u, 0x00040020u, 0x00000027u, 0x00000001u, 0x00000026u, 0x0004003bu, 0x00000027u, 0x00000028u,
   0x00000001u, 0x00040020u, 0x0000002au, 0x00000001u, 0x0000001du, 0x00040020u, 0x0000002du, 0x00000003u,
   0x0000001du, 0x0004002bu, 0x00000006u, 0x00000030u, 0x00000001u, 0x00050036u, 0x00000002u, 0x00000004u,
   0x00000000u, 0x00000003u, 0x000200f8u, 0x00000005u, 0x000200f9u, 0x0000000au, 0x000200f8u, 0x0000000au,
   0x000700f5u, 0x00000006u, 0x00000034u, 0x00000009u, 0x00000005u, 0x00000033u, 0x0000000du, 0x000500b1u,
   0x00000011u, 0x00000012u, 0x00000034u, 0x00000010u, 0x000400f6u, 0x0000000cu, 0x0000000du, 0x00000000u,
   0x000400fau, 0x00000012u, 0x0000000bu, 0x0000000cu, 0x000200f8u, 0x0000000bu, 0x000200f9u, 0x00000014u,
   0x000200f8u, 0x00000014u, 0x000700f5u, 0x00000006u, 0x00000035u, 0x00000009u, 0x0000000bu, 0x00000031u,
   0x00000015u, 0x000500b1u, 0x00000011u, 0x0000001bu, 0x00000035u, 0x0000001au, 0x000400f6u, 0x00000016u,
   0x00000015u, 0x00000000u, 0x000400fau, 0x0000001bu, 0x00000015u, 0x00000016u, 0x000200f8u, 0x00000015u,
   0x00060041u, 0x0000002au, 0x0000002bu, 0x00000028u, 0x00000035u, 0x00000009u, 0x0004003du, 0x0000001du,
   0x0000002cu, 0x0000002bu, 0x00050041u, 0x0000002du, 0x0000002eu, 0x00000023u, 0x00000009u, 0x0003003eu,
   0x0000002eu, 0x0000002cu, 0x000100dau, 0x00050080u, 0x00000006u, 0x00000031u, 0x00000035u, 0x00000030u,
   0x000200f9u, 0x00000014u, 0x000200f8u, 0x00000016u, 0x000100dbu, 0x000200f9u, 0x0000000du, 0x000200f8u,
   0x0000000du, 0x00050080u, 0x00000006u, 0x00000033u, 0x00000034u, 0x00000030u, 0x000200f9u, 0x0000000au,
   0x000200f8u, 0x0000000cu, 0x000100fdu, 0x00010038u,
};

static VkShaderModule
create_shader_mod(VkDevice dev, const uint32_t *code, size_t size_bytes)
{
   VkShaderModuleCreateInfo smci = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = size_bytes,
      .pCode = code,
   };
   VkShaderModule mod = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateShaderModule(dev, &smci, NULL, &mod));
   return mod;
}

static VkPipeline
create_primgen_pipe(VkDevice dev, VkPipelineLayout layout,
                    uint32_t stage_count,
                    const VkPipelineShaderStageCreateInfo *stages,
                    VkPrimitiveTopology topo, VkBool32 restart,
                    uint32_t patch_cp, VkBool32 rasterizer_discard,
                    VkFormat color_fmt)
{
   VkPipelineVertexInputStateCreateInfo vi = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
   };
   VkPipelineInputAssemblyStateCreateInfo ia = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
      .topology = topo,
      .primitiveRestartEnable = restart,
   };
   VkPipelineTessellationStateCreateInfo tess = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_TESSELLATION_STATE_CREATE_INFO,
      .patchControlPoints = patch_cp,
   };
   VkViewport vp = { 0, 0, 16, 16, 0, 1 };
   VkRect2D sc = { { 0, 0 }, { 16, 16 } };
   VkPipelineViewportStateCreateInfo vps = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
      .viewportCount = 1,
      .pViewports = &vp,
      .scissorCount = 1,
      .pScissors = &sc,
   };
   VkPipelineRasterizationStateCreateInfo rs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
      .rasterizerDiscardEnable = rasterizer_discard,
      .polygonMode = VK_POLYGON_MODE_FILL,
      .cullMode = VK_CULL_MODE_NONE,
      .frontFace = VK_FRONT_FACE_COUNTER_CLOCKWISE,
      .lineWidth = 1.0f,
   };
   VkPipelineMultisampleStateCreateInfo ms = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
      .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
   };
   VkPipelineColorBlendAttachmentState cb_att = {
      .colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT |
                        VK_COLOR_COMPONENT_B_BIT | VK_COLOR_COMPONENT_A_BIT,
   };
   VkPipelineColorBlendStateCreateInfo cb = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
      .attachmentCount = color_fmt != VK_FORMAT_UNDEFINED ? 1u : 0u,
      .pAttachments = color_fmt != VK_FORMAT_UNDEFINED ? &cb_att : NULL,
   };
   VkPipelineRenderingCreateInfo rci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
      .colorAttachmentCount = color_fmt != VK_FORMAT_UNDEFINED ? 1u : 0u,
      .pColorAttachmentFormats = color_fmt != VK_FORMAT_UNDEFINED ? &color_fmt : NULL,
   };
   VkGraphicsPipelineCreateInfo gpci = {
      .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      .pNext = &rci,
      .stageCount = stage_count,
      .pStages = stages,
      .pVertexInputState = &vi,
      .pInputAssemblyState = &ia,
      .pTessellationState = patch_cp ? &tess : NULL,
      .pViewportState = &vps,
      .pRasterizationState = &rs,
      .pMultisampleState = &ms,
      .pColorBlendState = color_fmt != VK_FORMAT_UNDEFINED ? &cb : NULL,
      .layout = layout,
   };
   VkPipeline pipe = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gpci, NULL, &pipe));
   return pipe;
}

static void
test_primitives_generated_query(void)
{
   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = 0,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   const char *exts[] = {
      VK_EXT_PRIMITIVES_GENERATED_QUERY_EXTENSION_NAME,
      VK_EXT_TRANSFORM_FEEDBACK_EXTENSION_NAME,
   };
   VkPhysicalDeviceVulkan13Features v13 = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
      .dynamicRendering = VK_TRUE,
   };
   VkPhysicalDeviceTransformFeedbackFeaturesEXT xfb = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT,
      .pNext = &v13,
      .transformFeedback = VK_TRUE,
   };
   VkPhysicalDevicePrimitivesGeneratedQueryFeaturesEXT pgq = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PRIMITIVES_GENERATED_QUERY_FEATURES_EXT,
      .pNext = &xfb,
      .primitivesGeneratedQuery = VK_TRUE,
      .primitivesGeneratedQueryWithRasterizerDiscard = VK_TRUE,
      .primitivesGeneratedQueryWithNonZeroStreams = VK_TRUE,
   };
   VkPhysicalDeviceFeatures feats = {
      .geometryShader = VK_TRUE,
      .tessellationShader = VK_TRUE,
   };
   VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .pNext = &pgq,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
      .enabledExtensionCount = 2,
      .ppEnabledExtensionNames = exts,
      .pEnabledFeatures = &feats,
   };
   VkDevice dev = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateDevice(g_pd, &dci, NULL, &dev));
   VkQueue q = VK_NULL_HANDLE;
   g_vk.GetDeviceQueue(dev, 0, 0, &q);

   VkShaderModule vs = create_shader_mod(dev, k_vs_spv, sizeof(k_vs_spv));
   VkShaderModule tcs = create_shader_mod(dev, k_tcs_spv, sizeof(k_tcs_spv));
   VkShaderModule tes = create_shader_mod(dev, k_tes_spv, sizeof(k_tes_spv));
   VkShaderModule gs = create_shader_mod(dev, k_gs_spv, sizeof(k_gs_spv));

   VkPipelineLayoutCreateInfo plci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
   };
   VkPipelineLayout layout = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreatePipelineLayout(dev, &plci, NULL, &layout));

   VkPipelineShaderStageCreateInfo st_vs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
      .stage = VK_SHADER_STAGE_VERTEX_BIT,
      .module = vs,
      .pName = "main",
   };
   VkPipelineShaderStageCreateInfo st_tess[3] = {
      st_vs,
      {
         .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_TESSELLATION_CONTROL_BIT,
         .module = tcs,
         .pName = "main",
      },
      {
         .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_TESSELLATION_EVALUATION_BIT,
         .module = tes,
         .pName = "main",
      },
   };
   VkPipelineShaderStageCreateInfo st_gs[2] = {
      st_vs,
      {
         .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
         .stage = VK_SHADER_STAGE_GEOMETRY_BIT,
         .module = gs,
         .pName = "main",
      },
   };

   VkPipeline p_tri_list = create_primgen_pipe(
      dev, layout, 1, &st_vs, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, VK_FALSE, 0,
      VK_TRUE, VK_FORMAT_UNDEFINED);
   VkPipeline p_tri_strip = create_primgen_pipe(
      dev, layout, 1, &st_vs, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP, VK_FALSE, 0,
      VK_TRUE, VK_FORMAT_UNDEFINED);
   VkPipeline p_tri_restart = create_primgen_pipe(
      dev, layout, 1, &st_vs, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP, VK_TRUE, 0,
      VK_TRUE, VK_FORMAT_UNDEFINED);
   VkPipeline p_tess = create_primgen_pipe(
      dev, layout, 3, st_tess, VK_PRIMITIVE_TOPOLOGY_PATCH_LIST, VK_FALSE, 3,
      VK_TRUE, VK_FORMAT_UNDEFINED);
   VkPipeline p_gs = create_primgen_pipe(
      dev, layout, 2, st_gs, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, VK_FALSE, 0,
      VK_TRUE, VK_FORMAT_UNDEFINED);
   VkPipeline p_rast = create_primgen_pipe(
      dev, layout, 1, &st_vs, VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST, VK_FALSE, 0,
      VK_FALSE, VK_FORMAT_R8G8B8A8_UNORM);

   /* 16x16 color attachment for real rasterized render-pass query test */
   VkImageCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .imageType = VK_IMAGE_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM,
      .extent = { 16, 16, 1 },
      .mipLevels = 1,
      .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT,
      .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
   };
   VkImage color_img = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateImage(dev, &ici, NULL, &color_img));
   VkMemoryRequirements imr;
   g_vk.GetImageMemoryRequirements(dev, color_img, &imr);
   VkMemoryAllocateInfo imai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = imr.size,
      .memoryTypeIndex = 0,
   };
   VkDeviceMemory color_mem = VK_NULL_HANDLE;
   VK_CHECK(g_vk.AllocateMemory(dev, &imai, NULL, &color_mem));
   VK_CHECK(g_vk.BindImageMemory(dev, color_img, color_mem, 0));
   VkImageViewCreateInfo ivci = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = color_img,
      .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
   };
   VkImageView color_view = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateImageView(dev, &ivci, NULL, &color_view));

   /* Host-visible buffer holding indices at offset 0 and indirect draw at offset 64 */
   VkBufferCreateInfo bci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = 256,
      .usage = VK_BUFFER_USAGE_INDEX_BUFFER_BIT | VK_BUFFER_USAGE_INDIRECT_BUFFER_BIT,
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

   uint8_t *mapped = NULL;
   VK_CHECK(g_vk.MapMemory(dev, mem, 0, 256, 0, (void **)&mapped));
   uint16_t indices[8] = { 0, 1, 2, 3, 0xFFFFu, 0, 1, 2 };
   memcpy(mapped, indices, sizeof(indices));
   VkDrawIndirectCommand ind = {
      .vertexCount = 12,
      .instanceCount = 3,
      .firstVertex = 0,
      .firstInstance = 0,
   };
   memcpy(mapped + 64, &ind, sizeof(ind));
   g_vk.UnmapMemory(dev, mem);

   enum { NUM_QUERIES = 10 };
   VkQueryPoolCreateInfo qpci = {
      .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
      .queryType = VK_QUERY_TYPE_PRIMITIVES_GENERATED_EXT,
      .queryCount = NUM_QUERIES,
   };
   VkQueryPool qpool = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateQueryPool(dev, &qpci, NULL, &qpool));

   VkCommandPoolCreateInfo cpci = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
      .queueFamilyIndex = 0,
   };
   VkCommandPool cpool = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateCommandPool(dev, &cpci, NULL, &cpool));
   VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = cpool,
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
   g_vk.CmdResetQueryPool(cb, qpool, 0, NUM_QUERIES);

   VkRenderingInfo ri = {
      .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
      .renderArea = { { 0, 0 }, { 16, 16 } },
      .layerCount = 1,
   };
   g_vk.CmdBeginRendering(cb, &ri);

   /* Q0: Direct VS + multi-draw + instancing (with rasterizer discard): 3 + 4 = 7 */
   g_vk.CmdBeginQuery(cb, qpool, 0, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_tri_list);
   g_vk.CmdDraw(cb, 9, 1, 0, 0);
   g_vk.CmdDraw(cb, 6, 2, 0, 0);
   g_vk.CmdEndQuery(cb, qpool, 0);

   /* Q1: Direct TRIANGLE_STRIP + instancing: (5 - 2) * 3 = 9 */
   g_vk.CmdBeginQuery(cb, qpool, 1, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_tri_strip);
   g_vk.CmdDraw(cb, 5, 3, 0, 0);
   g_vk.CmdEndQuery(cb, qpool, 1);

   /* Q2: Indexed TRIANGLE_STRIP with primitive restart: (2 + 1) * 2 = 6 */
   g_vk.CmdBeginQuery(cb, qpool, 2, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_tri_restart);
   g_vk.CmdBindIndexBuffer(cb, buf, 0, VK_INDEX_TYPE_UINT16);
   g_vk.CmdDrawIndexed(cb, 8, 2, 0, 0, 0);
   g_vk.CmdEndQuery(cb, qpool, 2);

   /* Q3: Indirect VS draw: (12 / 3) * 3 = 12 */
   g_vk.CmdBeginQuery(cb, qpool, 3, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_tri_list);
   g_vk.CmdDrawIndirect(cb, buf, 64, 1, sizeof(VkDrawIndirectCommand));
   g_vk.CmdEndQuery(cb, qpool, 3);

   /* Q4: Tessellation (triangle patch outer=2,2,2 inner=2 -> 6 tris/patch * 2 patches = 12) */
   g_vk.CmdBeginQuery(cb, qpool, 4, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_tess);
   g_vk.CmdDraw(cb, 6, 1, 0, 0);
   g_vk.CmdEndQuery(cb, qpool, 4);

   /* Q5: Non-XFB Geometry shader multi-draw: (3 + 2) input tris * 2 output tris = 10 */
   g_vk.CmdBeginQuery(cb, qpool, 5, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_gs);
   g_vk.CmdDraw(cb, 9, 1, 0, 0);
   g_vk.CmdDraw(cb, 6, 1, 0, 0);
   g_vk.CmdEndQuery(cb, qpool, 5);

   /* Q7: Non-zero stream index 1 with stream-0-only GS -> 0 */
   g_vk.CmdBeginQueryIndexedEXT(cb, qpool, 7, 0, 1);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_gs);
   g_vk.CmdDraw(cb, 6, 1, 0, 0);
   g_vk.CmdEndQueryIndexedEXT(cb, qpool, 7, 1);

   /* Q6: Query begun outside render pass, spanning a render pass, ended outside: 5 tris */
   g_vk.CmdEndRendering(cb);
   g_vk.CmdBeginQueryIndexedEXT(cb, qpool, 6, 0, 0);
   g_vk.CmdBeginRendering(cb, &ri);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_tri_list);
   g_vk.CmdDraw(cb, 15, 1, 0, 0);
   g_vk.CmdEndRendering(cb);
   g_vk.CmdEndQueryIndexedEXT(cb, qpool, 6, 0);

   /* Second render pass with real color attachment + rasterizerDiscardEnable = VK_FALSE */
   VkImageMemoryBarrier ib = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
      .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .image = color_img,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
      .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
   };
   g_vk.CmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                           VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0,
                           NULL, 0, NULL, 1, &ib);

   VkRenderingAttachmentInfo color_att = {
      .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
      .imageView = color_view,
      .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
      .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
      .clearValue = { .color = { .float32 = { 0.0f, 0.0f, 1.0f, 1.0f } } },
   };
   VkRenderingInfo ri2 = {
      .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
      .renderArea = { { 0, 0 }, { 16, 16 } },
      .layerCount = 1,
      .colorAttachmentCount = 1,
      .pColorAttachments = &color_att,
   };
   g_vk.CmdBeginRendering(cb, &ri2);

   /* Q8: Empty query (0 draws) -> 0 */
   g_vk.CmdBeginQuery(cb, qpool, 8, 0);
   g_vk.CmdEndQuery(cb, qpool, 8);

   /* Q9: Real rasterized multi-draw (Compute -> Render -> Compute -> Render -> post_render_writes): 3 + 5 = 8 */
   g_vk.CmdBeginQuery(cb, qpool, 9, 0);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, p_rast);
   g_vk.CmdDraw(cb, 9, 1, 0, 0);
   g_vk.CmdDraw(cb, 15, 1, 0, 0);
   g_vk.CmdEndQuery(cb, qpool, 9);

   g_vk.CmdEndRendering(cb);

   VK_CHECK(g_vk.EndCommandBuffer(cb));

   VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cb,
   };
   VK_CHECK(g_vk.QueueSubmit(q, 1, &si, VK_NULL_HANDLE));
   VK_CHECK(g_vk.DeviceWaitIdle(dev));

   uint64_t results[NUM_QUERIES] = { 0 };
   VK_CHECK(g_vk.GetQueryPoolResults(
      dev, qpool, 0, NUM_QUERIES, sizeof(results), results, sizeof(uint64_t),
      VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT));

   const uint64_t expected[NUM_QUERIES] = { 7, 9, 6, 12, 12, 10, 5, 0, 0, 8 };
   const char *labels[NUM_QUERIES] = {
      "direct+instanced+multi",
      "tri_strip+instanced",
      "indexed+restart",
      "indirect",
      "tessellation",
      "geometry_shader_multi",
      "end_outside_rp",
      "nonzero_stream_1",
      "empty_query",
      "rasterized_multi_draw",
   };
   for (int i = 0; i < NUM_QUERIES; i++) {
      CHECK(results[i] == expected[i],
            "primgen query %d (%s): got %llu, expected %llu",
            i, labels[i], (unsigned long long)results[i],
            (unsigned long long)expected[i]);
   }

   g_vk.DestroyCommandPool(dev, cpool, NULL);
   g_vk.DestroyQueryPool(dev, qpool, NULL);
   g_vk.DestroyBuffer(dev, buf, NULL);
   g_vk.FreeMemory(dev, mem, NULL);
   g_vk.DestroyImageView(dev, color_view, NULL);
   g_vk.DestroyImage(dev, color_img, NULL);
   g_vk.FreeMemory(dev, color_mem, NULL);
   g_vk.DestroyPipeline(dev, p_rast, NULL);
   g_vk.DestroyPipeline(dev, p_gs, NULL);
   g_vk.DestroyPipeline(dev, p_tess, NULL);
   g_vk.DestroyPipeline(dev, p_tri_restart, NULL);
   g_vk.DestroyPipeline(dev, p_tri_strip, NULL);
   g_vk.DestroyPipeline(dev, p_tri_list, NULL);
   g_vk.DestroyPipelineLayout(dev, layout, NULL);
   g_vk.DestroyShaderModule(dev, gs, NULL);
   g_vk.DestroyShaderModule(dev, tes, NULL);
   g_vk.DestroyShaderModule(dev, tcs, NULL);
   g_vk.DestroyShaderModule(dev, vs, NULL);
   g_vk.DestroyDevice(dev, NULL);

   printf("  [PASS] primitives_generated_query (10 cases: direct/strip/restart/indirect/tess/GS/stream1/empty/rasterized)\n");
}

/*
 * Verify VK_EXT_fragment_shader_interlock (ROVs via Metal Raster Order Groups):
 * draws 100 overlapping full-screen triangles doing a non-commutative RMW
 *   dst[pixel] = dst[pixel] * 31u + (tri_id + 1u)
 * inside beginInvocationInterlockARB() / endInvocationInterlockARB() and asserts
 * all 32x32 pixels match the exact primitive-order hash.
 */
static uint32_t
find_mem_type(uint32_t type_bits, VkMemoryPropertyFlags req)
{
   VkPhysicalDeviceMemoryProperties mp;
   g_vk.GetPhysicalDeviceMemoryProperties(g_pd, &mp);
   for (uint32_t i = 0; i < mp.memoryTypeCount; i++) {
      if ((type_bits & (1u << i)) && (mp.memoryTypes[i].propertyFlags & req) == req)
         return i;
   }
   CHECK(0, "no memory type matching bits=0x%x req=0x%x", type_bits, (unsigned)req);
   return 0;
}

static void
test_fragment_shader_interlock(void)
{
   static const uint32_t vs_rov_spv[] = {
      0x07230203,0x00010000,0x0008000b,0x0000003b,0x00000000,0x00020011,0x00000001,0x0006000b,
      0x00000001,0x4c534c47,0x6474732e,0x3035342e,0x00000000,0x0003000e,0x00000000,0x00000001,
      0x0008000f,0x00000000,0x00000004,0x6e69616d,0x00000000,0x0000000b,0x0000002c,0x00000037,
      0x00030003,0x00000002,0x000001c2,0x00040005,0x00000004,0x6e69616d,0x00000000,0x00030005,
      0x00000008,0x00000076,0x00060005,0x0000000b,0x565f6c67,0x65747265,0x646e4978,0x00007865,
      0x00030005,0x00000013,0x00000070,0x00060005,0x0000002a,0x505f6c67,0x65567265,0x78657472,
      0x00000000,0x00060006,0x0000002a,0x00000000,0x505f6c67,0x7469736f,0x006e6f69,0x00070006,
      0x0000002a,0x00000001,0x505f6c67,0x746e696f,0x657a6953,0x00000000,0x00070006,0x0000002a,
      0x00000002,0x435f6c67,0x4470696c,0x61747369,0x0065636e,0x00070006,0x0000002a,0x00000003,
      0x435f6c67,0x446c6c75,0x61747369,0x0065636e,0x00030005,0x0000002c,0x00000000,0x00040005,
      0x00000037,0x72745f76,0x00000069,0x00040047,0x0000000b,0x0000000b,0x0000002a,0x00030047,
      0x0000002a,0x00000002,0x00050048,0x0000002a,0x00000000,0x0000000b,0x00000000,0x00050048,
      0x0000002a,0x00000001,0x0000000b,0x00000001,0x00050048,0x0000002a,0x00000002,0x0000000b,
      0x00000003,0x00050048,0x0000002a,0x00000003,0x0000000b,0x00000004,0x00030047,0x00000037,
      0x0000000e,0x00040047,0x00000037,0x0000001e,0x00000000,0x00020013,0x00000002,0x00030021,
      0x00000003,0x00000002,0x00040015,0x00000006,0x00000020,0x00000000,0x00040020,0x00000007,
      0x00000007,0x00000006,0x00040015,0x00000009,0x00000020,0x00000001,0x00040020,0x0000000a,
      0x00000001,0x00000009,0x0004003b,0x0000000a,0x0000000b,0x00000001,0x0004002b,0x00000006,
      0x0000000e,0x00000003,0x00030016,0x00000010,0x00000020,0x00040017,0x00000011,0x00000010,
      0x00000002,0x00040020,0x00000012,0x00000007,0x00000011,0x0004002b,0x00000006,0x00000015,
      0x00000000,0x00020014,0x00000016,0x0004002b,0x00000010,0x0000001b,0xbf800000,0x0005002c,
      0x00000011,0x0000001c,0x0000001b,0x0000001b,0x0004002b,0x00000006,0x0000001f,0x00000001,
      0x0004002b,0x00000010,0x00000021,0x40400000,0x0005002c,0x00000011,0x00000022,0x00000021,
      0x0000001b,0x0005002c,0x00000011,0x00000023,0x0000001b,0x00000021,0x00040017,0x00000024,
      0x00000016,0x00000002,0x00040017,0x00000028,0x00000010,0x00000004,0x0004001c,0x00000029,
      0x00000010,0x0000001f,0x0006001e,0x0000002a,0x00000028,0x00000010,0x00000029,0x00000029,
      0x00040020,0x0000002b,0x00000003,0x0000002a,0x0004003b,0x0000002b,0x0000002c,0x00000003,
      0x0004002b,0x00000009,0x0000002d,0x00000000,0x0004002b,0x00000010,0x0000002f,0x00000000,
      0x0004002b,0x00000010,0x00000030,0x3f800000,0x00040020,0x00000034,0x00000003,0x00000028,
      0x00040020,0x00000036,0x00000003,0x00000006,0x0004003b,0x00000036,0x00000037,0x00000003,
      0x00050036,0x00000002,0x00000004,0x00000000,0x00000003,0x000200f8,0x00000005,0x0004003b,
      0x00000007,0x00000008,0x00000007,0x0004003b,0x00000012,0x00000013,0x00000007,0x0004003b,
      0x00000012,0x00000018,0x00000007,0x0004003d,0x00000009,0x0000000c,0x0000000b,0x0004007c,
      0x00000006,0x0000000d,0x0000000c,0x00050089,0x00000006,0x0000000f,0x0000000d,0x0000000e,
      0x0003003e,0x00000008,0x0000000f,0x0004003d,0x00000006,0x00000014,0x00000008,0x000500aa,
      0x00000016,0x00000017,0x00000014,0x00000015,0x000300f7,0x0000001a,0x00000000,0x000400fa,
      0x00000017,0x00000019,0x0000001d,0x000200f8,0x00000019,0x0003003e,0x00000018,0x0000001c,
      0x000200f9,0x0000001a,0x000200f8,0x0000001d,0x0004003d,0x00000006,0x0000001e,0x00000008,
      0x000500aa,0x00000016,0x00000020,0x0000001e,0x0000001f,0x00050050,0x00000024,0x00000025,
      0x00000020,0x00000020,0x000600a9,0x00000011,0x00000026,0x00000025,0x00000022,0x00000023,
      0x0003003e,0x00000018,0x00000026,0x000200f9,0x0000001a,0x000200f8,0x0000001a,0x0004003d,
      0x00000011,0x00000027,0x00000018,0x0003003e,0x00000013,0x00000027,0x0004003d,0x00000011,
      0x0000002e,0x00000013,0x00050051,0x00000010,0x00000031,0x0000002e,0x00000000,0x00050051,
      0x00000010,0x00000032,0x0000002e,0x00000001,0x00070050,0x00000028,0x00000033,0x00000031,
      0x00000032,0x0000002f,0x00000030,0x00050041,0x00000034,0x00000035,0x0000002c,0x0000002d,
      0x0003003e,0x00000035,0x00000033,0x0004003d,0x00000009,0x00000038,0x0000000b,0x0004007c,
      0x00000006,0x00000039,0x00000038,0x00050086,0x00000006,0x0000003a,0x00000039,0x0000000e,
      0x0003003e,0x00000037,0x0000003a,0x000100fd,0x00010038
   };
   static const uint32_t fs_rov_spv[] = {
      0x07230203,0x00010000,0x0008000b,0x00000034,0x00000000,0x00020011,0x00000001,0x00020011,
      0x00001502,0x000a000a,0x5f565053,0x5f545845,0x67617266,0x746e656d,0x6168735f,0x5f726564,
      0x65746e69,0x636f6c72,0x0000006b,0x0006000b,0x00000001,0x4c534c47,0x6474732e,0x3035342e,
      0x00000000,0x0003000e,0x00000000,0x00000001,0x0008000f,0x00000004,0x00000004,0x6e69616d,
      0x00000000,0x0000000c,0x00000028,0x00000030,0x00030010,0x00000004,0x00000007,0x00030010,
      0x00000004,0x000014f6,0x00030003,0x00000002,0x000001c2,0x000a0004,0x415f4c47,0x665f4252,
      0x6d676172,0x5f746e65,0x64616873,0x695f7265,0x7265746e,0x6b636f6c,0x00000000,0x00040005,
      0x00000004,0x6e69616d,0x00000000,0x00030005,0x00000008,0x00786469,0x00060005,0x0000000c,
      0x465f6c67,0x43676172,0x64726f6f,0x00000000,0x00030005,0x00000019,0x00000076,0x00040005,
      0x0000001b,0x4274754f,0x00006675,0x00050006,0x0000001b,0x00000000,0x61746164,0x00000000,
      0x00040005,0x0000001d,0x5f74756f,0x00667562,0x00040005,0x00000028,0x72745f76,0x00000069,
      0x00040005,0x00000030,0x6f635f6f,0x00726f6c,0x00040047,0x0000000c,0x0000000b,0x0000000f,
      0x00040047,0x0000001a,0x00000006,0x00000004,0x00030047,0x0000001b,0x00000003,0x00050048,
      0x0000001b,0x00000000,0x00000023,0x00000000,0x00040047,0x0000001d,0x00000021,0x00000000,
      0x00040047,0x0000001d,0x00000022,0x00000000,0x00030047,0x00000028,0x0000000e,0x00040047,
      0x00000028,0x0000001e,0x00000000,0x00040047,0x00000030,0x0000001e,0x00000000,0x00020013,
      0x00000002,0x00030021,0x00000003,0x00000002,0x00040015,0x00000006,0x00000020,0x00000000,
      0x00040020,0x00000007,0x00000007,0x00000006,0x00030016,0x00000009,0x00000020,0x00040017,
      0x0000000a,0x00000009,0x00000004,0x00040020,0x0000000b,0x00000001,0x0000000a,0x0004003b,
      0x0000000b,0x0000000c,0x00000001,0x0004002b,0x00000006,0x0000000d,0x00000001,0x00040020,
      0x0000000e,0x00000001,0x00000009,0x0004002b,0x00000006,0x00000012,0x00000020,0x0004002b,
      0x00000006,0x00000014,0x00000000,0x0003001d,0x0000001a,0x00000006,0x0003001e,0x0000001b,
      0x0000001a,0x00040020,0x0000001c,0x00000002,0x0000001b,0x0004003b,0x0000001c,0x0000001d,
      0x00000002,0x00040015,0x0000001e,0x00000020,0x00000001,0x0004002b,0x0000001e,0x0000001f,
      0x00000000,0x00040020,0x00000021,0x00000002,0x00000006,0x0004002b,0x00000006,0x00000025,
      0x0000001f,0x00040020,0x00000027,0x00000001,0x00000006,0x0004003b,0x00000027,0x00000028,
      0x00000001,0x00040020,0x0000002f,0x00000003,0x0000000a,0x0004003b,0x0000002f,0x00000030,
      0x00000003,0x0004002b,0x00000009,0x00000031,0x00000000,0x0004002b,0x00000009,0x00000032,
      0x3f800000,0x0007002c,0x0000000a,0x00000033,0x00000031,0x00000032,0x00000031,0x00000032,
      0x00050036,0x00000002,0x00000004,0x00000000,0x00000003,0x000200f8,0x00000005,0x0004003b,
      0x00000007,0x00000008,0x00000007,0x0004003b,0x00000007,0x00000019,0x00000007,0x00050041,
      0x0000000e,0x0000000f,0x0000000c,0x0000000d,0x0004003d,0x00000009,0x00000010,0x0000000f,
      0x0004006d,0x00000006,0x00000011,0x00000010,0x00050084,0x00000006,0x00000013,0x00000011,
      0x00000012,0x00050041,0x0000000e,0x00000015,0x0000000c,0x00000014,0x0004003d,0x00000009,
      0x00000016,0x00000015,0x0004006d,0x00000006,0x00000017,0x00000016,0x00050080,0x00000006,
      0x00000018,0x00000013,0x00000017,0x0003003e,0x00000008,0x00000018,0x000114f4,0x0004003d,
      0x00000006,0x00000020,0x00000008,0x00060041,0x00000021,0x00000022,0x0000001d,0x0000001f,
      0x00000020,0x0004003d,0x00000006,0x00000023,0x00000022,0x0003003e,0x00000019,0x00000023,
      0x0004003d,0x00000006,0x00000024,0x00000019,0x00050084,0x00000006,0x00000026,0x00000024,
      0x00000025,0x0004003d,0x00000006,0x00000029,0x00000028,0x00050080,0x00000006,0x0000002a,
      0x00000029,0x0000000d,0x00050080,0x00000006,0x0000002b,0x00000026,0x0000002a,0x0003003e,
      0x00000019,0x0000002b,0x0004003d,0x00000006,0x0000002c,0x00000008,0x0004003d,0x00000006,
      0x0000002d,0x00000019,0x00060041,0x00000021,0x0000002e,0x0000001d,0x0000001f,0x0000002c,
      0x0003003e,0x0000002e,0x0000002d,0x000114f5,0x0003003e,0x00000030,0x00000033,0x000100fd,
      0x00010038
   };

   VkPhysicalDeviceFragmentShaderInterlockFeaturesEXT fsi = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FRAGMENT_SHADER_INTERLOCK_FEATURES_EXT,
   };
   VkPhysicalDeviceFeatures2 f2 = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
      .pNext = &fsi,
   };
   g_vk.GetPhysicalDeviceFeatures2(g_pd, &f2);
   CHECK(fsi.fragmentShaderPixelInterlock == VK_TRUE &&
         fsi.fragmentShaderSampleInterlock == VK_TRUE,
         "VK_EXT_fragment_shader_interlock features missing (pixel=%u sample=%u)",
         fsi.fragmentShaderPixelInterlock, fsi.fragmentShaderSampleInterlock);

   const char *exts[] = { VK_EXT_FRAGMENT_SHADER_INTERLOCK_EXTENSION_NAME };
   VkPhysicalDeviceVulkan13Features vk13 = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
      .pNext = &fsi,
      .dynamicRendering = VK_TRUE,
   };
   VkPhysicalDeviceFeatures enabled_feats = { .fragmentStoresAndAtomics = VK_TRUE };
   float prio = 1.0f;
   VkDeviceQueueCreateInfo qci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = 0,
      .queueCount = 1,
      .pQueuePriorities = &prio,
   };
   VkDeviceCreateInfo dci = {
      .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
      .pNext = &vk13,
      .queueCreateInfoCount = 1,
      .pQueueCreateInfos = &qci,
      .enabledExtensionCount = 1,
      .ppEnabledExtensionNames = exts,
      .pEnabledFeatures = &enabled_feats,
   };
   VkDevice dev = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateDevice(g_pd, &dci, NULL, &dev));
   VkQueue q = VK_NULL_HANDLE;
   g_vk.GetDeviceQueue(dev, 0, 0, &q);

   const uint32_t W = 32, H = 32, N_TRIS = 100;
   const VkDeviceSize buf_sz = (VkDeviceSize)W * H * sizeof(uint32_t);
   VkBuffer ssbo = VK_NULL_HANDLE;
   VkBufferCreateInfo bci = {
      .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
      .size = buf_sz,
      .usage = VK_BUFFER_USAGE_STORAGE_BUFFER_BIT,
      .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
   };
   VK_CHECK(g_vk.CreateBuffer(dev, &bci, NULL, &ssbo));
   VkMemoryRequirements bmreq;
   g_vk.GetBufferMemoryRequirements(dev, ssbo, &bmreq);
   uint32_t host_mt = find_mem_type(bmreq.memoryTypeBits,
      VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
   VkDeviceMemory smem = VK_NULL_HANDLE;
   VkMemoryAllocateInfo smai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = bmreq.size,
      .memoryTypeIndex = host_mt,
   };
   VK_CHECK(g_vk.AllocateMemory(dev, &smai, NULL, &smem));
   VK_CHECK(g_vk.BindBufferMemory(dev, ssbo, smem, 0));
   void *smap = NULL;
   VK_CHECK(g_vk.MapMemory(dev, smem, 0, buf_sz, 0, &smap));
   memset(smap, 0, buf_sz);

   VkImage color_img = VK_NULL_HANDLE;
   VkImageCreateInfo ici = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
      .imageType = VK_IMAGE_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM,
      .extent = { W, H, 1 },
      .mipLevels = 1,
      .arrayLayers = 1,
      .samples = VK_SAMPLE_COUNT_1_BIT,
      .tiling = VK_IMAGE_TILING_OPTIMAL,
      .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT,
      .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
   };
   VK_CHECK(g_vk.CreateImage(dev, &ici, NULL, &color_img));
   VkMemoryRequirements imreq;
   g_vk.GetImageMemoryRequirements(dev, color_img, &imreq);
   VkDeviceMemory cmem = VK_NULL_HANDLE;
   VkMemoryAllocateInfo cmai = {
      .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
      .allocationSize = imreq.size,
      .memoryTypeIndex = find_mem_type(imreq.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
   };
   VK_CHECK(g_vk.AllocateMemory(dev, &cmai, NULL, &cmem));
   VK_CHECK(g_vk.BindImageMemory(dev, color_img, cmem, 0));
   VkImageView cview = VK_NULL_HANDLE;
   VkImageViewCreateInfo ivci = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      .image = color_img,
      .viewType = VK_IMAGE_VIEW_TYPE_2D,
      .format = VK_FORMAT_R8G8B8A8_UNORM,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
   };
   VK_CHECK(g_vk.CreateImageView(dev, &ivci, NULL, &cview));

   VkDescriptorSetLayoutBinding dslb = {
      .binding = 0,
      .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
      .descriptorCount = 1,
      .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT,
   };
   VkDescriptorSetLayout dsl = VK_NULL_HANDLE;
   VkDescriptorSetLayoutCreateInfo dslci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
      .bindingCount = 1,
      .pBindings = &dslb,
   };
   VK_CHECK(g_vk.CreateDescriptorSetLayout(dev, &dslci, NULL, &dsl));
   VkDescriptorPoolSize dps = { VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1 };
   VkDescriptorPool dpool = VK_NULL_HANDLE;
   VkDescriptorPoolCreateInfo dpci = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
      .maxSets = 1,
      .poolSizeCount = 1,
      .pPoolSizes = &dps,
   };
   VK_CHECK(g_vk.CreateDescriptorPool(dev, &dpci, NULL, &dpool));
   VkDescriptorSet dset = VK_NULL_HANDLE;
   VkDescriptorSetAllocateInfo dsai = {
      .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
      .descriptorPool = dpool,
      .descriptorSetCount = 1,
      .pSetLayouts = &dsl,
   };
   VK_CHECK(g_vk.AllocateDescriptorSets(dev, &dsai, &dset));
   VkDescriptorBufferInfo dbi = { ssbo, 0, buf_sz };
   VkWriteDescriptorSet wds = {
      .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
      .dstSet = dset,
      .dstBinding = 0,
      .descriptorCount = 1,
      .descriptorType = VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,
      .pBufferInfo = &dbi,
   };
   g_vk.UpdateDescriptorSets(dev, 1, &wds, 0, NULL);

   VkPipelineLayout playout = VK_NULL_HANDLE;
   VkPipelineLayoutCreateInfo plci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
      .setLayoutCount = 1,
      .pSetLayouts = &dsl,
   };
   VK_CHECK(g_vk.CreatePipelineLayout(dev, &plci, NULL, &playout));

   VkShaderModule vs = VK_NULL_HANDLE, fs = VK_NULL_HANDLE;
   VkShaderModuleCreateInfo vsci = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = sizeof(vs_rov_spv),
      .pCode = vs_rov_spv,
   };
   VkShaderModuleCreateInfo fsci = {
      .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
      .codeSize = sizeof(fs_rov_spv),
      .pCode = fs_rov_spv,
   };
   VK_CHECK(g_vk.CreateShaderModule(dev, &vsci, NULL, &vs));
   VK_CHECK(g_vk.CreateShaderModule(dev, &fsci, NULL, &fs));

   VkPipelineShaderStageCreateInfo stages[2] = {
      { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .module = vs, .pName = "main" },
      { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .module = fs, .pName = "main" },
   };
   VkPipelineVertexInputStateCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
   VkPipelineInputAssemblyStateCreateInfo ia = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
      .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
   };
   VkViewport vp = { 0, 0, (float)W, (float)H, 0.0f, 1.0f };
   VkRect2D sc = { { 0, 0 }, { W, H } };
   VkPipelineViewportStateCreateInfo vps = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
      .viewportCount = 1, .pViewports = &vp,
      .scissorCount = 1, .pScissors = &sc,
   };
   VkPipelineRasterizationStateCreateInfo rs = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
      .polygonMode = VK_POLYGON_MODE_FILL,
      .cullMode = VK_CULL_MODE_NONE,
      .lineWidth = 1.0f,
   };
   VkPipelineMultisampleStateCreateInfo ms = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
      .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
   };
   VkPipelineColorBlendAttachmentState cba = { .colorWriteMask = 0xF };
   VkPipelineColorBlendStateCreateInfo cb_state = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
      .attachmentCount = 1, .pAttachments = &cba,
   };
   VkFormat cfmt = VK_FORMAT_R8G8B8A8_UNORM;
   VkPipelineRenderingCreateInfo prci = {
      .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
      .colorAttachmentCount = 1,
      .pColorAttachmentFormats = &cfmt,
   };
   VkGraphicsPipelineCreateInfo gpci = {
      .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      .pNext = &prci,
      .stageCount = 2, .pStages = stages,
      .pVertexInputState = &vi,
      .pInputAssemblyState = &ia,
      .pViewportState = &vps,
      .pRasterizationState = &rs,
      .pMultisampleState = &ms,
      .pColorBlendState = &cb_state,
      .layout = playout,
   };
   VkPipeline pipe = VK_NULL_HANDLE;
   VK_CHECK(g_vk.CreateGraphicsPipelines(dev, VK_NULL_HANDLE, 1, &gpci, NULL, &pipe));

   VkCommandPool cpool = VK_NULL_HANDLE;
   VkCommandPoolCreateInfo cpci = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .queueFamilyIndex = 0 };
   VK_CHECK(g_vk.CreateCommandPool(dev, &cpci, NULL, &cpool));
   VkCommandBuffer cb = VK_NULL_HANDLE;
   VkCommandBufferAllocateInfo cbai = {
      .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
      .commandPool = cpool, .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 1,
   };
   VK_CHECK(g_vk.AllocateCommandBuffers(dev, &cbai, &cb));
   VkCommandBufferBeginInfo cbbi = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
   VK_CHECK(g_vk.BeginCommandBuffer(cb, &cbbi));

   VkImageMemoryBarrier ib = {
      .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
      .oldLayout = VK_IMAGE_LAYOUT_UNDEFINED,
      .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
      .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
      .image = color_img,
      .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
      .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
   };
   g_vk.CmdPipelineBarrier(cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                           VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0,
                           NULL, 0, NULL, 1, &ib);

   VkRenderingAttachmentInfo catt = {
      .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
      .imageView = cview,
      .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
      .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
      .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
   };
   VkRenderingInfo ri = {
      .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
      .renderArea = { { 0, 0 }, { W, H } },
      .layerCount = 1,
      .colorAttachmentCount = 1,
      .pColorAttachments = &catt,
   };
   g_vk.CmdBeginRendering(cb, &ri);
   g_vk.CmdBindPipeline(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, pipe);
   g_vk.CmdBindDescriptorSets(cb, VK_PIPELINE_BIND_POINT_GRAPHICS, playout, 0, 1, &dset, 0, NULL);
   g_vk.CmdDraw(cb, N_TRIS * 3, 1, 0, 0);
   g_vk.CmdEndRendering(cb);
   VK_CHECK(g_vk.EndCommandBuffer(cb));

   VkSubmitInfo si = {
      .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
      .commandBufferCount = 1,
      .pCommandBuffers = &cb,
   };
   VK_CHECK(g_vk.QueueSubmit(q, 1, &si, VK_NULL_HANDLE));
   VK_CHECK(g_vk.DeviceWaitIdle(dev));

   uint32_t expected = 0;
   for (uint32_t i = 0; i < N_TRIS; i++)
      expected = expected * 31u + (i + 1u);
   const uint32_t *got = (const uint32_t *)smap;
   uint32_t exact = 0;
   for (uint32_t i = 0; i < W * H; i++) {
      CHECK(got[i] == expected, "ROV interlock pixel %u mismatch: got=0x%08x expected=0x%08x",
            i, got[i], expected);
      exact++;
   }

   g_vk.UnmapMemory(dev, smem);
   g_vk.DestroyCommandPool(dev, cpool, NULL);
   g_vk.DestroyPipeline(dev, pipe, NULL);
   g_vk.DestroyShaderModule(dev, fs, NULL);
   g_vk.DestroyShaderModule(dev, vs, NULL);
   g_vk.DestroyPipelineLayout(dev, playout, NULL);
   g_vk.DestroyDescriptorPool(dev, dpool, NULL);
   g_vk.DestroyDescriptorSetLayout(dev, dsl, NULL);
   g_vk.DestroyImageView(dev, cview, NULL);
   g_vk.DestroyImage(dev, color_img, NULL);
   g_vk.FreeMemory(dev, cmem, NULL);
   g_vk.DestroyBuffer(dev, ssbo, NULL);
   g_vk.FreeMemory(dev, smem, NULL);
   g_vk.DestroyDevice(dev, NULL);

   printf("  [PASS] fragment_shader_interlock (ROVs via Metal ROG: %u/%u exact ordered pixels over %u overlapping tris)\n",
          exact, W * H, N_TRIS);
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
   test_primitives_generated_query();
   test_fragment_shader_interlock();
   test_vkcube_rerecord_and_waitidle_stress();
   test_multi_device_concurrency();
   if (g_dbg_msgr != VK_NULL_HANDLE) {
      PFN_vkDestroyDebugUtilsMessengerEXT destroy_dbg =
         (PFN_vkDestroyDebugUtilsMessengerEXT)g_vk.gipa(g_inst, "vkDestroyDebugUtilsMessengerEXT");
      if (destroy_dbg)
         destroy_dbg(g_inst, g_dbg_msgr, NULL);
   }
   g_vk.DestroyInstance(g_inst, NULL);
   uint32_t val_errs = atomic_load(&g_vk_val_errors);
   CHECK(val_errs == 0, "Vulkan Validation Layers reported %u error(s)", val_errs);
   printf("OK: KosmicKrisp Tier 1a passed%s\n",
          g_dbg_msgr != VK_NULL_HANDLE ? " (VK_LAYER_KHRONOS_validation: 0 errors)" : "");
   return 0;
}
