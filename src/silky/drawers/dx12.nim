when not defined(windows):
  {.error: "The Silky DirectX 12 backend requires Windows.".}

import
  std/tables,
  pixie, vmath, windy,
  pkg/dx12, pkg/dx12/context,
  ../common

when not defined(shadyBinaryShaders):
  import std/os, silky/drawers/shader
  from shady import compileHlslShader, toHLSL, shaderVertex, shaderFragment

const
  InitialVertexCapacity = 4096

when not defined(shadyBinaryShaders):
  const
    ShaderDir = currentSourcePath().parentDir / "shaders"
    VertexHlslPath = ShaderDir / "silky.vert.hlsl"
    PixelHlslPath = ShaderDir / "silky.frag.hlsl"
    VertexCsoPath = ShaderDir / "silky.vs.cso"
    PixelCsoPath = ShaderDir / "silky.ps.cso"

type
  DrawerVertex* {.packed.} = object
    ## Raw quad layout consumed by the DX12 drawer.
    pos*: Vec2
    uv*: Vec2
    color*: ColorRGBX
    clipPos*: Vec2
    clipSize*: Vec2
    maskUv*: Vec2
    texture*: uint32

  DrawerTexture = object
    resource: ID3D12Resource
    srvHeap: ID3D12DescriptorHeap
    srvHandle: D3D12_GPU_DESCRIPTOR_HANDLE
    size: IVec2
    nearest: bool

  Drawer* = ref object
    ## DirectX 12-backed drawer state.
    window: Window
    ctx: D3D12Context
    rootSignature: ID3D12RootSignature
    pipelineState: ID3D12PipelineState
    atlas: DrawerTexture
    textures: Table[uint32, DrawerTexture]
    nextTexture: uint32
    samplerHeap: ID3D12DescriptorHeap
    samplerHandles: array[bool, D3D12_GPU_DESCRIPTOR_HANDLE]
    vertexBuffer: ID3D12Resource
    vertexBufferView: D3D12_VERTEX_BUFFER_VIEW
    vertexBufferPtr: pointer
    maxVertexCount: int
    viewportSize: IVec2
    clearColor: array[4, float32]
    layers*: array[2, seq[DrawerVertex]]
    currentLayer*: int
    layerStack*: seq[int]

proc clampViewport(size: IVec2): IVec2 =
  ## Clamps the viewport to valid swap-chain dimensions.
  ivec2(max(1'i32, size.x), max(1'i32, size.y))

proc shaderBytecode(code: string): D3D12_SHADER_BYTECODE =
  D3D12_SHADER_BYTECODE(
    pShaderBytecode: unsafeAddr code[0],
    BytecodeLength: csize_t(code.len)
  )

proc createVertexBuffer(state: Drawer, maxVertexCount: int) =
  ## Creates or replaces the persistently mapped upload vertex buffer.
  if state.vertexBuffer != nil:
    state.vertexBuffer.unmap(0, nil)
    state.vertexBuffer.release()
    state.vertexBuffer = nil
    state.vertexBufferPtr = nil

  let vertexBufferSize = uint64(maxVertexCount * sizeof(DrawerVertex))

  var bufferDesc: D3D12_RESOURCE_DESC
  zeroMem(addr bufferDesc, sizeof(bufferDesc))
  bufferDesc.Dimension = D3D12_RESOURCE_DIMENSION_BUFFER
  bufferDesc.Alignment = 0
  bufferDesc.Width = vertexBufferSize
  bufferDesc.Height = 1
  bufferDesc.DepthOrArraySize = 1
  bufferDesc.MipLevels = 1
  bufferDesc.Format = DXGI_FORMAT_UNKNOWN
  bufferDesc.SampleDesc = DXGI_SAMPLE_DESC(Count: 1, Quality: 0)
  bufferDesc.Layout = D3D12_TEXTURE_LAYOUT_ROW_MAJOR
  bufferDesc.Flags = D3D12_RESOURCE_FLAG_NONE

  var uploadHeap: D3D12_HEAP_PROPERTIES
  zeroMem(addr uploadHeap, sizeof(uploadHeap))
  uploadHeap.typ = D3D12_HEAP_TYPE_UPLOAD
  uploadHeap.CPUPageProperty = 0
  uploadHeap.MemoryPoolPreference = 0
  uploadHeap.CreationNodeMask = 1
  uploadHeap.VisibleNodeMask = 1

  state.vertexBuffer = state.ctx.device.createCommittedResource(
    addr uploadHeap,
    D3D12_HEAP_FLAG_NONE,
    addr bufferDesc,
    D3D12_RESOURCE_STATE_GENERIC_READ,
    nil
  )
  state.vertexBuffer.map(0, nil, addr state.vertexBufferPtr)
  state.maxVertexCount = maxVertexCount
  state.vertexBufferView = D3D12_VERTEX_BUFFER_VIEW(
    BufferLocation: state.vertexBuffer.getGPUVirtualAddress(),
    SizeInBytes: uint32(vertexBufferSize),
    StrideInBytes: uint32(sizeof(DrawerVertex))
  )

