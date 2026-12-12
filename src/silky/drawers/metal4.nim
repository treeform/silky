when not (defined(macosx) or defined(ios)):
  {.error: "The Silky Metal backend requires macOS or iOS.".}

import
  std/tables,
  pixie, shady, vmath, windy, pkg/metal4,
  ../common, shader

const
  InitialVertexCapacity = 4096
  VertexBufferIndex = 1
  VertexShaderSource = toMSL(silkyVert, shaderVertex)
  FragmentShaderSource = toMSL(silkyFrag, shaderFragment)

type
  DrawerVertex* {.packed.} = object
    ## Raw quad layout consumed by the Metal drawer.
    pos*: Vec2
    uv*: Vec2
    color*: ColorRGBX
    clipPos*: Vec2
    clipSize*: Vec2
    maskUv*: Vec2
    texture*: uint32

  DrawerTexture = object
    ## A logical image handle owns a native texture and its pixel dimensions.
    texture: MTLTexture
    size: IVec2
    nearest: bool

  TextureUpload = object
    buffer: MTLBuffer
    texture: MTLTexture
    region: MTLRegion
    bytesPerRow: uint

  ShaderUniforms = object
    ## Matches the Shady vertex shader's constant buffer layout.
    viewportSize: Vec2
    atlasSize: Vec2

  Drawer* = ref object
    ## Metal 4-backed drawer state.
    ctx: MetalContext
    pipelineState: MTLRenderPipelineState
    texture: MTLTexture
    samplers: array[bool, MTLSamplerState]
    atlasNearestSampler: MTLSamplerState
    atlasNearestMagnification: bool
    vertexBuffer: MTLBuffer
    vertexBufferPtr: pointer
    maxVertexCount: int
    viewportSize: IVec2
    atlasSize: IVec2
    atlasMipmapsDirty: bool
    uploads: seq[TextureUpload]
    textureLimit: int
    textures: Table[uint32, DrawerTexture]
    nextTexture: uint32
    clearColor: MTLClearColor
    pixelFormat: MTLPixelFormat = MTLPixelFormatBGRA8Unorm
    external: bool
    commandBuffer: MTLCommandBuffer
    target: MTLTexture
    when defined(silkyMetalTesting):
      ownsTestDevice: bool
      vertexBufferAllocations, externalRenderPasses: int
    layers*: array[2, seq[DrawerVertex]]
    currentLayer*: int
    layerStack*: seq[int]

static:
  doAssert sizeof(DrawerVertex) == 48
  doAssert sizeof(ShaderUniforms) == 16
  doAssert offsetOf(ShaderUniforms, viewportSize) == 0
  doAssert offsetOf(ShaderUniforms, atlasSize) == 8

objc:
  proc supportsFamily(self: MTLDevice, x: int): bool
  proc device(self: MTLCommandBuffer): MTLDevice
  proc device(self: MTLTexture): MTLDevice
  proc pixelFormat(self: MTLTexture): MTLPixelFormat
  proc sampleCount(self: MTLTexture): uint
  proc retainedReferences(self: MTLCommandBuffer): bool
  proc copyFromBuffer(self: MTLBlitCommandEncoder, x: MTLBuffer,
    sourceOffset, sourceBytesPerRow, sourceBytesPerImage: uint,
    sourceSize: MTLSize, toTexture: MTLTexture,
    destinationSlice, destinationLevel: uint, destinationOrigin: MTLOrigin)

proc textureSizeLimit(device: MTLDevice): int =
  ## Reads Metal's family-specific 2D texture limit, including Simulator.
  # https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf
  # Simulator exposes Apple2 even when its host supports newer families.
  if device.supportsFamily(1010): # MTLGPUFamilyApple10.
    32768
  elif device.supportsFamily(1003) or # MTLGPUFamilyApple3.
      device.supportsFamily(2001) or # MTLGPUFamilyMac1.
      device.supportsFamily(2002): # MTLGPUFamilyMac2.
    16384
  else:
    8192

