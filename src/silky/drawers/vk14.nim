when not defined(windows):
  {.error: "The Silky Vulkan backend currently requires Windows.".}

import
  std/tables,
  pixie, vmath, windy,
  ../common
import pkg/vk14 except Window

when not defined(shadyBinaryShaders):
  import std/os, shady, silky/drawers/shader

const
  InitialVertexCapacity = 4096

when not defined(shadyBinaryShaders):
  const
    ShaderDir = currentSourcePath().parentDir / "shaders"
    VertexGlslPath = ShaderDir / "silky.vert"
    FragmentGlslPath = ShaderDir / "silky.frag"
    VertexSpvPath = ShaderDir / "silky.vert.spv"
    FragmentSpvPath = ShaderDir / "silky.frag.spv"

const
  ShaderUniformFloatCount = 4

type
  DrawerVertex* {.packed.} = object
    pos*: Vec2
    uv*: Vec2
    color*: ColorRGBX
    clipPos*: Vec2
    clipSize*: Vec2
    maskUv*: Vec2
    texture*: uint32

  DrawerTexture = object
    image: VkImage
    memory: VkDeviceMemory
    view: VkImageView
    descriptorPool: VkDescriptorPool
    descriptorSet: VkDescriptorSet
    size: IVec2
    ready: bool

  VkRenderer = object
    descriptorSetLayout: VkDescriptorSetLayout
    pipelineLayout: VkPipelineLayout
    renderPass: VkRenderPass
    pipeline: VkPipeline
    imageViews: seq[VkImageView]
    framebuffers: seq[VkFramebuffer]
    commandBuffers: seq[VkCommandBuffer]
    atlas: DrawerTexture
    textures: Table[uint32, DrawerTexture]
    nextTexture: uint32
    samplers: array[bool, VkSampler]
    vertexBuffer: VkBuffer
    vertexBufferMemory: VkDeviceMemory
    vertexBufferPtr: pointer
    maxVertexCount: int

  Drawer* = ref object
    window: Window
    ctx: VulkanContext
    renderer: VkRenderer
    viewportSize: IVec2
    clearColor: array[4, float32]
    pendingResize: bool
    layers*: array[2, seq[DrawerVertex]]
    currentLayer*: int
    layerStack*: seq[int]

proc clampViewport(size: IVec2): IVec2 =
  ivec2(max(1'i32, size.x), max(1'i32, size.y))

proc requiresSwapChainRecreate(vkResult: VkResult): bool =
  let code = vkResult.int32
  code == VK_SUBOPTIMAL_KHR.int32 or
    code == VK_ERROR_OUT_OF_DATE_KHR.int32