proc textureDesc(width, height: int): D3D12_RESOURCE_DESC =
  D3D12_RESOURCE_DESC(
    Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
    Width: uint64(width),
    Height: uint32(height),
    DepthOrArraySize: 1,
    MipLevels: 1,
    Format: DXGI_FORMAT_R8G8B8A8_UNORM,
    SampleDesc: DXGI_SAMPLE_DESC(Count: 1),
    Layout: D3D12_TEXTURE_LAYOUT_UNKNOWN,
    Flags: D3D12_RESOURCE_FLAG_NONE
  )

proc newTexture(drawer: Drawer, width, height: int,
    nearest = false): DrawerTexture =
  if width <= 0 or height <= 0:
    raise newException(SilkyError, "Image texture dimensions must be positive.")
  if width > D3D12_REQ_TEXTURE2D_U_OR_V_DIMENSION.int or
      height > D3D12_REQ_TEXTURE2D_U_OR_V_DIMENSION.int:
    raise newException(SilkyError, "Image texture exceeds the GPU size limit.")
  var
    desc = textureDesc(width, height)
    heap = D3D12_HEAP_PROPERTIES(
      typ: D3D12_HEAP_TYPE_DEFAULT, CreationNodeMask: 1, VisibleNodeMask: 1
    )
  result.resource = drawer.ctx.device.createCommittedResource(
    addr heap, D3D12_HEAP_FLAG_NONE, addr desc,
    D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE, nil
  )
  var heapDesc = D3D12_DESCRIPTOR_HEAP_DESC(
    typ: D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV,
    NumDescriptors: 1,
    Flags: D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE
  )
  try:
    result.srvHeap = drawer.ctx.device.createDescriptorHeap(addr heapDesc)
  except:
    result.resource.release()
    raise
  let handle = result.srvHeap.getCPUDescriptorHandleForHeapStart()
  drawer.ctx.device.createShaderResourceView(result.resource, nil, handle)
  result.srvHandle = result.srvHeap.getGPUDescriptorHandleForHeapStart()
  result.size = ivec2(width.int32, height.int32)
  result.nearest = nearest