proc maxTextureSize*(drawer: Drawer): int =
  ## Returns the active GPU's maximum 2D texture width and height.
  drawer.textureLimit

proc clampViewport(size: IVec2): IVec2 =
  ## Clamps the viewport to valid drawable dimensions.
  ivec2(max(1'i32, size.x), max(1'i32, size.y))

proc close*(drawer: Drawer) =
  ## Releases drawer-owned resources after pending GPU work completes.
  if drawer.isNil:
    return
  drawer.commandBuffer.release()
  drawer.commandBuffer = 0.MTLCommandBuffer
  drawer.target.release()
  drawer.target = 0.MTLTexture
  for upload in drawer.uploads:
    upload.buffer.release()
    upload.texture.release()
  drawer.uploads.setLen(0)
  for texture in drawer.textures.values:
    texture.texture.release()
  drawer.textures.clear()
  drawer.texture.release()
  drawer.texture = 0.MTLTexture
  for sampler in drawer.samplers.mitems:
    sampler.release()
    sampler = 0.MTLSamplerState
  drawer.atlasNearestSampler.release()
  drawer.atlasNearestSampler = 0.MTLSamplerState
  drawer.pipelineState.release()
  drawer.pipelineState = 0.MTLRenderPipelineState
  drawer.vertexBuffer.release()
  drawer.vertexBuffer = 0.MTLBuffer
  drawer.vertexBufferPtr = nil
  drawer.maxVertexCount = 0
  when defined(silkyMetalTesting):
    if drawer.ownsTestDevice:
      drawer.ctx.device.release()
      drawer.ownsTestDevice = false
  drawer.ctx.destroy()

proc newTexture(
  state: Drawer,
  width, height: int,
  mipmapped = false
): MTLTexture =
  ## Allocates a shader-readable texture using the supported 2D size limit.
  if width <= 0 or height <= 0:
    raise newException(SilkyError, "Image texture dimensions must be positive.")
  if width > state.textureLimit or height > state.textureLimit:
    raise newException(SilkyError,
      "Image texture " & $width & "x" & $height &
      " exceeds this Metal device's " & $state.textureLimit &
      " pixel size limit.")
  let descriptor = MTLTextureDescriptor.texture2DDescriptorWithPixelFormat(
    MTLPixelFormatRGBA8Unorm,
    width.uint,
    height.uint,
    mipmapped
  )
  descriptor.setUsage(MTLTextureUsageShaderRead)
  result = state.ctx.device.newTextureWithDescriptor(descriptor)
  if result.isNil:
    raise newException(SilkyError, "Could not allocate a Metal image texture.")

proc uploadRegion(
  drawer: Drawer,
  texture: MTLTexture,
  image: Image,
  x, y, width, height: int
) =
  ## Stages external texture writes in queue order without CPU/GPU waits.
  if drawer.external:
    let
      rowBytes = width * sizeof(ColorRGBX)
      alignedRowBytes = (rowBytes + 255) and not 255
      buffer = drawer.ctx.device.newBufferWithLength(
        (alignedRowBytes * height).uint,
        0
      )
    checkNil(buffer, "Could not stage an external Metal texture upload")
    let pixels = cast[ptr UncheckedArray[uint8]](buffer.contents())
    if pixels.isNil:
      buffer.release()
      raise newException(SilkyError, "Could not map a Metal texture upload")
    for row in 0 ..< height:
      copyMem(
        pixels[row * alignedRowBytes].addr,
        unsafeAddr image.data[(y + row) * image.width + x],
        rowBytes
      )
    texture.retain()
    drawer.uploads.add(TextureUpload(
      buffer: buffer,
      texture: texture,
      region: MTLRegion(
        origin: MTLOrigin(x: x.uint, y: y.uint, z: 0),
        size: MTLSize(width: width.uint, height: height.uint, depth: 1)
      ),
      bytesPerRow: alignedRowBytes.uint
    ))
    return
  texture.replaceRegion(
    MTLRegion(
      origin: MTLOrigin(x: x.uint, y: y.uint, z: 0),
      size: MTLSize(width: width.uint, height: height.uint, depth: 1)
    ),
    0,
    unsafeAddr image.data[y * image.width + x],
    (image.width * sizeof(ColorRGBX)).uint
  )