proc findMemoryType(
  ctx: VulkanContext, typeFilter: uint32, properties: uint32
): uint32 =
  var memProperties: VkPhysicalDeviceMemoryProperties
  vkGetPhysicalDeviceMemoryProperties(
    ctx.physicalDevice, memProperties.addr)
  for i in 0'u32 ..< memProperties.memoryTypeCount:
    let flags = memProperties.memoryTypes[i].propertyFlags.uint32
    if ((typeFilter shr i) and 1'u32) == 1'u32 and
       (flags and properties) == properties:
      return i
  raise newException(Exception,
    "Failed to find suitable Vulkan memory type")

proc createShaderModule(device: VkDevice, code: string): VkShaderModule =
  var createInfo = VkShaderModuleCreateInfo(
    sType: VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
    codeSize: code.len.uint32,
    pCode: cast[ptr uint32](code[0].unsafeAddr)
  )
  checkVk(vkCreateShaderModule(
    device, createInfo.addr, nil, result.addr),
    "Creating shader module")

proc createBuffer(
  ctx: VulkanContext, size: VkDeviceSize, usage, properties: uint32,
  buffer: var VkBuffer, memory: var VkDeviceMemory
) =
  var bufferInfo = VkBufferCreateInfo(
    sType: VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    size: size,
    usage: VkBufferUsageFlags(usage),
    sharingMode: VK_SHARING_MODE_EXCLUSIVE,
  )
  checkVk(vkCreateBuffer(
    ctx.device, bufferInfo.addr, nil, buffer.addr),
    "Creating buffer")

  var memRequirements: VkMemoryRequirements
  vkGetBufferMemoryRequirements(ctx.device, buffer, memRequirements.addr)

  var allocInfo = VkMemoryAllocateInfo(
    sType: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    allocationSize: memRequirements.size,
    memoryTypeIndex: findMemoryType(
      ctx, memRequirements.memoryTypeBits, properties)
  )
  checkVk(vkAllocateMemory(
    ctx.device, allocInfo.addr, nil, memory.addr),
    "Allocating buffer memory")
  checkVk(vkBindBufferMemory(
    ctx.device, buffer, memory, VkDeviceSize(0)),
    "Binding buffer memory")

proc beginSingleTimeCommands(ctx: VulkanContext): VkCommandBuffer =
  var allocInfo = VkCommandBufferAllocateInfo(
    sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    commandPool: ctx.commandPool,
    level: VK_COMMAND_BUFFER_LEVEL_PRIMARY,
    commandBufferCount: 1
  )
  checkVk(vkAllocateCommandBuffers(
    ctx.device, allocInfo.addr, result.addr),
    "Allocating single-use command buffer")
  var beginInfo = VkCommandBufferBeginInfo(
    sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    flags: VkCommandBufferUsageFlags(
      VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT)
  )
  checkVk(vkBeginCommandBuffer(result, beginInfo.addr),
    "Beginning single-use command buffer")

proc endSingleTimeCommands(
  ctx: VulkanContext, commandBuffer: VkCommandBuffer
) =
  checkVk(vkEndCommandBuffer(commandBuffer),
    "Ending single-use command buffer")
  var submitInfo = VkSubmitInfo(
    sType: VK_STRUCTURE_TYPE_SUBMIT_INFO,
    commandBufferCount: 1,
    pCommandBuffers: unsafeAddr commandBuffer
  )
  checkVk(vkQueueSubmit(
    ctx.graphicsQueue, 1, submitInfo.addr, VkFence(0)),
    "Submitting single-use command buffer")
  checkVk(vkQueueWaitIdle(ctx.graphicsQueue),
    "Waiting for queue idle")
  vkFreeCommandBuffers(
    ctx.device, ctx.commandPool, 1, unsafeAddr commandBuffer)

proc transitionImageLayout(
  commands: VkCommandBuffer, image: VkImage, oldLayout, newLayout: VkImageLayout
) =
  var barrier = VkImageMemoryBarrier(
    sType: VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,
    oldLayout: oldLayout,
    newLayout: newLayout,
    srcQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
    dstQueueFamilyIndex: VK_QUEUE_FAMILY_IGNORED,
    image: image,
    subresourceRange: VkImageSubresourceRange(
      aspectMask: VkImageAspectFlags(VK_IMAGE_ASPECT_COLOR_BIT),
      baseMipLevel: 0, levelCount: 1,
      baseArrayLayer: 0, layerCount: 1
    )
  )
  var sourceStage, destinationStage: VkPipelineStageFlagBits
  if newLayout == VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL:
    barrier.dstAccessMask = VkAccessFlags(VK_ACCESS_TRANSFER_WRITE_BIT)
    destinationStage = VK_PIPELINE_STAGE_TRANSFER_BIT
    if oldLayout == VK_IMAGE_LAYOUT_UNDEFINED:
      sourceStage = VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT
    else:
      barrier.srcAccessMask = VkAccessFlags(VK_ACCESS_SHADER_READ_BIT)
      sourceStage = VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT
  else:
    barrier.srcAccessMask = VkAccessFlags(VK_ACCESS_TRANSFER_WRITE_BIT)
    barrier.dstAccessMask = VkAccessFlags(VK_ACCESS_SHADER_READ_BIT)
    sourceStage = VK_PIPELINE_STAGE_TRANSFER_BIT
    destinationStage = VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT
  vkCmdPipelineBarrier(commands, VkPipelineStageFlags(sourceStage),
    VkPipelineStageFlags(destinationStage), VkDependencyFlags(0),
    0, nil, 0, nil, 1, barrier.addr)

proc destroyTexture(ctx: VulkanContext, texture: DrawerTexture) =
  if texture.descriptorPool.int64 != 0:
    vkDestroyDescriptorPool(ctx.device, texture.descriptorPool, nil)
  if texture.view.int64 != 0:
    vkDestroyImageView(ctx.device, texture.view, nil)
  if texture.image.int64 != 0:
    vkDestroyImage(ctx.device, texture.image, nil)
  if texture.memory.int64 != 0:
    vkFreeMemory(ctx.device, texture.memory, nil)

proc newTexture(ctx: VulkanContext, layout: VkDescriptorSetLayout,
    sampler: VkSampler, width, height: int): DrawerTexture =
  if width <= 0 or height <= 0:
    raise newException(SilkyError, "Image texture dimensions must be positive.")
  var properties: VkPhysicalDeviceProperties
  vkGetPhysicalDeviceProperties(ctx.physicalDevice, properties.addr)
  let maximum = properties.limits.maxImageDimension2D.int
  if width > maximum or height > maximum:
    raise newException(SilkyError, "Image texture exceeds the GPU size limit.")

  var complete = false
  defer:
    if not complete:
      destroyTexture(ctx, result)
  var imageInfo = VkImageCreateInfo(
    sType: VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    imageType: VK_IMAGE_TYPE_2D,
    format: VK_FORMAT_R8G8B8A8_UNORM,
    extent: VkExtent3D(width: width.uint32, height: height.uint32, depth: 1),
    mipLevels: 1, arrayLayers: 1,
    samples: VK_SAMPLE_COUNT_1_BIT,
    tiling: VK_IMAGE_TILING_OPTIMAL,
    usage: VkImageUsageFlags(VK_IMAGE_USAGE_TRANSFER_DST_BIT.uint32 or
      VK_IMAGE_USAGE_SAMPLED_BIT.uint32),
    sharingMode: VK_SHARING_MODE_EXCLUSIVE,
    initialLayout: VK_IMAGE_LAYOUT_UNDEFINED
  )
  checkVk(vkCreateImage(ctx.device, imageInfo.addr, nil, result.image.addr),
    "Creating texture image")

  var requirements: VkMemoryRequirements
  vkGetImageMemoryRequirements(ctx.device, result.image, requirements.addr)
  var allocInfo = VkMemoryAllocateInfo(
    sType: VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    allocationSize: requirements.size,
    memoryTypeIndex: findMemoryType(ctx, requirements.memoryTypeBits,
      VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT.uint32)
  )
  checkVk(vkAllocateMemory(ctx.device, allocInfo.addr, nil, result.memory.addr),
    "Allocating texture memory")
  checkVk(vkBindImageMemory(ctx.device, result.image, result.memory, VkDeviceSize(0)),
    "Binding texture memory")

  var viewInfo = VkImageViewCreateInfo(
    sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
    image: result.image,
    viewType: VK_IMAGE_VIEW_TYPE_2D,
    format: VK_FORMAT_R8G8B8A8_UNORM,
    subresourceRange: VkImageSubresourceRange(
      aspectMask: VkImageAspectFlags(VK_IMAGE_ASPECT_COLOR_BIT),
      baseMipLevel: 0, levelCount: 1,
      baseArrayLayer: 0, layerCount: 1)
  )
  checkVk(vkCreateImageView(ctx.device, viewInfo.addr, nil, result.view.addr),
    "Creating texture image view")

  var poolSize = VkDescriptorPoolSize(
    `type`: VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, descriptorCount: 1)
  var poolInfo = VkDescriptorPoolCreateInfo(
    sType: VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
    maxSets: 1, poolSizeCount: 1, pPoolSizes: poolSize.addr
  )
  checkVk(vkCreateDescriptorPool(ctx.device, poolInfo.addr, nil,
    result.descriptorPool.addr), "Creating texture descriptor pool")
  var setInfo = VkDescriptorSetAllocateInfo(
    sType: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
    descriptorPool: result.descriptorPool,
    descriptorSetCount: 1, pSetLayouts: unsafeAddr layout
  )
  checkVk(vkAllocateDescriptorSets(ctx.device, setInfo.addr, result.descriptorSet.addr),
    "Allocating texture descriptor set")

  var info = VkDescriptorImageInfo(
    sampler: sampler, imageView: result.view,
    imageLayout: VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
  var write = VkWriteDescriptorSet(
    sType: VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
    dstSet: result.descriptorSet,
    dstBinding: 0, descriptorCount: 1,
    descriptorType: VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    pImageInfo: info.addr
  )
  vkUpdateDescriptorSets(ctx.device, 1, write.addr, 0, nil)
  result.size = ivec2(width.int32, height.int32)
  complete = true

proc uploadRows(ctx: VulkanContext, target: var DrawerTexture, image: Image,
    firstRow, rowCount: int) =
  ## Stages just the requested rows and keeps previously uploaded rows in place.
  let bytes = rowCount * image.width * sizeof(ColorRGBX)
  var
    buffer: VkBuffer
    memory: VkDeviceMemory
  defer:
    if buffer.int64 != 0: vkDestroyBuffer(ctx.device, buffer, nil)
    if memory.int64 != 0: vkFreeMemory(ctx.device, memory, nil)
  createBuffer(ctx, VkDeviceSize(bytes), VK_BUFFER_USAGE_TRANSFER_SRC_BIT.uint32,
    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT.uint32 or
      VK_MEMORY_PROPERTY_HOST_COHERENT_BIT.uint32, buffer, memory)
  var mapped: pointer
  checkVk(vkMapMemory(ctx.device, memory, VkDeviceSize(0), VkDeviceSize(bytes),
    VkMemoryMapFlags(0), mapped.addr), "Mapping staging buffer")
  copyMem(mapped, unsafeAddr image.data[firstRow * image.width], bytes)
  vkUnmapMemory(ctx.device, memory)

  let
    commands = beginSingleTimeCommands(ctx)
    oldLayout = if target.ready: VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL
      else: VK_IMAGE_LAYOUT_UNDEFINED
  transitionImageLayout(commands, target.image, oldLayout,
    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL)
  var region = VkBufferImageCopy(
    imageOffset: VkOffset3D(y: firstRow.int32),
    imageSubresource: VkImageSubresourceLayers(
      aspectMask: VkImageAspectFlags(VK_IMAGE_ASPECT_COLOR_BIT), layerCount: 1
    ),
    imageExtent: VkExtent3D(width: image.width.uint32, height: rowCount.uint32, depth: 1)
  )
  vkCmdCopyBufferToImage(commands, buffer, target.image,
    VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, region.addr)
  transitionImageLayout(commands, target.image, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
    VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)
  endSingleTimeCommands(ctx, commands)
  target.ready = true

proc allocateTexture*(drawer: Drawer, width, height: int, nearest = false): uint32 =
  if drawer.renderer.nextTexture == high(uint32):
    raise newException(SilkyError, "Image texture handles are exhausted.")
  let target = newTexture(drawer.ctx, drawer.renderer.descriptorSetLayout,
    drawer.renderer.samplers[nearest], width, height)
  inc drawer.renderer.nextTexture
  result = drawer.renderer.nextTexture
  drawer.renderer.textures[result] = target

proc uploadTextureRows*(drawer: Drawer, texture: uint32, image: Image,
    firstRow, rowCount: int) =
  if texture notin drawer.renderer.textures or image.isNil:
    raise newException(SilkyError, "Cannot upload an unknown image texture.")
  if drawer.renderer.textures[texture].size != ivec2(image.width.int32, image.height.int32) or
      firstRow < 0 or rowCount < 0 or firstRow > image.height or
      rowCount > image.height - firstRow:
    raise newException(SilkyError, "Image texture upload bounds are invalid.")
  if rowCount > 0:
    uploadRows(drawer.ctx, drawer.renderer.textures[texture], image, firstRow, rowCount)

proc deleteTexture*(drawer: Drawer, texture: uint32) =
  if texture in drawer.renderer.textures:
    checkVk(vkQueueWaitIdle(drawer.ctx.graphicsQueue), "Waiting to release texture")
    destroyTexture(drawer.ctx, drawer.renderer.textures[texture])
    drawer.renderer.textures.del(texture)

proc uploadAtlas*(drawer: Drawer, image: Image) =
  ## Refreshes the atlas in place or replaces it when its dimensions change.
  if image.isNil or image.width <= 0 or image.height <= 0:
    raise newException(SilkyError, "Cannot upload an empty atlas image.")
  if drawer.renderer.atlas.size == ivec2(image.width.int32, image.height.int32):
    uploadRows(drawer.ctx, drawer.renderer.atlas, image, 0, image.height)
    return
  var replacement = newTexture(
    drawer.ctx,
    drawer.renderer.descriptorSetLayout,
    drawer.renderer.samplers[false],
    image.width,
    image.height
  )
  defer:
    destroyTexture(drawer.ctx, replacement)
  uploadRows(drawer.ctx, replacement, image, 0, image.height)
  swap(drawer.renderer.atlas, replacement)

proc createDescriptorResources(ctx: VulkanContext, renderer: var VkRenderer) =
  var layoutBinding = VkDescriptorSetLayoutBinding(
    binding: 0,
    descriptorType: VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    descriptorCount: 1,
    stageFlags: VkShaderStageFlags(VK_SHADER_STAGE_FRAGMENT_BIT)
  )
  var layoutInfo = VkDescriptorSetLayoutCreateInfo(
    sType: VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    bindingCount: 1, pBindings: layoutBinding.addr
  )
  checkVk(vkCreateDescriptorSetLayout(ctx.device, layoutInfo.addr, nil,
    renderer.descriptorSetLayout.addr), "Creating descriptor set layout")
  for nearest in [false, true]:
    let filter = if nearest: VK_FILTER_NEAREST else: VK_FILTER_LINEAR
    var info = VkSamplerCreateInfo(
      sType: VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
      magFilter: filter,
      minFilter: filter,
      mipmapMode: VK_SAMPLER_MIPMAP_MODE_NEAREST,
      addressModeU: VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
      addressModeV: VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
      addressModeW: VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
      maxAnisotropy: 1,
      compareOp: VK_COMPARE_OP_ALWAYS,
      borderColor: VK_BORDER_COLOR_INT_OPAQUE_BLACK
    )
    checkVk(vkCreateSampler(ctx.device, info.addr, nil, renderer.samplers[nearest].addr),
      "Creating texture sampler")

proc createSwapChainImageViews(
  ctx: VulkanContext, renderer: var VkRenderer
) =
  renderer.imageViews.setLen(ctx.swapChainImages.len)
  for i, image in ctx.swapChainImages:
    var createInfo = VkImageViewCreateInfo(
      sType: VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
      image: image,
      viewType: VK_IMAGE_VIEW_TYPE_2D,
      format: ctx.swapChainImageFormat,
      components: VkComponentMapping(
        r: VK_COMPONENT_SWIZZLE_IDENTITY,
        g: VK_COMPONENT_SWIZZLE_IDENTITY,
        b: VK_COMPONENT_SWIZZLE_IDENTITY,
        a: VK_COMPONENT_SWIZZLE_IDENTITY),
      subresourceRange: VkImageSubresourceRange(
        aspectMask: VkImageAspectFlags(VK_IMAGE_ASPECT_COLOR_BIT),
        baseMipLevel: 0, levelCount: 1,
        baseArrayLayer: 0, layerCount: 1)
    )
    checkVk(vkCreateImageView(
      ctx.device, createInfo.addr, nil, renderer.imageViews[i].addr),
      "Creating swapchain image view")

proc createRenderPass(ctx: VulkanContext, renderer: var VkRenderer) =
  var
    colorAttachment = VkAttachmentDescription(
      format: ctx.swapChainImageFormat,
      samples: VK_SAMPLE_COUNT_1_BIT,
      loadOp: VK_ATTACHMENT_LOAD_OP_CLEAR,
      storeOp: VK_ATTACHMENT_STORE_OP_STORE,
      stencilLoadOp: VK_ATTACHMENT_LOAD_OP_DONT_CARE,
      stencilStoreOp: VK_ATTACHMENT_STORE_OP_DONT_CARE,
      initialLayout: VK_IMAGE_LAYOUT_UNDEFINED,
      finalLayout: VK_IMAGE_LAYOUT_PRESENT_SRC_KHR
    )
    colorAttachmentRef = VkAttachmentReference(
      attachment: 0,
      layout: VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL)
    subpass = VkSubpassDescription(
      pipelineBindPoint: VK_PIPELINE_BIND_POINT_GRAPHICS,
      colorAttachmentCount: 1,
      pColorAttachments: colorAttachmentRef.addr
    )
    dependency = VkSubpassDependency(
      srcSubpass: VK_SUBPASS_EXTERNAL, dstSubpass: 0,
      srcStageMask: VkPipelineStageFlags(
        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
      srcAccessMask: VkAccessFlags(0),
      dstStageMask: VkPipelineStageFlags(
        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT),
      dstAccessMask: VkAccessFlags(
        VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT)
    )
    renderPassInfo = VkRenderPassCreateInfo(
      sType: VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
      attachmentCount: 1, pAttachments: colorAttachment.addr,
      subpassCount: 1, pSubpasses: subpass.addr,
      dependencyCount: 1, pDependencies: dependency.addr
    )
  checkVk(vkCreateRenderPass(
    ctx.device, renderPassInfo.addr, nil, renderer.renderPass.addr),
    "Creating render pass")

proc createGraphicsPipeline(ctx: VulkanContext, renderer: var VkRenderer) =
  when defined(shadyBinaryShaders):
    const
      vertShaderCode = staticRead("shaders/silky.vert.spv")
      fragShaderCode = staticRead("shaders/silky.frag.spv")
  else:
    const
      vertShaderCode = compileSpirvShader(
        toShader(silkyVert, vulkanGlsl450, shaderVertex),
        VertexGlslPath,
        VertexSpvPath,
        binaryVertex
      )
      fragShaderCode = compileSpirvShader(
        toShader(silkyFrag, vulkanGlsl450, shaderFragment),
        FragmentGlslPath,
        FragmentSpvPath,
        binaryFragment
      )
  let
    vertModule = createShaderModule(ctx.device, vertShaderCode)
    fragModule = createShaderModule(ctx.device, fragShaderCode)
  try:
    var
      vertStage = VkPipelineShaderStageCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        stage: VK_SHADER_STAGE_VERTEX_BIT,
        module: vertModule, pName: "main")
      fragStage = VkPipelineShaderStageCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
        stage: VK_SHADER_STAGE_FRAGMENT_BIT,
        module: fragModule, pName: "main")
      shaderStages = [vertStage, fragStage]

      bindingDesc = VkVertexInputBindingDescription(
        binding: 0,
        stride: uint32(sizeof(DrawerVertex)),
        inputRate: VK_VERTEX_INPUT_RATE_VERTEX)
      attributeDescs = [
        VkVertexInputAttributeDescription(
          location: 0, binding: 0,
          format: VK_FORMAT_R32G32_SFLOAT, offset: 0),
        VkVertexInputAttributeDescription(
          location: 1, binding: 0,
          format: VK_FORMAT_R32G32_SFLOAT, offset: 8),
        VkVertexInputAttributeDescription(
          location: 2, binding: 0,
          format: VK_FORMAT_R8G8B8A8_UNORM, offset: 16),
        VkVertexInputAttributeDescription(
          location: 3, binding: 0,
          format: VK_FORMAT_R32G32_SFLOAT, offset: 20),
        VkVertexInputAttributeDescription(
          location: 4, binding: 0,
          format: VK_FORMAT_R32G32_SFLOAT, offset: 28),
        VkVertexInputAttributeDescription(
          location: 5, binding: 0,
          format: VK_FORMAT_R32G32_SFLOAT, offset: 36),
      ]
      vertexInputInfo = VkPipelineVertexInputStateCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
        vertexBindingDescriptionCount: 1,
        pVertexBindingDescriptions: bindingDesc.addr,
        vertexAttributeDescriptionCount: uint32(attributeDescs.len),
        pVertexAttributeDescriptions: attributeDescs[0].addr)
      inputAssembly = VkPipelineInputAssemblyStateCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
        topology: VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST,
        primitiveRestartEnable: VkBool32(VK_FALSE))
      viewport = VkViewport(x: 0, y: 0,
        width: ctx.swapChainExtent.width.float32,
        height: ctx.swapChainExtent.height.float32,
        minDepth: 0, maxDepth: 1)
      scissor = VkRect2D(
        offset: VkOffset2D(x: 0, y: 0),
        extent: ctx.swapChainExtent)
      viewportState = VkPipelineViewportStateCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
        viewportCount: 1, pViewports: viewport.addr,
        scissorCount: 1, pScissors: scissor.addr)
      rasterizer = VkPipelineRasterizationStateCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
        depthClampEnable: VkBool32(VK_FALSE),
        rasterizerDiscardEnable: VkBool32(VK_FALSE),
        polygonMode: VK_POLYGON_MODE_FILL,
        lineWidth: 1.0,
        cullMode: VkCullModeFlags(VK_CULL_MODE_NONE),
        frontFace: VK_FRONT_FACE_CLOCKWISE,
        depthBiasEnable: VkBool32(VK_FALSE))
      multisampling = VkPipelineMultisampleStateCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
        sampleShadingEnable: VkBool32(VK_FALSE),
        rasterizationSamples: VK_SAMPLE_COUNT_1_BIT)
      colorBlendAttachment = VkPipelineColorBlendAttachmentState(
        colorWriteMask: VkColorComponentFlags(0x0000000F),
        blendEnable: VkBool32(VK_TRUE),
        srcColorBlendFactor: VK_BLEND_FACTOR_ONE,
        dstColorBlendFactor: VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        colorBlendOp: VK_BLEND_OP_ADD,
        srcAlphaBlendFactor: VK_BLEND_FACTOR_ONE,
        dstAlphaBlendFactor: VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
        alphaBlendOp: VK_BLEND_OP_ADD)
      colorBlending = VkPipelineColorBlendStateCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
        logicOpEnable: VkBool32(VK_FALSE),
        logicOp: VK_LOGIC_OP_COPY,
        attachmentCount: 1,
        pAttachments: colorBlendAttachment.addr,
        blendConstants: [0.0'f32, 0.0'f32, 0.0'f32, 0.0'f32])

      pushConstantRange = VkPushConstantRange(
        stageFlags: VkShaderStageFlags(VK_SHADER_STAGE_VERTEX_BIT),
        offset: 0,
        size: uint32(ShaderUniformFloatCount * sizeof(float32)))
      pipelineLayoutInfo = VkPipelineLayoutCreateInfo(
        sType: VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
        setLayoutCount: 1,
        pSetLayouts: renderer.descriptorSetLayout.addr,
        pushConstantRangeCount: 1,
        pPushConstantRanges: pushConstantRange.addr)

    checkVk(vkCreatePipelineLayout(
      ctx.device, pipelineLayoutInfo.addr, nil,
      renderer.pipelineLayout.addr),
      "Creating pipeline layout")

    var pipelineInfo = VkGraphicsPipelineCreateInfo(
      sType: VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
      stageCount: uint32(shaderStages.len),
      pStages: shaderStages[0].addr,
      pVertexInputState: vertexInputInfo.addr,
      pInputAssemblyState: inputAssembly.addr,
      pViewportState: viewportState.addr,
      pRasterizationState: rasterizer.addr,
      pMultisampleState: multisampling.addr,
      pDepthStencilState: nil,
      pColorBlendState: colorBlending.addr,
      pDynamicState: nil,
      layout: renderer.pipelineLayout,
      renderPass: renderer.renderPass,
      subpass: 0
    )
    checkVk(vkCreateGraphicsPipelines(
      ctx.device, VkPipelineCache(0), 1, pipelineInfo.addr, nil,
      renderer.pipeline.addr),
      "Creating graphics pipeline")
  finally:
    vkDestroyShaderModule(ctx.device, vertModule, nil)
    vkDestroyShaderModule(ctx.device, fragModule, nil)