proc uploadRows(drawer: Drawer, target: DrawerTexture, image: Image,
    firstRow, rowCount: int) =
  ## Uses a staging buffer sized to the modified rows and submits without a present.
  var
    desc = textureDesc(image.width, rowCount)
    footprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT
    totalBytes: uint64
  drawer.ctx.device.getCopyableFootprints(addr desc, 0, 1, 0,
    addr footprint, nil, nil, addr totalBytes)
  var
    bufferDesc = D3D12_RESOURCE_DESC(
      Dimension: D3D12_RESOURCE_DIMENSION_BUFFER,
      Width: totalBytes, Height: 1, DepthOrArraySize: 1, MipLevels: 1,
      Format: DXGI_FORMAT_UNKNOWN,
      SampleDesc: DXGI_SAMPLE_DESC(Count: 1),
      Layout: D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
      Flags: D3D12_RESOURCE_FLAG_NONE
    )
    heap = D3D12_HEAP_PROPERTIES(
      typ: D3D12_HEAP_TYPE_UPLOAD, CreationNodeMask: 1, VisibleNodeMask: 1
    )
  let staging = drawer.ctx.device.createCommittedResource(
    addr heap, D3D12_HEAP_FLAG_NONE, addr bufferDesc,
    D3D12_RESOURCE_STATE_GENERIC_READ, nil
  )
  defer: staging.release()
  var mapped: pointer
  staging.map(0, nil, addr mapped)
  for row in 0 ..< rowCount:
    let
      offset = footprint.Offset + row.uint64 * footprint.Footprint.RowPitch.uint64
      dest = cast[pointer](cast[uint](mapped) + offset.uint)
    copyMem(dest, unsafeAddr image.data[(firstRow + row) * image.width],
      image.width * sizeof(ColorRGBX))
  staging.unmap(0, nil)

  drawer.ctx.commandAllocator.reset()
  drawer.ctx.commandList.reset(drawer.ctx.commandAllocator, nil)
  var barrier = D3D12_RESOURCE_BARRIER(
    typ: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
    Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
    data: D3D12_RESOURCE_BARRIER_union(Transition: D3D12_RESOURCE_TRANSITION_BARRIER(
      pResource: target.resource,
      Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
      StateBefore: D3D12_RESOURCE_STATE_PIXEL_SHADER_RESOURCE,
      StateAfter: D3D12_RESOURCE_STATE_COPY_DEST
    ))
  )
  drawer.ctx.commandList.resourceBarrier(1, addr barrier)
  var
    dest = D3D12_TEXTURE_COPY_LOCATION(
      pResource: target.resource,
      typ: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
      data: D3D12_TEXTURE_COPY_LOCATION_UNION(SubresourceIndex: 0)
    )
    src = D3D12_TEXTURE_COPY_LOCATION(
      pResource: staging,
      typ: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
      data: D3D12_TEXTURE_COPY_LOCATION_UNION(PlacedFootprint: footprint)
    )
  drawer.ctx.commandList.copyTextureRegion(addr dest, 0, firstRow.uint32, 0,
    addr src, nil)
  swap(barrier.data.Transition.StateBefore, barrier.data.Transition.StateAfter)
  drawer.ctx.commandList.resourceBarrier(1, addr barrier)
  drawer.ctx.commandList.close()
  var commands = cast[ID3D12CommandList](drawer.ctx.commandList)
  drawer.ctx.commandQueue.executeCommandLists(1, addr commands)
  drawer.ctx.waitForGpu()

proc allocateTexture*(drawer: Drawer, width, height: int, nearest = false): uint32 =
  if drawer.nextTexture == high(uint32):
    raise newException(SilkyError, "Image texture handles are exhausted.")
  let texture = drawer.newTexture(width, height, nearest)
  inc drawer.nextTexture
  result = drawer.nextTexture
  drawer.textures[result] = texture

proc uploadTextureRows*(drawer: Drawer, texture: uint32, image: Image,
    firstRow, rowCount: int) =
  if texture notin drawer.textures or image.isNil:
    raise newException(SilkyError, "Cannot upload an unknown image texture.")
  let target = drawer.textures[texture]
  if target.size != ivec2(image.width.int32, image.height.int32) or
      firstRow < 0 or rowCount < 0 or firstRow > image.height or
      rowCount > image.height - firstRow:
    raise newException(SilkyError, "Image texture upload bounds are invalid.")
  if rowCount > 0:
    drawer.uploadRows(target, image, firstRow, rowCount)

proc destroyTexture(target: DrawerTexture) =
  ## Releases the texture and the heap that holds its shader resource view.
  if target.resource != nil:
    target.srvHeap.release()
    target.resource.release()

proc deleteTexture*(drawer: Drawer, texture: uint32) =
  ## Releases an independent image texture if it is still registered.
  if texture in drawer.textures:
    destroyTexture(drawer.textures[texture])
    drawer.textures.del(texture)

proc uploadAtlas*(drawer: Drawer, image: Image) =
  ## Refreshes the atlas in place or replaces it when its dimensions change.
  if image.isNil or image.width <= 0 or image.height <= 0:
    raise newException(SilkyError, "Cannot upload an empty atlas image.")
  if drawer.atlas.size == ivec2(image.width.int32, image.height.int32):
    drawer.uploadRows(drawer.atlas, image, 0, image.height)
    return
  var replacement = drawer.newTexture(image.width, image.height)
  defer:
    destroyTexture(replacement)
  drawer.uploadRows(replacement, image, 0, image.height)
  swap(drawer.atlas, replacement)