proc createVertexBuffer(state: Drawer, maxVertexCount: int) =
  ## Creates or replaces the persistently mapped vertex buffer.
  let buffer = state.ctx.device.newBufferWithLength(
    (maxVertexCount * sizeof(DrawerVertex)).uint,
    0
  )
  checkNil(buffer, "Could not create a Metal vertex buffer")
  let bufferPtr = buffer.contents()
  checkNil(bufferPtr, "Could not map the Metal vertex buffer")
  state.vertexBuffer.release()
  state.vertexBuffer = buffer
  state.vertexBufferPtr = bufferPtr
  state.maxVertexCount = maxVertexCount
  when defined(silkyMetalTesting):
    inc state.vertexBufferAllocations

proc uploadTexture(state: Drawer, image: Image) =
  ## Uploads the atlas image into one Metal texture.
  if image.isNil:
    raise newException(SilkyError, "Cannot upload an empty atlas image.")
  if state.texture.isNil or
    state.atlasSize != ivec2(image.width.int32, image.height.int32):
      let texture = state.newTexture(image.width, image.height, mipmapped = true)
      state.texture.release()
      state.texture = texture
  state.uploadRegion(state.texture, image, 0, 0, image.width, image.height)
  state.atlasSize = ivec2(image.width.int32, image.height.int32)
  state.atlasMipmapsDirty = state.texture.mipmapLevelCount() > 1

proc allocateTexture*(drawer: Drawer, width, height: int, nearest = false): uint32 =
  ## Allocates a separate image texture, reserving handle zero for the atlas.
  if drawer.nextTexture == high(uint32):
    raise newException(SilkyError, "Image texture handles are exhausted.")
  let texture = drawer.newTexture(width, height)
  inc drawer.nextTexture
  result = drawer.nextTexture
  drawer.textures[result] = DrawerTexture(
    texture: texture,
    size: ivec2(width.int32, height.int32),
    nearest: nearest
  )

proc uploadTextureRows*(
  drawer: Drawer,
  texture: uint32,
  image: Image,
  firstRow, rowCount: int
) =
  ## Uploads a bounded set of full-width rows into a separate image texture.
  if texture notin drawer.textures or image.isNil:
    raise newException(SilkyError, "Cannot upload an unknown image texture.")
  let target = drawer.textures[texture]
  if target.size != ivec2(image.width.int32, image.height.int32) or
    firstRow < 0 or rowCount < 0 or firstRow > image.height or
    rowCount > image.height - firstRow:
      raise newException(SilkyError, "Image texture upload bounds are invalid.")
  if rowCount == 0:
    return
  drawer.uploadRegion(target.texture, image, 0, firstRow, image.width, rowCount)

proc deleteTexture*(drawer: Drawer, texture: uint32) =
  ## Releases an independent image texture; deleting a missing handle is safe.
  if texture notin drawer.textures:
    return
  drawer.textures[texture].texture.release()
  drawer.textures.del(texture)