proc createFramebuffers(ctx: VulkanContext, renderer: var VkRenderer) =
  renderer.framebuffers.setLen(renderer.imageViews.len)
  for i, imageView in renderer.imageViews:
    var attachments = [imageView]
    var framebufferInfo = VkFramebufferCreateInfo(
      sType: VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
      renderPass: renderer.renderPass,
      attachmentCount: 1, pAttachments: attachments[0].addr,
      width: ctx.swapChainExtent.width,
      height: ctx.swapChainExtent.height,
      layers: 1
    )
    checkVk(vkCreateFramebuffer(
      ctx.device, framebufferInfo.addr, nil,
      renderer.framebuffers[i].addr),
      "Creating framebuffer")

proc createVertexBuffer(
  ctx: VulkanContext, renderer: var VkRenderer, maxVertexCount: int
) =
  if renderer.vertexBuffer.int64 != 0:
    if renderer.vertexBufferPtr != nil:
      vkUnmapMemory(ctx.device, renderer.vertexBufferMemory)
      renderer.vertexBufferPtr = nil
    vkDestroyBuffer(ctx.device, renderer.vertexBuffer, nil)
    vkFreeMemory(ctx.device, renderer.vertexBufferMemory, nil)
    renderer.vertexBuffer = VkBuffer(0)
    renderer.vertexBufferMemory = VkDeviceMemory(0)

  let bufferSize = VkDeviceSize(maxVertexCount * sizeof(DrawerVertex))
  createBuffer(ctx, bufferSize,
    VK_BUFFER_USAGE_VERTEX_BUFFER_BIT.uint32,
    VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT.uint32 or
      VK_MEMORY_PROPERTY_HOST_COHERENT_BIT.uint32,
    renderer.vertexBuffer, renderer.vertexBufferMemory)
  checkVk(vkMapMemory(ctx.device, renderer.vertexBufferMemory,
    VkDeviceSize(0), bufferSize, VkMemoryMapFlags(0),
    renderer.vertexBufferPtr.addr),
    "Mapping vertex buffer")
  renderer.maxVertexCount = maxVertexCount