proc createSamplers(drawer: Drawer) =
  var heapDesc = D3D12_DESCRIPTOR_HEAP_DESC(
    typ: D3D12_DESCRIPTOR_HEAP_TYPE_SAMPLER,
    NumDescriptors: 2,
    Flags: D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE
  )
  drawer.samplerHeap = drawer.ctx.device.createDescriptorHeap(addr heapDesc)
  let
    cpu = drawer.samplerHeap.getCPUDescriptorHandleForHeapStart()
    gpu = drawer.samplerHeap.getGPUDescriptorHandleForHeapStart()
    stride = drawer.ctx.device.getDescriptorHandleIncrementSize(heapDesc.typ)
  for nearest in [false, true]:
    var desc = D3D12_SAMPLER_DESC(
      Filter: if nearest: D3D12_FILTER_MIN_MAG_MIP_POINT
        else: D3D12_FILTER_MIN_MAG_MIP_LINEAR,
      AddressU: D3D12_TEXTURE_ADDRESS_MODE_CLAMP,
      AddressV: D3D12_TEXTURE_ADDRESS_MODE_CLAMP,
      AddressW: D3D12_TEXTURE_ADDRESS_MODE_CLAMP,
      MaxAnisotropy: 1,
      ComparisonFunc: D3D12_COMPARISON_FUNC_ALWAYS
    )
    let offset = if nearest: stride else: 0'u32
    drawer.ctx.device.createSampler(addr desc,
      D3D12_CPU_DESCRIPTOR_HANDLE(ptrValue: cpu.ptrValue + offset.csize_t))
    drawer.samplerHandles[nearest] =
      D3D12_GPU_DESCRIPTOR_HANDLE(ptrValue: gpu.ptrValue + offset.uint64)