proc uploadAtlasRegion*(
  drawer: Drawer,
  image: Image,
  x, y, width, height: int
) =
  ## Refreshes changed atlas pixels, replacing the texture after atlas growth.
  if width <= 0 or height <= 0:
    return
  if image.isNil:
    raise newException(SilkyError, "Cannot upload an empty atlas image.")
  if drawer.atlasSize != ivec2(image.width.int32, image.height.int32):
    drawer.uploadTexture(image)
    return
  let
    left = clamp(x, 0, image.width)
    top = clamp(y, 0, image.height)
    right = clamp(x.int64 + width.int64, 0'i64, image.width.int64).int
    bottom = clamp(y.int64 + height.int64, 0'i64, image.height.int64).int
  if right <= left or bottom <= top:
    return
  drawer.uploadRegion(
    drawer.texture,
    image,
    left,
    top,
    right - left,
    bottom - top
  )
  drawer.atlasMipmapsDirty = drawer.texture.mipmapLevelCount() > 1

proc initRenderer(state: Drawer, image: Image, size: IVec2) =
  ## Creates the Metal pipeline, atlas texture, and dynamic buffers.
  state.textureLimit = state.ctx.device.textureSizeLimit()
  var error: NSError
  let vertexLibrary = state.ctx.device.newLibraryWithSource(
    @VertexShaderSource,
    0.ID,
    error.addr
  )
  checkNSError(error, "Could not compile the Shady Metal vertex shader")
  checkNil(vertexLibrary, "Metal vertex library was nil")
  defer: vertexLibrary.release()

  error = 0.NSError
  let fragmentLibrary = state.ctx.device.newLibraryWithSource(
    @FragmentShaderSource,
    0.ID,
    error.addr
  )
  checkNSError(error, "Could not compile the Shady Metal fragment shader")
  checkNil(fragmentLibrary, "Metal fragment library was nil")
  defer: fragmentLibrary.release()

  let
    vertexFunction = vertexLibrary.newFunctionWithName(@"vertexMain")
    fragmentFunction = fragmentLibrary.newFunctionWithName(@"fragmentMain")
  checkNil(vertexFunction, "Could not load Shady's Metal vertex entry point")
  checkNil(fragmentFunction, "Could not load Shady's Metal fragment entry point")
  defer: vertexFunction.release()
  defer: fragmentFunction.release()

  let vertexDescriptor = MTLVertexDescriptor.alloc().init()
  checkNil(vertexDescriptor, "Could not create a Metal vertex descriptor")
  defer: vertexDescriptor.release()
  const Offsets = [
    offsetOf(DrawerVertex, pos),
    offsetOf(DrawerVertex, uv),
    offsetOf(DrawerVertex, color),
    offsetOf(DrawerVertex, clipPos),
    offsetOf(DrawerVertex, clipSize),
    offsetOf(DrawerVertex, maskUv)
  ]
  for i, offset in Offsets:
    let attribute = vertexDescriptor.attributes().objectAtIndexedSubscript(
      i.uint
    )
    attribute.setFormat(
      if i == 2: MTLVertexFormatUChar4Normalized else: MTLVertexFormatFloat2
    )
    attribute.setOffset(offset.uint)
    attribute.setBufferIndex(VertexBufferIndex)
  vertexDescriptor.layouts().objectAtIndexedSubscript(
    VertexBufferIndex
  ).setStride(sizeof(DrawerVertex).uint)

  let pipelineDescriptor = MTLRenderPipelineDescriptor.alloc().init()
  checkNil(pipelineDescriptor, "Could not create a pipeline descriptor")
  defer: pipelineDescriptor.release()
  pipelineDescriptor.setVertexDescriptor(vertexDescriptor)
  let colorAttachment =
    pipelineDescriptor.colorAttachments().objectAtIndexedSubscript(0)
  pipelineDescriptor.setVertexFunction(vertexFunction)
  pipelineDescriptor.setFragmentFunction(fragmentFunction)
  colorAttachment.setPixelFormat(state.pixelFormat)
  colorAttachment.setBlendingEnabled(true)
  colorAttachment.setSourceRGBBlendFactor(MTLBlendFactorOne)
  colorAttachment.setDestinationRGBBlendFactor(
    MTLBlendFactorOneMinusSourceAlpha
  )
  colorAttachment.setRgbBlendOperation(MTLBlendOperationAdd)
  colorAttachment.setSourceAlphaBlendFactor(MTLBlendFactorOne)
  colorAttachment.setDestinationAlphaBlendFactor(
    MTLBlendFactorOneMinusSourceAlpha
  )
  colorAttachment.setAlphaBlendOperation(MTLBlendOperationAdd)

  error = 0.NSError
  state.pipelineState = state.ctx.device.newRenderPipelineStateWithDescriptor(
    pipelineDescriptor,
    error.addr
  )
  checkNSError(error, "Could not create the Metal pipeline")
  checkNil(state.pipelineState, "Metal pipeline state was nil")

  let samplerDescriptor = MTLSamplerDescriptor.alloc().init()
  checkNil(samplerDescriptor, "Could not create a sampler descriptor")
  defer: samplerDescriptor.release()
  samplerDescriptor.setMipFilter(MTLSamplerMipFilterNotMipmapped)
  samplerDescriptor.setSAddressMode(MTLSamplerAddressModeClampToEdge)
  samplerDescriptor.setTAddressMode(MTLSamplerAddressModeClampToEdge)
  for nearest in [false, true]:
    let filter = if nearest: MTLSamplerMinMagFilterNearest
      else: MTLSamplerMinMagFilterLinear
    samplerDescriptor.setMinFilter(filter)
    samplerDescriptor.setMagFilter(filter)
    state.samplers[nearest] = state.ctx.device.newSamplerStateWithDescriptor(
      samplerDescriptor
    )
    checkNil(state.samplers[nearest], "Could not create a sampler state")

  samplerDescriptor.setMinFilter(MTLSamplerMinMagFilterLinear)
  samplerDescriptor.setMagFilter(MTLSamplerMinMagFilterNearest)
  state.atlasNearestSampler = state.ctx.device.newSamplerStateWithDescriptor(
    samplerDescriptor
  )
  checkNil(state.atlasNearestSampler, "Could not create the atlas sampler state")

  state.viewportSize = clampViewport(size)
  state.createVertexBuffer(InitialVertexCapacity)
  state.uploadTexture(image)

proc setAtlasMagnification*(drawer: Drawer, nearest: bool) =
  ## Selects crisp atlas enlargement while keeping linear minification.
  ## Independent image textures retain their own sampling policy.
  drawer.atlasNearestMagnification = nearest

proc uploadAtlas*(drawer: Drawer, image: Image) =
  ## Replaces the atlas texture after runtime glyph or image additions.
  drawer.uploadTexture(image)

proc atlasTexture*(drawer: Drawer): MTLTexture =
  ## Borrows the current atlas texture; uploads may replace this handle.
  drawer.texture

proc needsAtlasPreparation*(drawer: Drawer): bool =
  ## Reports pending texture uploads or mipmaps that need an encoder break.
  drawer.uploads.len > 0 or drawer.atlasMipmapsDirty

proc prepareAtlas*(drawer: Drawer, commandBuffer: MTLCommandBuffer) =
  ## Encodes texture uploads and mipmaps before application shaders sample them.
  ## End active encoding and submit buffers in order on the same command queue.
  ## The normal endFrame and endUi paths perform this preparation themselves.
  if commandBuffer.isNil or
    cast[int](commandBuffer.device()) != cast[int](drawer.ctx.device):
      raise newException(SilkyError,
        "Atlas preparation needs a command buffer from the drawer's device.")
  if commandBuffer.status() >= MTLCommandBufferStatusCommitted or
    not commandBuffer.retainedReferences():
      raise newException(SilkyError,
        "Atlas commands must be uncommitted and retain resources.")
  if not drawer.needsAtlasPreparation():
    return
  let encoder = commandBuffer.blitCommandEncoder()
  checkNil(encoder, "Could not create the atlas preparation encoder")
  for upload in drawer.uploads:
    encoder.copyFromBuffer(
      upload.buffer,
      0,
      upload.bytesPerRow,
      0,
      upload.region.size,
      upload.texture,
      0,
      0,
      upload.region.origin
    )
    upload.buffer.release()
    upload.texture.release()
  drawer.uploads.setLen(0)
  if drawer.atlasMipmapsDirty:
    encoder.generateMipmapsForTexture(drawer.texture)
  encoder.endEncoding()
  drawer.atlasMipmapsDirty = false

proc newDrawer*(window: Window, image: Image): Drawer =
  ## Creates a new Metal drawer and eagerly initializes its resources.
  let safeSize = clampViewport(window.size)
  result = Drawer(
    clearColor: MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0),
    currentLayer: 0,
    layerStack: @[],
    viewportSize: safeSize
  )
  result.layers[0] = @[]
  result.layers[1] = @[]
  try:
    result.ctx = newMetalContext(window)
    result.initRenderer(image, safeSize)
  except:
    result.close()
    raise

proc newDrawer*(
  device: MTLDevice,
  image: Image,
  size: IVec2,
  pixelFormat = MTLPixelFormatBGRA8Unorm
): Drawer =
  ## Creates an embeddable drawer borrowing an application's Metal device.
  ## Each frame needs setExternalFrame; the application submits GPU work.
  if device.isNil:
    raise newException(SilkyError, "An external Metal drawer needs a device.")
  result = Drawer(external: true, pixelFormat: pixelFormat)
  result.ctx.device = device
  try:
    result.initRenderer(image, size)
  except:
    result.close()
    raise

proc setExternalFrame*(
  drawer: Drawer,
  commandBuffer: MTLCommandBuffer,
  target: MTLTexture
) =
  ## Selects a single-sample color target for the next endFrame or endUi.
  ## End the application's encoder first. Silky loads the existing color and
  ## never presents or submits this resource-retaining command buffer.
  if not drawer.external:
    raise newException(SilkyError, "This Metal drawer owns its frame.")
  if commandBuffer.isNil or target.isNil:
    raise newException(SilkyError, "An external Metal frame needs a target.")
  if commandBuffer.status() >= MTLCommandBufferStatusCommitted or
    not commandBuffer.retainedReferences():
      raise newException(SilkyError,
        "External Metal commands must be uncommitted and retain resources.")
  if cast[int](commandBuffer.device()) != cast[int](drawer.ctx.device) or
    cast[int](target.device()) != cast[int](drawer.ctx.device):
      raise newException(SilkyError,
        "External Metal frame resources must use the drawer's device.")
  if target.pixelFormat() != drawer.pixelFormat or target.sampleCount() != 1:
    raise newException(SilkyError,
      "External Metal targets must match the drawer format with one sample.")
  commandBuffer.retain()
  target.retain()
  drawer.commandBuffer.release()
  drawer.target.release()
  drawer.commandBuffer = commandBuffer
  drawer.target = target
  drawer.viewportSize = ivec2(target.width().int32, target.height().int32)

proc beginFrame*(drawer: Drawer, window: Window, size: IVec2) =
  ## Prepares the Metal drawer for a new frame.
  drawer.ctx.window = window
  drawer.viewportSize = clampViewport(size)
  if not drawer.external:
    drawer.ctx.updateDrawableSize()

proc clearScreen*(drawer: Drawer, color: ColorRGBX) =
  ## Sets the Metal clear color used at frame submission.
  let c = color.color
  drawer.clearColor = MTLClearColor(
    red: c.r.float64,
    green: c.g.float64,
    blue: c.b.float64,
    alpha: c.a.float64
  )

proc ensureVertexCapacity(state: Drawer, vertexCount: int) =
  ## Grows the vertex buffer to fit the current batch.
  if vertexCount <= state.maxVertexCount:
    return
  var newCapacity = max(InitialVertexCapacity, state.maxVertexCount)
  while newCapacity < vertexCount:
    newCapacity *= 2
  state.createVertexBuffer(newCapacity)

proc encodeDraw(
  state: Drawer,
  encoder: MTLRenderCommandEncoder,
  width, height: float64,
  vertexCount: int
) =
  ## Encodes contiguous texture batches without reordering layers or clipping.
  encoder.setRenderPipelineState(state.pipelineState)
  encoder.setViewport(
    MTLViewport(
      originX: 0,
      originY: 0,
      width: width,
      height: height,
      znear: 0,
      zfar: 1
    )
  )
  encoder.setCullMode(MTLCullModeNone)
  encoder.setVertexBuffer(state.vertexBuffer, 0, VertexBufferIndex)
  let vertices = cast[ptr UncheckedArray[DrawerVertex]](state.vertexBufferPtr)
  var first = 0
  while first < vertexCount:
    let textureId = vertices[first].texture
    var last = first + 1
    while last < vertexCount and vertices[last].texture == textureId:
      inc last
    var target = DrawerTexture(texture: state.texture, size: state.atlasSize)
    if textureId != 0:
      if textureId notin state.textures:
        first = last
        continue
      target = state.textures[textureId]
    var uniforms = ShaderUniforms(
      viewportSize: state.viewportSize.vec2,
      atlasSize: target.size.vec2
    )
    encoder.setVertexBytes(uniforms.addr, sizeof(uniforms).uint, 0)
    let sampler =
      if textureId == 0 and state.atlasNearestMagnification:
        state.atlasNearestSampler
      else:
        state.samplers[target.nearest]
    encoder.setFragmentSamplerState(sampler, 0)
    encoder.setFragmentTexture(target.texture, 0)
    encoder.drawPrimitives(
      MTLPrimitiveTypeTriangle,
      first.uint,
      (last - first).uint
    )
    first = last

proc recordDraw(state: Drawer, vertexCount: int) =
  ## Records the Metal draw pass for the current frame.
  let drawable = state.ctx.currentDrawable()
  if drawable.isNil:
    return
  let commandBuffer = state.ctx.newCommandBuffer()
  state.prepareAtlas(commandBuffer)
  let
    renderPass = state.ctx.clearPass(drawable, state.clearColor)
    encoder = commandBuffer.renderCommandEncoderWithDescriptor(renderPass)
    size = state.ctx.layer.drawableSize()
  checkNil(encoder, "Could not create a Metal render encoder")
  state.encodeDraw(encoder, size.width, size.height, vertexCount)
  encoder.endEncoding()
  commandBuffer.presentDrawable(drawable)
  commandBuffer.commit()
  # Keep the shared vertex buffer available for the next CPU frame.
  commandBuffer.waitUntilCompleted()
  checkNSError(commandBuffer.error(), "Metal failed to render the Silky frame")

proc uploadVertices(
  drawer: Drawer,
  image: Image,
  vertices: pointer,
  vertexCount: int
) =
  ## Updates the atlas and shared vertex buffer before a render pass.
  if vertexCount < 0 or (vertexCount > 0 and vertices.isNil):
    raise newException(SilkyError, "Metal vertex data is invalid.")
  if drawer.atlasSize != ivec2(image.width.int32, image.height.int32):
    drawer.uploadTexture(image)
  drawer.ensureVertexCapacity(vertexCount)
  if vertexCount > 0:
    copyMem(
      drawer.vertexBufferPtr,
      vertices,
      vertexCount * sizeof(DrawerVertex)
    )

proc endFrame*(
  drawer: Drawer,
  image: Image,
  size: Vec2,
  quads: pointer,
  quadCount: int
) =
  ## Flushes the queued quads through Metal 4.
  discard size
  if drawer.external:
    if drawer.commandBuffer.isNil:
      raise newException(SilkyError,
        "Call setExternalFrame before drawing with an external Metal drawer.")
    defer:
      drawer.commandBuffer.release()
      drawer.commandBuffer = 0.MTLCommandBuffer
      drawer.target.release()
      drawer.target = 0.MTLTexture
    if drawer.commandBuffer.status() >= MTLCommandBufferStatusCommitted:
      raise newException(SilkyError,
        "Submit external Metal commands after drawing the UI.")
    if quadCount == 0:
      drawer.uploadVertices(image, quads, quadCount)
      drawer.prepareAtlas(drawer.commandBuffer)
      return
    # A command buffer retains each pass's buffer until GPU work completes.
    # Later UI passes must not overwrite vertices already queued for drawing.
    drawer.createVertexBuffer(max(1, quadCount))
    drawer.uploadVertices(image, quads, quadCount)
    drawer.prepareAtlas(drawer.commandBuffer)
    let
      renderPass = MTLRenderPassDescriptor.renderPassDescriptor()
      attachment = renderPass.colorAttachments().objectAtIndexedSubscript(0)
    attachment.setTexture(drawer.target)
    attachment.setLoadAction(MTLLoadActionLoad)
    attachment.setStoreAction(MTLStoreActionStore)
    let encoder = drawer.commandBuffer.renderCommandEncoderWithDescriptor(
      renderPass
    )
    checkNil(encoder, "Could not create an external Metal render encoder")
    when defined(silkyMetalTesting):
      inc drawer.externalRenderPasses
    drawer.encodeDraw(
      encoder,
      drawer.target.width().float64,
      drawer.target.height().float64,
      quadCount
    )
    encoder.endEncoding()
    return
  drawer.uploadVertices(image, quads, quadCount)
  drawer.recordDraw(quadCount)

when defined(silkyMetalTesting):
  objc:
    proc setStorageMode(self: MTLTextureDescriptor, x: uint)
    proc getBytes(
      self: MTLTexture,
      x: pointer,
      bytesPerRow: uint,
      fromRegion: MTLRegion,
      mipmapLevel: uint
    )

  proc recordedWorkForTesting*(drawer: Drawer):
      tuple[vertexBufferAllocations, externalRenderPasses: int] =
    ## Reports allocations and external passes without altering GPU work.
    (drawer.vertexBufferAllocations, drawer.externalRenderPasses)

  proc newOffscreenDrawerForTesting*(image: Image, size: IVec2): Drawer =
    ## Creates the production drawer without a window for GPU pixel tests.
    result = Drawer(
      clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
    )
    try:
      result.ctx.device = MTLCreateSystemDefaultDevice()
      checkNil(result.ctx.device, "The pixel test requires a Metal device")
      result.ownsTestDevice = true
      result.ctx.commandQueue = result.ctx.device.newCommandQueue()
      checkNil(result.ctx.commandQueue, "Could not create the test queue")
      result.initRenderer(image, size)
    except:
      result.close()
      raise

  proc renderPixelsForTesting*(
    drawer: Drawer,
    image: Image,
    vertices: openArray[DrawerVertex]
  ): Image =
    ## Renders through the production batching code and reads its output pixels.
    let
      width = drawer.viewportSize.x.int
      height = drawer.viewportSize.y.int
      descriptor = MTLTextureDescriptor.texture2DDescriptorWithPixelFormat(
        MTLPixelFormatBGRA8Unorm,
        width.uint,
        height.uint,
        false
      )
    descriptor.setUsage(MTLTextureUsageRenderTarget)
    descriptor.setStorageMode(0) # Shared storage allows synchronized CPU reads.
    let target = drawer.ctx.device.newTextureWithDescriptor(descriptor)
    checkNil(target, "Could not create the pixel test render target")
    defer: target.release()
    drawer.uploadVertices(
      image,
      if vertices.len > 0: unsafeAddr vertices[0] else: nil,
      vertices.len
    )
    let commandBuffer = drawer.ctx.newCommandBuffer()
    drawer.prepareAtlas(commandBuffer)
    let
      renderPass = MTLRenderPassDescriptor.renderPassDescriptor()
      attachment = renderPass.colorAttachments().objectAtIndexedSubscript(0)
    attachment.setTexture(target)
    attachment.setLoadAction(MTLLoadActionClear)
    attachment.setStoreAction(MTLStoreActionStore)
    attachment.setClearColor(drawer.clearColor)
    let encoder = commandBuffer.renderCommandEncoderWithDescriptor(renderPass)
    checkNil(encoder, "Could not create the pixel test render encoder")
    drawer.encodeDraw(encoder, width.float64, height.float64, vertices.len)
    encoder.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    checkNSError(commandBuffer.error(), "Metal failed to render test pixels")
    result = newImage(width, height)
    target.getBytes(
      result.data[0].addr,
      (width * sizeof(ColorRGBX)).uint,
      MTLRegion(
        origin: MTLOrigin(x: 0, y: 0, z: 0),
        size: MTLSize(width: width.uint, height: height.uint, depth: 1)
      ),
      0
    )
    for pixel in result.data.mitems:
      swap(pixel.r, pixel.b)
