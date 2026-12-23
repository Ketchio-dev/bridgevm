// Fedora aarch64 guest, offscreen Vulkan only. Generate the headers here or on the host:
// glslangValidator -V --vn vert -o vert.h venus-depth.vert
// glslangValidator -V --vn frag -o frag.h venus-depth.frag
// gcc -std=c11 -Wall -Wextra -Werror venus-depth.c -lvulkan -o venus-depth
// export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
// timeout 30 ./venus-depth d16 && timeout 30 ./venus-depth d32
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>
#include "vert.h"
#include "frag.h"

#define CHECK(call) do { VkResult r = (call); if (r != VK_SUCCESS) { \
    fprintf(stderr, "%s failed: %d\n", #call, r); exit(1); } } while (0)

enum { SIZE = 64, WIDTH = 4 * SIZE, HEIGHT = 2 * SIZE, BYTES = WIDTH * HEIGHT * 4 };
static VkDevice device;
static VkPhysicalDeviceMemoryProperties mem;

static VkDeviceMemory allocate(VkMemoryRequirements req, VkMemoryPropertyFlags flags) {
    for (uint32_t i = 0; i < mem.memoryTypeCount; ++i) {
        if (!(req.memoryTypeBits & (1u << i)) || (mem.memoryTypes[i].propertyFlags & flags) != flags)
            continue;
        VkMemoryAllocateInfo info = { .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
            .allocationSize = req.size, .memoryTypeIndex = i };
        VkDeviceMemory memory;
        CHECK(vkAllocateMemory(device, &info, NULL, &memory));
        return memory;
    }
    fprintf(stderr, "No compatible memory: types=%#x flags=%#x\n", req.memoryTypeBits, flags);
    exit(1);
}

static VkShaderModule shader(const uint32_t *code, size_t size) {
    VkShaderModuleCreateInfo info = { .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
        .codeSize = size, .pCode = code };
    VkShaderModule module;
    CHECK(vkCreateShaderModule(device, &info, NULL, &module));
    return module;
}

// Base (cx +/- 12, 8), apex (cx, 56). No pixel center lies on an edge.
static int inside(int x, int y, int cx) {
    return y >= 8 && 4 * abs(2 * x + 1 - 2 * cx) + 2 * y + 1 < 112;
}

static int verify(const unsigned char *pixels) {
    const unsigned char red[] = {255, 0, 0, 255}, green[] = {0, 255, 0, 255}, blue[] = {0, 0, 255, 255};
    int failed = 0;
    for (int tile = 0; tile < 8; ++tile) {
        int depth = tile / 4, near_green = (tile / 2) % 2, last_green = !(tile % 2);
        int green_wins = depth ? near_green : last_green;
        int errors = 0;
        for (int y = 0; y < SIZE; ++y) {
            for (int x = 0; x < SIZE; ++x) {
                int r = inside(x, y, 26), g = inside(x, y, 38);
                const unsigned char *want = g && (!r || green_wins) ? green : r ? red : blue;
                const unsigned char *p = pixels + 4 * ((depth * SIZE + y) * WIDTH + (tile % 4) * SIZE + x);
                if (!memcmp(p, want, 4)) continue;
                if (++errors == 1)
                    fprintf(stderr, "Tile %d (%d,%d): expected %u %u %u %u, got %u %u %u %u\n",
                            tile, x, y, want[0], want[1], want[2], want[3], p[0], p[1], p[2], p[3]);
            }
        }
        printf("Tile %d depth=%s near=%s last=%s expected overlap=%s wrong pixels=%d\n",
               tile, depth ? "less" : "off", near_green ? "green" : "red",
               last_green ? "green" : "red", green_wins ? "green" : "red", errors);
        failed |= errors != 0;
    }
    return failed;
}

static int render(VkFormat depth_format) {
    VkQueue queue;
    vkGetDeviceQueue(device, 0, 0, &queue);
    VkImage images[2];
    VkDeviceMemory memory[2];
    VkImageView views[2];
    VkAttachmentDescription attachments[2] = {0};
    VkMemoryRequirements req;
    for (int i = 0; i < 2; ++i) {
        VkImageCreateInfo image = { .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .imageType = VK_IMAGE_TYPE_2D, .format = i ? depth_format : VK_FORMAT_R8G8B8A8_UNORM,
            .extent = {WIDTH, HEIGHT, 1}, .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT,
            .usage = i ? VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT :
                         VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT };
        CHECK(vkCreateImage(device, &image, NULL, &images[i]));
        vkGetImageMemoryRequirements(device, images[i], &req);
        memory[i] = allocate(req, 0);
        CHECK(vkBindImageMemory(device, images[i], memory[i], 0));
        VkImageViewCreateInfo view = { .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = images[i], .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = image.format,
            .subresourceRange = {i ? VK_IMAGE_ASPECT_DEPTH_BIT : VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1} };
        CHECK(vkCreateImageView(device, &view, NULL, &views[i]));
        attachments[i] = (VkAttachmentDescription){ .format = image.format, .samples = image.samples,
            .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR,
            .storeOp = i ? VK_ATTACHMENT_STORE_OP_DONT_CARE : VK_ATTACHMENT_STORE_OP_STORE,
            .stencilLoadOp = VK_ATTACHMENT_LOAD_OP_DONT_CARE, .stencilStoreOp = VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .finalLayout = i ? VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL : VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL };
    }
    VkAttachmentReference color = {0, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkAttachmentReference depth = {1, VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sub = { .pipelineBindPoint = VK_PIPELINE_BIND_POINT_GRAPHICS,
        .colorAttachmentCount = 1, .pColorAttachments = &color, .pDepthStencilAttachment = &depth };
    VkSubpassDependency copy = { .srcSubpass = 0, .dstSubpass = VK_SUBPASS_EXTERNAL,
        .srcStageMask = VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, .dstStageMask = VK_PIPELINE_STAGE_TRANSFER_BIT,
        .srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT };
    VkRenderPassCreateInfo rp = { .sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
        .attachmentCount = 2, .pAttachments = attachments, .subpassCount = 1, .pSubpasses = &sub,
        .dependencyCount = 1, .pDependencies = &copy };
    VkRenderPass pass;
    CHECK(vkCreateRenderPass(device, &rp, NULL, &pass));
    VkFramebufferCreateInfo fb = { .sType = VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
        .renderPass = pass, .attachmentCount = 2, .pAttachments = views, .width = WIDTH, .height = HEIGHT, .layers = 1 };
    VkFramebuffer framebuffer;
    CHECK(vkCreateFramebuffer(device, &fb, NULL, &framebuffer));

    VkPipelineLayoutCreateInfo pl = { .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO };
    VkPipelineLayout layout;
    CHECK(vkCreatePipelineLayout(device, &pl, NULL, &layout));
    VkPipelineShaderStageCreateInfo stages[] = {
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT,
          .module = shader(vert, sizeof(vert)), .pName = "main" },
        { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
          .module = shader(frag, sizeof(frag)), .pName = "main" }
    };
    VkPipelineVertexInputStateCreateInfo vi = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
    VkPipelineInputAssemblyStateCreateInfo ia = { .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST };
    VkRect2D area = {{0, 0}, {WIDTH, HEIGHT}};
    VkPipelineViewportStateCreateInfo vp = { .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        .viewportCount = 1, .scissorCount = 1, .pScissors = &area };
    VkDynamicState viewport = VK_DYNAMIC_STATE_VIEWPORT;
    VkPipelineDynamicStateCreateInfo dyn = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
        .dynamicStateCount = 1, .pDynamicStates = &viewport };
    VkPipelineRasterizationStateCreateInfo raster = { .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        .polygonMode = VK_POLYGON_MODE_FILL, .lineWidth = 1 };
    VkPipelineMultisampleStateCreateInfo ms = { .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT };
    VkPipelineColorBlendAttachmentState rgba = { .colorWriteMask = 0xf };
    VkPipelineColorBlendStateCreateInfo blend = { .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        .attachmentCount = 1, .pAttachments = &rgba };
    VkPipelineDepthStencilStateCreateInfo ds = { .sType = VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
        .depthCompareOp = VK_COMPARE_OP_LESS };
    VkGraphicsPipelineCreateInfo gp = { .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
        .stageCount = 2, .pStages = stages, .pVertexInputState = &vi, .pInputAssemblyState = &ia,
        .pViewportState = &vp, .pDynamicState = &dyn, .pRasterizationState = &raster, .pMultisampleState = &ms,
        .pDepthStencilState = &ds, .pColorBlendState = &blend, .layout = layout, .renderPass = pass };
    VkPipeline pipelines[2];
    for (int i = 0; i < 2; ++i) {
        ds.depthTestEnable = ds.depthWriteEnable = i;
        CHECK(vkCreateGraphicsPipelines(device, VK_NULL_HANDLE, 1, &gp, NULL, &pipelines[i]));
    }

    VkBufferCreateInfo bc = { .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = BYTES, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT };
    VkBuffer buffer;
    CHECK(vkCreateBuffer(device, &bc, NULL, &buffer));
    vkGetBufferMemoryRequirements(device, buffer, &req);
    VkDeviceMemory output = allocate(req, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT);
    CHECK(vkBindBufferMemory(device, buffer, output, 0));
    VkCommandPoolCreateInfo pc = { .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO };
    VkCommandPool pool;
    CHECK(vkCreateCommandPool(device, &pc, NULL, &pool));
    VkCommandBufferAllocateInfo ac = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
        .commandPool = pool, .commandBufferCount = 1 };
    VkCommandBuffer cmd;
    CHECK(vkAllocateCommandBuffers(device, &ac, &cmd));
    VkCommandBufferBeginInfo begin = { .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO };
    CHECK(vkBeginCommandBuffer(cmd, &begin));
    VkClearValue clear[] = { { .color = { .float32 = {0, 0, 1, 1} } }, { .depthStencil = {1, 0} } };
    VkRenderPassBeginInfo start = { .sType = VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
        .renderPass = pass, .framebuffer = framebuffer, .renderArea = area, .clearValueCount = 2, .pClearValues = clear };
    vkCmdBeginRenderPass(cmd, &start, VK_SUBPASS_CONTENTS_INLINE);
    // Top row: last draw wins. Bottom row: smaller Z wins. Columns swap order and Z independently.
    for (int row = 0; row < 2; ++row) {
        vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_GRAPHICS, pipelines[row]);
        for (int col = 0; col < 4; ++col) {
            VkViewport tile = {col * SIZE, row * SIZE, SIZE, SIZE, 0, 1};
            vkCmdSetViewport(cmd, 0, 1, &tile);
            for (int draw = 0; draw < 2; ++draw) {
                int green = draw ^ (col & 1);
                int far = green ^ (col >> 1);
                vkCmdDraw(cmd, 3, 1, 3 * (green + 2 * far), 0);
            }
        }
    }
    vkCmdEndRenderPass(cmd);
    VkBufferImageCopy region = { .imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1},
        .imageExtent = {WIDTH, HEIGHT, 1} };
    vkCmdCopyImageToBuffer(cmd, images[0], VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buffer, 1, &region);
    VkMemoryBarrier barrier = { .sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
        .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT, .dstAccessMask = VK_ACCESS_HOST_READ_BIT };
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT,
                         0, 1, &barrier, 0, NULL, 0, NULL);
    CHECK(vkEndCommandBuffer(cmd));
    VkSubmitInfo submit = { .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd };
    CHECK(vkQueueSubmit(queue, 1, &submit, VK_NULL_HANDLE));
    CHECK(vkQueueWaitIdle(queue));
    void *mapped;
    CHECK(vkMapMemory(device, output, 0, BYTES, 0, &mapped));
    int failed = verify(mapped);
    vkUnmapMemory(device, output);
    vkDestroyCommandPool(device, pool, NULL);
    vkDestroyBuffer(device, buffer, NULL);
    vkFreeMemory(device, output, NULL);
    for (int i = 0; i < 2; ++i) {
        vkDestroyPipeline(device, pipelines[i], NULL);
        vkDestroyShaderModule(device, stages[i].module, NULL);
    }
    vkDestroyPipelineLayout(device, layout, NULL);
    vkDestroyFramebuffer(device, framebuffer, NULL);
    vkDestroyRenderPass(device, pass, NULL);
    for (int i = 0; i < 2; ++i) {
        vkDestroyImageView(device, views[i], NULL);
        vkDestroyImage(device, images[i], NULL);
        vkFreeMemory(device, memory[i], NULL);
    }
    return failed;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "d16") && strcmp(argv[1], "d32"))) {
        fprintf(stderr, "Usage: %s d16|d32\n", argv[0]);
        return 2;
    }
    VkFormat format = !strcmp(argv[1], "d16") ? VK_FORMAT_D16_UNORM : VK_FORMAT_D32_SFLOAT;
    VkApplicationInfo app = { .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2 };
    VkInstanceCreateInfo create = { .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app };
    VkInstance instance;
    CHECK(vkCreateInstance(&create, NULL, &instance));
    uint32_t count = 1;
    VkPhysicalDevice gpu;
    CHECK(vkEnumeratePhysicalDevices(instance, &count, &gpu));
    if (!count) return 1;
    VkPhysicalDeviceDriverProperties driver = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES };
    VkPhysicalDeviceProperties2 props = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &driver };
    vkGetPhysicalDeviceProperties2(gpu, &props);
    fprintf(stderr, "Vulkan: %s (%s), driverID=%d, depth=%s\n", props.properties.deviceName,
            driver.driverInfo, driver.driverID, argv[1]);
    if (driver.driverID != VK_DRIVER_ID_MESA_VENUS || props.properties.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU ||
        !strstr(props.properties.deviceName, "Apple")) {
        fprintf(stderr, "Expected Mesa Venus on an Apple GPU\n");
        return 1;
    }
    vkGetPhysicalDeviceMemoryProperties(gpu, &mem);
    // As in venus-readback.c, family 0 is the general-purpose queue on this guest.
    float priority = 1;
    VkDeviceQueueCreateInfo q = { .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
        .queueCount = 1, .pQueuePriorities = &priority };
    VkDeviceCreateInfo dc = { .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
        .queueCreateInfoCount = 1, .pQueueCreateInfos = &q };
    CHECK(vkCreateDevice(gpu, &dc, NULL, &device));
    int failed = render(format);
    vkDestroyDevice(device, NULL);
    vkDestroyInstance(instance, NULL);
    if (!failed) printf("Venus: verified %s depth occlusion and controls (%d RGBA8 pixels)\n", argv[1], WIDTH * HEIGHT);
    return failed;
}