proc initRenderer(state: Drawer, image: Image, size: IVec2) =
  ## Creates the DX12 pipeline, upload buffers, and atlas texture.
  when defined(shadyBinaryShaders):
    const
      vertexShaderCode = staticRead("shaders/silky.vs.cso")
      pixelShaderCode = staticRead("shaders/silky.ps.cso")
  else:
    const
      vertexShaderSrc = toHLSL(silkyVert, shaderVertex)
      pixelShaderSrc = toHLSL(silkyFrag, shaderFragment)
      vertexShaderCode = compileHlslShader(
        vertexShaderSrc,
        VertexHlslPath,
        VertexCsoPath,
        "VSMain",
        "vs_6_0"
      )
      pixelShaderCode = compileHlslShader(
        pixelShaderSrc,
        PixelHlslPath,
        PixelCsoPath,
        "PSMain",
        "ps_6_0"
      )
  let
    safeSize = clampViewport(size)

  when defined(shadyBinaryShaders):
    let
      vsBytecode = shaderBytecode(vertexShaderCode)
      psBytecode = shaderBytecode(pixelShaderCode)
  else:
    let
      vsBlob = compileShader(vertexShaderSrc, "VSMain", "vs_5_0")
      psBlob = compileShader(pixelShaderSrc, "PSMain", "ps_5_0")
      vsBytecode = shaderBytecode(vsBlob)
      psBytecode = shaderBytecode(psBlob)

  var range = D3D12_DESCRIPTOR_RANGE(
    RangeType: D3D12_DESCRIPTOR_RANGE_TYPE_SRV,
    NumDescriptors: 1,
    BaseShaderRegister: 0,
    RegisterSpace: 0,
    OffsetInDescriptorsFromTableStart:
      D3D12_DESCRIPTOR_RANGE_OFFSET_APPEND
  )

  var samplerRange = D3D12_DESCRIPTOR_RANGE(
    RangeType: D3D12_DESCRIPTOR_RANGE_TYPE_SAMPLER,
    NumDescriptors: 1,
    BaseShaderRegister: 0,
    OffsetInDescriptorsFromTableStart: D3D12_DESCRIPTOR_RANGE_OFFSET_APPEND
  )

  var rootParams = [
    D3D12_ROOT_PARAMETER(
      ParameterType: D3D12_ROOT_PARAMETER_TYPE_32BIT_CONSTANTS,
      data: D3D12_ROOT_PARAMETER_UNION(
        Constants: D3D12_ROOT_CONSTANTS(
          ShaderRegister: 0,
          RegisterSpace: 0,
          Num32BitValues: 4
        )
      ),
      ShaderVisibility: D3D12_SHADER_VISIBILITY_VERTEX
    ),
    D3D12_ROOT_PARAMETER(
      ParameterType: D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE,
      data: D3D12_ROOT_PARAMETER_UNION(
        DescriptorTable: D3D12_ROOT_DESCRIPTOR_TABLE(
          NumDescriptorRanges: 1,
          pDescriptorRanges: addr range
        )
      ),
      ShaderVisibility: D3D12_SHADER_VISIBILITY_PIXEL
    ),
    D3D12_ROOT_PARAMETER(
      ParameterType: D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE,
      data: D3D12_ROOT_PARAMETER_UNION(
        DescriptorTable: D3D12_ROOT_DESCRIPTOR_TABLE(
          NumDescriptorRanges: 1,
          pDescriptorRanges: addr samplerRange
        )
      ),
      ShaderVisibility: D3D12_SHADER_VISIBILITY_PIXEL
    )
  ]

  var rootDesc = D3D12_ROOT_SIGNATURE_DESC(
    NumParameters: uint32(rootParams.len),
    pParameters: addr rootParams[0],
    Flags: D3D12_ROOT_SIGNATURE_FLAG_ALLOW_INPUT_ASSEMBLER_INPUT_LAYOUT
  )
  let rootBlob = serializeRootSignature(addr rootDesc)
  state.rootSignature = state.ctx.device.createRootSignature(
    0,
    getBufferPointer(rootBlob),
    getBufferSize(rootBlob)
  )
  release(rootBlob)

  var inputElements = [
    D3D12_INPUT_ELEMENT_DESC(
      SemanticName: "POSITION",
      SemanticIndex: 0,
      Format: DXGI_FORMAT_R32G32_FLOAT,
      InputSlot: 0,
      AlignedByteOffset: 0,
      InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
      InstanceDataStepRate: 0
    ),
    D3D12_INPUT_ELEMENT_DESC(
      SemanticName: "TEXCOORD",
      SemanticIndex: 0,
      Format: DXGI_FORMAT_R32G32_FLOAT,
      InputSlot: 0,
      AlignedByteOffset: 8,
      InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
      InstanceDataStepRate: 0
    ),
    D3D12_INPUT_ELEMENT_DESC(
      SemanticName: "COLOR",
      SemanticIndex: 0,
      Format: DXGI_FORMAT_R8G8B8A8_UNORM,
      InputSlot: 0,
      AlignedByteOffset: 16,
      InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
      InstanceDataStepRate: 0
    ),
    D3D12_INPUT_ELEMENT_DESC(
      SemanticName: "TEXCOORD",
      SemanticIndex: 1,
      Format: DXGI_FORMAT_R32G32_FLOAT,
      InputSlot: 0,
      AlignedByteOffset: 20,
      InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
      InstanceDataStepRate: 0
    ),
    D3D12_INPUT_ELEMENT_DESC(
      SemanticName: "TEXCOORD",
      SemanticIndex: 2,
      Format: DXGI_FORMAT_R32G32_FLOAT,
      InputSlot: 0,
      AlignedByteOffset: 28,
      InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
      InstanceDataStepRate: 0
    ),
    D3D12_INPUT_ELEMENT_DESC(
      SemanticName: "TEXCOORD",
      SemanticIndex: 3,
      Format: DXGI_FORMAT_R32G32_FLOAT,
      InputSlot: 0,
      AlignedByteOffset: 36,
      InputSlotClass: D3D12_INPUT_CLASSIFICATION_PER_VERTEX_DATA,
      InstanceDataStepRate: 0
    )
  ]

  var blendDesc: D3D12_BLEND_DESC
  blendDesc.AlphaToCoverageEnable = 0
  blendDesc.IndependentBlendEnable = 0
  blendDesc.RenderTarget[0] = D3D12_RENDER_TARGET_BLEND_DESC(
    BlendEnable: 1,
    LogicOpEnable: 0,
    SrcBlend: D3D12_BLEND_ONE,
    DestBlend: D3D12_BLEND_INV_SRC_ALPHA,
    BlendOp: D3D12_BLEND_OP_ADD,
    SrcBlendAlpha: D3D12_BLEND_ONE,
    DestBlendAlpha: D3D12_BLEND_INV_SRC_ALPHA,
    BlendOpAlpha: D3D12_BLEND_OP_ADD,
    LogicOp: 0,
    RenderTargetWriteMask: uint8(D3D12_COLOR_WRITE_ENABLE_ALL)
  )

  let depthOp = D3D12_DEPTH_STENCILOP_DESC(
    StencilFailOp: D3D12_STENCIL_OP_KEEP,
    StencilDepthFailOp: D3D12_STENCIL_OP_KEEP,
    StencilPassOp: D3D12_STENCIL_OP_KEEP,
    StencilFunc: D3D12_COMPARISON_FUNC_ALWAYS
  )

  var psoDesc = D3D12_GRAPHICS_PIPELINE_STATE_DESC(
    pRootSignature: state.rootSignature,
    VS: vsBytecode,
    PS: psBytecode,
    StreamOutput: D3D12_STREAM_OUTPUT_DESC(),
    BlendState: blendDesc,
    SampleMask: D3D12_DEFAULT_SAMPLE_MASK,
    RasterizerState: D3D12_RASTERIZER_DESC(
      FillMode: D3D12_FILL_MODE_SOLID,
      CullMode: D3D12_CULL_MODE_NONE,
      FrontCounterClockwise: 0,
      DepthBias: 0,
      DepthBiasClamp: 0.0,
      SlopeScaledDepthBias: 0.0,
      DepthClipEnable: 1,
      MultisampleEnable: 0,
      AntialiasedLineEnable: 0,
      ForcedSampleCount: 0,
      ConservativeRaster: D3D12_CONSERVATIVE_RASTERIZATION_MODE_OFF
    ),
    DepthStencilState: D3D12_DEPTH_STENCIL_DESC(
      DepthEnable: 0,
      DepthWriteMask: D3D12_DEPTH_WRITE_MASK_ALL,
      DepthFunc: D3D12_COMPARISON_FUNC_ALWAYS,
      StencilEnable: 0,
      StencilReadMask: 0xff'u8,
      StencilWriteMask: 0xff'u8,
      FrontFace: depthOp,
      BackFace: depthOp
    ),
    InputLayout: D3D12_INPUT_LAYOUT_DESC(
      pInputElementDescs: addr inputElements[0],
      NumElements: uint32(inputElements.len)
    ),
    IBStripCutValue: 0,
    PrimitiveTopologyType: D3D12_PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE,
    NumRenderTargets: 1,
    DSVFormat: DXGI_FORMAT_UNKNOWN,
    SampleDesc: DXGI_SAMPLE_DESC(Count: 1, Quality: 0),
    NodeMask: 0,
    CachedPSO: D3D12_CACHED_PIPELINE_STATE(),
    Flags: 0
  )
  psoDesc.RTVFormats[0] = DXGI_FORMAT_R8G8B8A8_UNORM
  state.pipelineState = state.ctx.device.createGraphicsPipelineState(
    addr psoDesc
  )

  when not defined(shadyBinaryShaders):
    release(vsBlob)
    release(psBlob)

  state.viewportSize = safeSize
  state.createVertexBuffer(InitialVertexCapacity)
  state.createSamplers()
  state.uploadAtlas(image)