proc allocateCommandBuffers(
  ctx: VulkanContext, renderer: var VkRenderer
) =
  renderer.commandBuffers.setLen(ctx.swapChainImages.len)
  var allocInfo = VkCommandBufferAllocateInfo(
    sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    commandPool: ctx.commandPool,
    level: VK_COMMAND_BUFFER_LEVEL_PRIMARY,
    commandBufferCount: uint32(renderer.commandBuffers.len)
  )
  checkVk(vkAllocateCommandBuffers(
    ctx.device, allocInfo.addr, renderer.commandBuffers[0].addr),
    "Allocating command buffers")

proc destroySwapChainResources(
  ctx: VulkanContext, renderer: var VkRenderer
) =
  if renderer.commandBuffers.len > 0:
    vkFreeCommandBuffers(ctx.device, ctx.commandPool,
      uint32(renderer.commandBuffers.len),
      renderer.commandBuffers[0].addr)
    renderer.commandBuffers.setLen(0)
  for fb in renderer.framebuffers:
    vkDestroyFramebuffer(ctx.device, fb, nil)
  renderer.framebuffers.setLen(0)
  for iv in renderer.imageViews:
    vkDestroyImageView(ctx.device, iv, nil)
  renderer.imageViews.setLen(0)
  if renderer.pipeline.int64 != 0:
    vkDestroyPipeline(ctx.device, renderer.pipeline, nil)
    renderer.pipeline = VkPipeline(0)
  if renderer.pipelineLayout.int64 != 0:
    vkDestroyPipelineLayout(ctx.device, renderer.pipelineLayout, nil)
    renderer.pipelineLayout = VkPipelineLayout(0)
  if renderer.renderPass.int64 != 0:
    vkDestroyRenderPass(ctx.device, renderer.renderPass, nil)
    renderer.renderPass = VkRenderPass(0)