proc newDrawer*(window: Window, image: Image): Drawer =
  ## Creates a new DX12 drawer and eagerly initializes its resources.
  let
    state = Drawer(
      window: window,
      clearColor: [0.0'f, 0.0'f, 0.0'f, 1.0'f],
      currentLayer: 0,
      layerStack: @[]
    )
    hwnd = window.getHWND()
    safeSize = clampViewport(window.size)
  state.layers[0] = @[]
  state.layers[1] = @[]
  result = state
  state.ctx.initDevice(hwnd, safeSize.x.int, safeSize.y.int)
  state.initRenderer(image, safeSize)

proc beginFrame*(drawer: Drawer, window: Window, size: IVec2) =
  ## Prepares the DX12 drawer for a new frame.
  let safeSize = clampViewport(size)
  drawer.window = window
  if drawer.viewportSize != safeSize:
    drawer.ctx.resize(safeSize.x.int, safeSize.y.int)
    drawer.viewportSize = safeSize

proc clearScreen*(drawer: Drawer, color: ColorRGBX) =
  ## Sets the DX12 clear color used at frame submission.
  let c = color.color
  drawer.clearColor = [c.r, c.g, c.b, c.a]

proc ensureVertexCapacity(state: Drawer, vertexCount: int) =
  ## Grows the upload vertex buffer to fit the current batch.
  if vertexCount <= state.maxVertexCount:
    return
  var newCapacity = max(InitialVertexCapacity, state.maxVertexCount)
  while newCapacity < vertexCount:
    newCapacity *= 2
  state.createVertexBuffer(newCapacity)

proc recordDraw(state: Drawer, vertexCount: int) =
  ## Records the DX12 draw pass for the current frame.
  state.ctx.commandAllocator.reset()
  state.ctx.commandList.reset(state.ctx.commandAllocator, state.pipelineState)
  state.ctx.commandList.setGraphicsRootSignature(state.rootSignature)
  state.ctx.commandList.setPipelineState(state.pipelineState)

  var barrier = D3D12_RESOURCE_BARRIER(
    typ: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
    Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
    data: D3D12_RESOURCE_BARRIER_union(Transition: D3D12_RESOURCE_TRANSITION_BARRIER(
      pResource: state.ctx.renderTargets[state.ctx.currentFrame],
      Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
      StateBefore: D3D12_RESOURCE_STATE_PRESENT,
      StateAfter: D3D12_RESOURCE_STATE_RENDER_TARGET
    ))
  )
  state.ctx.commandList.resourceBarrier(1, addr barrier)
  state.ctx.commandList.rsSetViewports(1, addr state.ctx.viewport)
  state.ctx.commandList.rsSetScissorRects(1, addr state.ctx.scissor)
  state.ctx.commandList.omSetRenderTargets(
    1,
    addr state.ctx.rtvHandles[state.ctx.currentFrame],
    1,
    nil
  )
  state.ctx.commandList.clearRenderTargetView(
    state.ctx.rtvHandles[state.ctx.currentFrame],
    unsafeAddr state.clearColor[0],
    0,
    nil
  )

  state.ctx.commandList.iaSetPrimitiveTopology(
    D3D_PRIMITIVE_TOPOLOGY_TRIANGLELIST
  )
  state.ctx.commandList.iaSetVertexBuffers(
    0,
    1,
    unsafeAddr state.vertexBufferView
  )
  let vertices = cast[ptr UncheckedArray[DrawerVertex]](state.vertexBufferPtr)
  var first = 0
  while first < vertexCount:
    let id = vertices[first].texture
    var last = first + 1
    while last < vertexCount and vertices[last].texture == id:
      inc last
    let target = if id == 0: state.atlas else: state.textures.getOrDefault(id)
    if target.resource != nil:
      var
        heaps = [target.srvHeap, state.samplerHeap]
        uniforms = [state.viewportSize.x.float32, state.viewportSize.y.float32,
          target.size.x.float32, target.size.y.float32]
      state.ctx.commandList.setDescriptorHeaps(uint32(heaps.len), addr heaps[0])
      state.ctx.commandList.setGraphicsRoot32BitConstants(
        0, uint32(uniforms.len), addr uniforms[0], 0)
      state.ctx.commandList.setGraphicsRootDescriptorTable(1, target.srvHandle)
      state.ctx.commandList.setGraphicsRootDescriptorTable(
        2, state.samplerHandles[target.nearest])
      state.ctx.commandList.drawInstanced(uint32(last - first), 1, uint32(first), 0)
    first = last

  barrier.data.Transition.StateBefore = D3D12_RESOURCE_STATE_RENDER_TARGET
  barrier.data.Transition.StateAfter = D3D12_RESOURCE_STATE_PRESENT
  state.ctx.commandList.resourceBarrier(1, addr barrier)
  state.ctx.commandList.close()

proc endFrame*(
  drawer: Drawer,
  image: Image,
  size: Vec2,
  quads: pointer,
  quadCount: int
) =
  ## Flushes the queued draws through DirectX 12.
  discard image
  discard size
  drawer.ensureVertexCapacity(quadCount)
  if quadCount > 0:
    copyMem(drawer.vertexBufferPtr, quads, quadCount * sizeof(DrawerVertex))
  drawer.recordDraw(quadCount)
  drawer.ctx.executeFrame(
    if drawer.window != nil: drawer.window.vsync else: true
  )