proc recreateSwapChainResources(
  state: Drawer, width, height: int
) =
  discard vkDeviceWaitIdle(state.ctx.device)
  destroySwapChainResources(state.ctx, state.renderer)
  recreateSwapChain(state.ctx, width, height)
  createSwapChainImageViews(state.ctx, state.renderer)
  createRenderPass(state.ctx, state.renderer)
  createGraphicsPipeline(state.ctx, state.renderer)
  createFramebuffers(state.ctx, state.renderer)
  allocateCommandBuffers(state.ctx, state.renderer)

proc initRenderer(state: Drawer, image: Image, size: IVec2) =
  createDescriptorResources(state.ctx, state.renderer)
  state.uploadAtlas(image)
  createSwapChainImageViews(state.ctx, state.renderer)
  createRenderPass(state.ctx, state.renderer)
  createGraphicsPipeline(state.ctx, state.renderer)
  createFramebuffers(state.ctx, state.renderer)
  createVertexBuffer(state.ctx, state.renderer, InitialVertexCapacity)
  allocateCommandBuffers(state.ctx, state.renderer)

proc ensureVertexCapacity(state: Drawer, vertexCount: int) =
  if vertexCount <= state.renderer.maxVertexCount:
    return
  discard vkDeviceWaitIdle(state.ctx.device)
  var newCapacity = max(InitialVertexCapacity, state.renderer.maxVertexCount)
  while newCapacity < vertexCount:
    newCapacity *= 2
  createVertexBuffer(state.ctx, state.renderer, newCapacity)

proc newDrawer*(window: Window, image: Image): Drawer =
  let
    safeSize = clampViewport(window.size)
    hwnd = window.getHWND()
  result = Drawer(
    window: window,
    clearColor: [0.0'f32, 0.0'f32, 0.0'f32, 1.0'f32],
    currentLayer: 0,
    layerStack: @[],
    viewportSize: safeSize,
  )
  result.layers[0] = @[]
  result.layers[1] = @[]
  result.ctx.initDevice(hwnd, safeSize.x.int, safeSize.y.int, window.vsync)
  result.initRenderer(image, safeSize)

proc beginFrame*(drawer: Drawer, window: Window, size: IVec2) =
  let safeSize = clampViewport(size)
  drawer.window = window
  if drawer.viewportSize != safeSize:
    drawer.pendingResize = true
    drawer.viewportSize = safeSize

proc clearScreen*(drawer: Drawer, color: ColorRGBX) =
  let c = color.color
  drawer.clearColor = [c.r, c.g, c.b, c.a]

proc endFrame*(
  drawer: Drawer,
  image: Image,
  size: Vec2,
  quads: pointer,
  quadCount: int
) =
  discard size
  discard image
  let safeSize = drawer.viewportSize

  if drawer.pendingResize:
    drawer.pendingResize = false
    drawer.recreateSwapChainResources(safeSize.x.int, safeSize.y.int)

  drawer.ensureVertexCapacity(quadCount)
  let frame = drawer.ctx.currentFrame
  let fence = drawer.ctx.inFlightFences[frame]
  discard vkWaitForFences(
    drawer.ctx.device, 1, unsafeAddr fence, VkBool32(VK_TRUE), uint64.high)
  if quadCount > 0:
    # The mapped vertex buffer is shared across the swap-chain frames.
    let previousFence = drawer.ctx.inFlightFences[(frame + FRAME_COUNT - 1) mod FRAME_COUNT]
    discard vkWaitForFences(drawer.ctx.device, 1, unsafeAddr previousFence,
      VkBool32(VK_TRUE), uint64.high)
    copyMem(drawer.renderer.vertexBufferPtr, quads, quadCount * sizeof(DrawerVertex))

  var imageIndex: uint32
  let acquireResult = vkAcquireNextImageKHR(
    drawer.ctx.device, drawer.ctx.swapChain, uint64.high,
    drawer.ctx.imageAvailableSemaphores[frame],
    VkFence(0), imageIndex.addr)
  if requiresSwapChainRecreate(acquireResult):
    drawer.recreateSwapChainResources(safeSize.x.int, safeSize.y.int)
    return

  let commandBuffer = drawer.renderer.commandBuffers[imageIndex]
  discard vkResetCommandBuffer(commandBuffer, VkCommandBufferResetFlags(0))
  var beginInfo = VkCommandBufferBeginInfo(
    sType: VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO)
  checkVk(vkBeginCommandBuffer(commandBuffer, beginInfo.addr),
    "Beginning command buffer")

  var clearValue = VkClearValue(
    color: VkClearColorValue(float32: drawer.clearColor))
  var renderPassInfo = VkRenderPassBeginInfo(
    sType: VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
    renderPass: drawer.renderer.renderPass,
    framebuffer: drawer.renderer.framebuffers[imageIndex],
    renderArea: VkRect2D(
      offset: VkOffset2D(x: 0, y: 0),
      extent: drawer.ctx.swapChainExtent),
    clearValueCount: 1, pClearValues: clearValue.addr
  )

  var vertexBuffers = [drawer.renderer.vertexBuffer]
  var offsets = [VkDeviceSize(0)]
  vkCmdBeginRenderPass(
    commandBuffer, renderPassInfo.addr, VK_SUBPASS_CONTENTS_INLINE)
  vkCmdBindPipeline(
    commandBuffer, VK_PIPELINE_BIND_POINT_GRAPHICS,
    drawer.renderer.pipeline)
  vkCmdBindVertexBuffers(
    commandBuffer, 0, 1, vertexBuffers[0].addr, offsets[0].addr)
  let vertices = cast[ptr UncheckedArray[DrawerVertex]](quads)
  var first = 0
  while first < quadCount:
    let id = vertices[first].texture
    var last = first + 1
    while last < quadCount and vertices[last].texture == id:
      inc last
    let target = if id == 0: drawer.renderer.atlas
      else: drawer.renderer.textures.getOrDefault(id)
    if target.ready:
      var
        descriptorSet = target.descriptorSet
        uniforms = [safeSize.x.float32, safeSize.y.float32,
          target.size.x.float32, target.size.y.float32]
      vkCmdBindDescriptorSets(commandBuffer, VK_PIPELINE_BIND_POINT_GRAPHICS,
        drawer.renderer.pipelineLayout, 0, 1, descriptorSet.addr, 0, nil)
      vkCmdPushConstants(commandBuffer, drawer.renderer.pipelineLayout,
        VkShaderStageFlags(VK_SHADER_STAGE_VERTEX_BIT),
        0, uint32(ShaderUniformFloatCount * sizeof(float32)), uniforms.addr)
      vkCmdDraw(commandBuffer, uint32(last - first), 1, uint32(first), 0)
    first = last
  vkCmdEndRenderPass(commandBuffer)
  checkVk(vkEndCommandBuffer(commandBuffer), "Ending command buffer")

  var
    waitSemaphores = [drawer.ctx.imageAvailableSemaphores[frame]]
    waitStages: array[1, VkPipelineStageFlags] = [
      VkPipelineStageFlags(
        VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT)]
    signalSemaphores = [drawer.ctx.renderFinishedSemaphores[frame]]
    submitInfo = VkSubmitInfo(
      sType: VK_STRUCTURE_TYPE_SUBMIT_INFO,
      waitSemaphoreCount: 1,
      pWaitSemaphores: waitSemaphores[0].addr,
      pWaitDstStageMask: waitStages[0].addr,
      commandBufferCount: 1,
      pCommandBuffers: unsafeAddr commandBuffer,
      signalSemaphoreCount: 1,
      pSignalSemaphores: signalSemaphores[0].addr)
  discard vkResetFences(drawer.ctx.device, 1, unsafeAddr fence)
  checkVk(vkQueueSubmit(
    drawer.ctx.graphicsQueue, 1, submitInfo.addr, fence),
    "Submitting draw command buffer")

  var
    swapChains = [drawer.ctx.swapChain]
    presentInfo = VkPresentInfoKHR(
      sType: VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
      waitSemaphoreCount: 1,
      pWaitSemaphores: signalSemaphores[0].addr,
      swapchainCount: 1,
      pSwapchains: swapChains[0].addr,
      pImageIndices: imageIndex.addr)
  let presentResult = vkQueuePresentKHR(
    drawer.ctx.presentQueue, presentInfo.addr)
  if requiresSwapChainRecreate(presentResult):
    drawer.recreateSwapChainResources(safeSize.x.int, safeSize.y.int)
  drawer.ctx.currentFrame =
    (drawer.ctx.currentFrame + 1) mod FRAME_COUNT
