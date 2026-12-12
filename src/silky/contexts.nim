import
  std/[algorithm, tables, unicode, times],
  pixie, vmath, windy, bumpy,
  silky/[atlas, clips, frames, interactions, scrolls, layout, profiles],
  silky/internal/inputs

export frames, interactions, scrolls, layout, profiles

when defined(useDirectX):
  import silky/drawers/dx12
elif defined(useVulkan):
  import silky/drawers/vk14
elif defined(useMetal4):
  import silky/drawers/metal4
elif defined(useCpu):
  import silky/drawers/cpu
else:
  import opengl
  import silky/drawers/ogl


const
  NormalLayer* = 0
  PopupsLayer* = 1
  LineFeedRune = Rune(10)
  SpaceRune = Rune(32)

type
  Theme* = object
    ## Theme for the Silky UI.
    padding*: int = 8
    menuPadding*: int = 2
    spacing*: int = 8
    border*: int = 10
    textPadding*: int = 4
    headerHeight*: int = 32
    windowPatch*: int = 14
    headerPatch*: int = 6
    framePatch*: int = 6
    buttonPatch*: int = 8
    dropdownPatch*: int = 6
    textboxPatch*: int = 6
    tooltipPatch*: int = 6
    scrollbarPatch*: int = 4
    scrollbarTrackPatch*: int = 4
    progressBarPatch*: int = 6
    scrubberPatch*: int = 4
    defaultTextColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    disabledTextColor*: ColorRGBX = rgbx(150, 150, 150, 255)
    errorTextColor*: ColorRGBX = rgbx(255, 100, 100, 255)
    buttonHoverColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    buttonDownColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    iconButtonHoverColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    iconButtonDownColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    iconClickableUpColor*: ColorRGBX = rgbx(200, 200, 200, 200)
    iconClickableOnColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    iconClickableHoverColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    iconClickableOffColor*: ColorRGBX = rgbx(110, 110, 110, 110)
    dropdownHoverBgColor*: ColorRGBX = rgbx(220, 220, 240, 255)
    dropdownBgColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    dropdownPopupBgColor*: ColorRGBX = rgbx(245, 245, 255, 255)
    textColor*: ColorRGBX = rgbx(255, 255, 255, 255)
    textH1Color*: ColorRGBX = rgbx(255, 255, 255, 255)
    frameFocusColor*: ColorRGBX = rgbx(220, 220, 255, 255)
    headerBgColor*: ColorRGBX = rgbx(30, 30, 40, 255)
    menuRootHoverColor*: ColorRGBX = rgbx(70, 70, 90, 255)
    menuItemHoverColor*: ColorRGBX = rgbx(70, 70, 90, 255)
    menuItemBgColor*: ColorRGBX = rgbx(40, 40, 50, 255)
    menuPopupHoverColor*: ColorRGBX = rgbx(80, 80, 100, 255)
    menuPopupSelectedColor*: ColorRGBX = rgbx(60, 60, 80, 255)

  Silky* = ref object
    ## Main Silky context shared across rendering backends.
    inFrame: bool = false
    uiScale*: float32 = 1.0
    autoScaleAtlas*: bool = true
      ## Rebuilds the main atlas when the UI scale changes.
    externalAtlas: bool
      ## The host reads sk.image and owns the GPU texture uploads.
    ## Multiplies 9-patch borders for a denser atlas.
    sliceScale*: int = 1
    layoutStack*: seq[LayoutScope]
    textStyle*: string = "Default"
    padding*: float32 = 12
    theme*: Theme = Theme()
    cursor*: Cursor = Cursor(kind: ArrowCursor)
    inputs: TextInputs
    frames: FrameSchedule
    frameInput: FrameInput
    frameHadInput: bool
    mousePos*: Vec2
    mouseDelta*: Vec2
    mouseIdleTime*: float64
    mouseConsumed*: bool = false
    hover*: bool = false
    showTooltip*: bool = false
    tooltipActive*: bool = false
    tooltipPos*: Vec2
    tooltipAnchor*: Rect
    tooltipLastAnchor*: Rect
    tooltipOffset*: Vec2
    tooltipFadeInTime*: float64
    tooltipFadeInDuration*: float64 = 0.25
    framebufferSize*: IVec2
    lastMousePos*: Vec2
    tooltipThreshold*: float64 = 0
    atlas*: SilkyAtlas
    image*: Image
    ## Live packer for runtime images and scale changes.
    builder*: AtlasBuilder
    drawer*: Drawer
    clipStack: ClipStack
    vertexClips: array[2, seq[int]]
    frameStartTime*: float64
    frameTime*: float64
    avgFrameTime*: float64
    interactor*: Interactor
    touchScroll*: TouchScroll
    touchOrigin*: Vec2
      ## Logical window offset applied when the app removes safe-area insets.
    window: Window

  IsolatedDrawingState = object
    ## Suspended drawing queues and the metadata that indexes those queues.
    layers: array[2, seq[DrawerVertex]]
    vertexClips: array[2, seq[int]]
    clipStack: ClipStack
    layoutStack: seq[LayoutScope]
    currentLayer: int
    layerStack: seq[int]
    inputs: TextInputs

proc currentDrawLayer*(sk: Silky): int =
  sk.drawer.currentLayer

proc textInputs*(sk: Silky): TextInputs =
  ## Provides internal text input state to the text widgets.
  sk.inputs

proc renderMode*(sk: Silky): RenderMode =
  ## Returns continuous game rendering or event-driven application rendering.
  sk.frames.mode

proc requestFrame*(sk: Silky, delayMs = 0) =
  ## Invalidates data or schedules an animation frame on the UI thread.
  sk.frames.requestFrame(delayMs)

proc `renderMode=`*(sk: Silky, mode: RenderMode) =
  ## Selects the rendering policy without changing the drawing API.
  sk.frames.mode = mode
  sk.requestFrame()

proc `onFrameRequested=`*(sk: Silky, wake: proc()) =
  ## Connects invalidation and native editor input to an event-loop wakeup.
  sk.frames.wake = wake
  if sk.inputs != nil:
    sk.inputs.onEvent = wake

proc needsFrame*(sk: Silky, window: Window): bool =
  ## Checks UI input and scheduled deadlines before drawing an app frame.
  if sk.frames.mode == ContinuousRender or
    (sk.autoScaleAtlas and sk.builder.needsRebuild(sk.uiScale)):
      return true
  # Preserve geometry changes until beginUiShared records the rendered frame.
  var previous = sk.frameInput
  if previous.inputChanged(window, sk.inputs.hasPendingEvents()):
    sk.requestFrame()
  sk.frames.needsFrame()

proc nextFrameDelay*(sk: Silky, window: Window, maxWaitMs = 1000): int =
  ## Bounds an event-loop wait by pending UI work and animation deadlines.
  if sk.needsFrame(window):
    return 0
  sk.frames.nextFrameDelay(maxWaitMs)

proc pushLayer*(sk: Silky, layer: int) =
  ## Pushes a new rendering layer onto the stack.
  sk.drawer.layerStack.add(sk.drawer.currentLayer)
  sk.drawer.currentLayer = layer

proc popLayer*(sk: Silky) =
  ## Pops the current rendering layer from the stack.
  sk.drawer.currentLayer = sk.drawer.layerStack.pop()

proc currentScope*(sk: Silky): var LayoutScope =
  ## Returns the active layout scope.
  sk.layoutStack[^1]

proc at*(sk: Silky): var Vec2 =
  ## The pen P of the active scope.
  sk.layoutStack[^1].pen

proc `at=`*(sk: Silky, value: Vec2) =
  sk.layoutStack[^1].pen = value

proc stretchAt*(sk: Silky): var Vec2 =
  ## The stretch pen S of the active scope.
  sk.layoutStack[^1].stretch

proc `stretchAt=`*(sk: Silky, value: Vec2) =
  sk.layoutStack[^1].stretch = value

proc pushLayout*(
  sk: Silky,
  pos: Vec2,
  size: Vec2,
  direction: StackDirection = TopToBottom,
  knownW = true,
  knownH = true
) =
  ## Pushes a new layout region onto the stack.
  var scope = initLayoutScope(pos, size, direction, knownW, knownH)
  scope.vertexLayer = sk.drawer.currentLayer
  scope.vertexMark = sk.drawer.layers[scope.vertexLayer].len
  sk.layoutStack.add(scope)

proc popLayout*(sk: Silky) =
  ## Pops the current layout region, folding its stretch pen into the
  ## parent so overflow keeps propagating like the old global stretchAt.
  let child = sk.layoutStack.pop()
  if sk.layoutStack.len > 0:
    let parent = addr sk.layoutStack[^1]
    parent.stretch = farthest(parent.signs, parent.stretch, child.stretch)

proc pos*(sk: Silky): Vec2 =
  ## Returns the current layout position.
  sk.layoutStack[^1].regionPos

proc size*(sk: Silky): Vec2 =
  ## Returns the current layout size.
  sk.layoutStack[^1].regionSize

proc rootSize*(sk: Silky): Vec2 =
  ## Returns the root layout size.
  sk.layoutStack[0].regionSize

proc stackDirection*(sk: Silky): StackDirection =
  ## Returns the current stack direction.
  sk.layoutStack[^1].direction

proc pushRawClipRect*(sk: Silky, rect: Rect) =
  ## Pushes fixed clip bounds without intersection with ancestors.
  sk.clipStack.pushClip(rect, raw = true)

proc pushClipRect*(sk: Silky, rect: Rect) =
  ## Pushes local clip bounds intersected with the parent clip.
  sk.clipStack.pushClip(rect)

proc popClipRect*(sk: Silky) =
  ## Pops the current clip rectangle.
  sk.clipStack.popClip()

proc clipRect*(sk: Silky): Rect =
  ## Returns the current clip intersection.
  sk.clipStack.clipRect()

proc swapDrawingState(sk: Silky, state: var IsolatedDrawingState) =
  ## Exchanges all state whose indices refer to the active draw queues.
  swap(sk.drawer.layers, state.layers)
  swap(sk.vertexClips, state.vertexClips)
  swap(sk.clipStack, state.clipStack)
  swap(sk.layoutStack, state.layoutStack)
  swap(sk.drawer.currentLayer, state.currentLayer)
  swap(sk.drawer.layerStack, state.layerStack)
  swap(sk.inputs, state.inputs)

template isolatedDrawing*(sk: Silky, bounds: Rect, body: untyped) =
  ## Runs drawing in fresh queues and restores the caller's state on exit.
  ## Flush isolated geometry inside the body using the active drawer.
  ## This does not start a UI frame or isolate interactive widget state.
  block:
    let
      drawingContext = sk
      drawingBounds = bounds
    var drawingState: IsolatedDrawingState
    drawingContext.swapDrawingState(drawingState)
    try:
      drawingContext.pushLayout(drawingBounds.xy, drawingBounds.wh)
      drawingContext.pushRawClipRect(drawingBounds)
      body
    finally:
      drawingContext.swapDrawingState(drawingState)

proc instanceCount*(sk: Silky): int =
  ## Returns the number of queued drawer vertices.
  for i in 0 ..< sk.drawer.layers.len:
    result += sk.drawer.layers[i].len

proc advance*(sk: Silky, amount: Vec2, spacing: float32) =
  ## Advances the current layout cursor with explicit spacing.
  sk.layoutStack[^1].advancePen(amount, spacing)

proc advance*(sk: Silky, amount: Vec2) =
  ## Advances the current layout cursor.
  sk.advance(amount, sk.theme.spacing.float32)

proc placedAt*(sk: Silky, size: Vec2): Vec2 =
  ## Returns where a box of this size lands under the current scope
  ## (A3) without moving the pen. Pair with advance().
  sk.layoutStack[^1].placedPos(size)

proc place*(sk: Silky, size: Vec2): Vec2 =
  ## Places a box: returns its top-left corner and advances the pen.
  result = sk.placedAt(size)
  sk.advance(size)

proc vertexMark*(sk: Silky): int =
  ## Current vertex count on the active layer, for later patching.
  sk.drawer.layers[sk.drawer.currentLayer].len

proc beginVertexSpan*(sk: Silky): VertexSpan =
  ## Captures vertices and original clips until a layout is placed.
  result.clipMark = sk.clipStack.regions.len
  result.textMark = sk.inputs.textPlacementMark()
  for layer in 0 ..< result.marks.len:
    result.marks[layer] = sk.drawer.layers[layer].len
    sk.vertexClips[layer].setLen(result.marks[layer])
  inc sk.clipStack.captures

proc endVertexSpan*(sk: Silky, span: VertexSpan, offset: Vec2) =
  ## Places a deferred span and resolves clips against fixed ancestors.
  let
    scale = max(sk.uiScale, 0.001'f)
    paintOffset = vec2(
      round(offset.x * scale) / scale,
      round(offset.y * scale) / scale
    )
  # Deferred placement must preserve the pixel grid used by text and images.
  # Layout and clipping retain their exact logical positions.
  sk.clipStack.translateClips(span.clipMark, offset)
  sk.inputs.translateTextInput(span.textMark, paintOffset * scale)
  for layer in 0 ..< span.marks.len:
    for i in span.marks[layer] ..< sk.drawer.layers[layer].len:
      let clip = sk.clipStack.regions[sk.vertexClips[layer][i]].visible
      sk.drawer.layers[layer][i].pos += paintOffset
      sk.drawer.layers[layer][i].clipPos = clip.xy
      sk.drawer.layers[layer][i].clipSize = clip.wh
  dec sk.clipStack.captures

proc moveVerticesBehind*(sk: Silky, layer, spanStart, chromeStart: int) =
  ## Rotates vertices emitted after chromeStart to the front of the
  ## span so late-drawn parent chrome renders behind its children (T2).
  let total = sk.drawer.layers[layer].len
  if chromeStart > spanStart and chromeStart < total:
    sk.inputs.moveTextInputBehind(ord(layer), spanStart, chromeStart, total)
    sk.drawer.layers[layer].rotateLeft(
      spanStart ..< total, chromeStart - spanStart
    )
    if sk.clipStack.captures > 0:
      sk.vertexClips[layer].rotateLeft(
        spanStart ..< total, chromeStart - spanStart
      )

proc translateVertices*(sk: Silky, layer, spanStart: int, offset: Vec2) =
  ## Shifts vertices emitted since spanStart; realizes A6 for boxes
  ## whose position is only known at scope close (T6).
  if offset == vec2(0, 0):
    return
  let
    scale = max(sk.uiScale, 0.001'f)
    paintOffset = vec2(
      round(offset.x * scale) / scale,
      round(offset.y * scale) / scale
    )
  sk.inputs.translateTextInputVertices(ord(layer), spanStart, paintOffset * scale)
  for i in spanStart ..< sk.drawer.layers[layer].len:
    sk.drawer.layers[layer][i].pos += paintOffset

proc getImageSize*(sk: Silky, image: string): Vec2 =
  ## Returns the logical size of an atlas image.
  if image notin sk.atlas.entries:
    echo "[Warning] Image not found in atlas: " & image
    return vec2(0, 0)
  sk.atlas.entries[image].logicalSize

proc nextRune(text: string, i: var int): Rune {.inline.} =
  ## Reads one UTF-8 rune and advances the byte index.
  fastRuneAt(text, i, result, true)

proc peekRune(text: string, i: int, rune: var Rune): bool {.inline.} =
  ## Reads one UTF-8 rune without changing the caller's byte index.
  if i >= text.len:
    return false
  var j = i
  fastRuneAt(text, j, rune, true)
  true

proc shouldShowTooltip*(sk: Silky): bool =
  ## Returns true when a tooltip should be shown.
  if sk.renderMode == OnDemandRender and sk.hover and
    sk.mouseIdleTime < sk.tooltipThreshold:
      sk.requestFrame(max(
        1, ((sk.tooltipThreshold - sk.mouseIdleTime) * 1000).int + 1
      ))
  sk.hover and sk.mouseIdleTime >= sk.tooltipThreshold

proc resetInteractions*(sk: Silky) =
  ## Invalidates cached pointer targets.
  sk.interactor.resetInteractions()
  sk.touchScroll.resetTouchScroll()

proc beginUiShared*(sk: Silky, window: Window, size: IVec2) =
  ## Starts a frame and updates the shared UI state.
  sk.cursor = Cursor(kind: ArrowCursor)
  if sk.frames.mode == OnDemandRender:
    sk.frameHadInput = sk.frameInput.inputChanged(
      window, sk.inputs.hasPendingEvents()
    )
    sk.frames.beginFrame()
  sk.touchScroll.beginTouchFrame(
    window.pointerSource == TouchPointer,
    window.buttonPressed[MouseLeft], window.buttonDown[MouseLeft],
    window.buttonReleased[MouseLeft], window.focused,
    window.mousePos.vec2 / sk.uiScale,
    window.mouseDelta.vec2 / sk.uiScale,
    velocity = window.pointerVelocity / sk.uiScale,
    interrupted = window.scrollDelta != vec2(0)
  )
  sk.inputs.beginInputFrame(window)
  beginProfileFrame()

  sk.tooltipActive = sk.showTooltip
  sk.showTooltip = false
  sk.mouseConsumed = false
  sk.framebufferSize = size
  sk.pushLayout(vec2(0, 0), size.vec2 / sk.uiScale)
  sk.inFrame = true

  let
    currentTime = epochTime()
    deltaTime = currentTime - sk.frameStartTime
    currentMousePos = window.mousePos.vec2 / sk.uiScale
  sk.frameStartTime = currentTime
  sk.mousePos = currentMousePos
  sk.mouseDelta = window.mouseDelta.vec2 / sk.uiScale

  if currentMousePos != sk.lastMousePos:
    sk.mouseIdleTime = 0
    sk.lastMousePos = currentMousePos
  else:
    sk.mouseIdleTime += deltaTime

  if sk.tooltipActive:
    sk.tooltipFadeInTime += deltaTime
  else:
    sk.tooltipFadeInTime = 0

  measurePush("frame")
  sk.pushClipRect(rect(0, 0, sk.size.x, sk.size.y))

proc clear*(sk: Silky)

proc endUiShared*(sk: Silky) =
  ## Ends a frame after the backend has finished drawing.
  if sk.frames.mode == OnDemandRender:
    if sk.frameHadInput or sk.interactor.needsHoverFrame():
      sk.requestFrame()
    if sk.touchScroll.momentumActive():
      sk.requestFrame()
    elif sk.window.buttonDown[MouseLeft]:
      sk.requestFrame(16)
  let previousCursor = sk.window.cursor
  if previousCursor.kind != sk.cursor.kind or
    (sk.cursor.kind == CustomCursor and
      (previousCursor.image != sk.cursor.image or
        previousCursor.hotspot != sk.cursor.hotspot)):
      sk.window.cursor = sk.cursor
  sk.interactor.endInteractions()
  sk.touchScroll.endTouchFrame()
  sk.clear()
  sk.popLayout()
  sk.popClipRect()
  sk.frameTime = epochTime() - sk.frameStartTime
  sk.avgFrameTime = (sk.avgFrameTime * 0.99) + (sk.frameTime * 0.01)
  sk.inputs.endInputFrame(sk.window)
  sk.inFrame = false
  measurePop()
  endProfileFrame()

proc recordVertexClip(
  sk: Silky,
  layer, count: int,
  bounds: Rect,
  inherited: bool
) =
  ## Records clip ownership only while a layout awaits placement.
  if sk.clipStack.captures == 0:
    return
  let index =
    if inherited:
      sk.clipStack.stack[^1]
    else:
      sk.clipStack.addClip(bounds)
  for i in 0 ..< count:
    sk.vertexClips[layer].add(index)

proc drawQuad*(
  sk: Silky,
  pos: Vec2,
  size: Vec2,
  uvPos: Vec2,
  uvSize: Vec2,
  color: ColorRGBX,
  clipPos = vec2(-1, -1),
  clipSize = vec2(-1, -1),
  maskUvPos = vec2(-1, -1),
  maskUvSize = vec2(0, 0)
) =
  ## Expands one quad into six drawer vertices.
  let
    cPos =
      if clipPos.x < 0: sk.clipRect.xy
      else: clipPos
    cSize =
      if clipSize.x < 0: sk.clipRect.wh
      else: clipSize
    pos0 = pos
    pos1 = pos + vec2(size.x, 0)
    pos2 = pos + size
    pos3 = pos + vec2(0, size.y)
    uv0 = uvPos
    uv1 = uvPos + vec2(uvSize.x, 0)
    uv2 = uvPos + uvSize
    uv3 = uvPos + vec2(0, uvSize.y)
    m0 = maskUvPos
    m1 = maskUvPos + vec2(maskUvSize.x, 0)
    m2 = maskUvPos + maskUvSize
    m3 = maskUvPos + vec2(0, maskUvSize.y)
    layer = sk.drawer.currentLayer

  sk.recordVertexClip(
    layer,
    6,
    rect(cPos, cSize),
    clipPos.x < 0 and clipSize.x < 0
  )
  sk.drawer.layers[layer].add(DrawerVertex(
    pos: pos0,
    uv: uv0,
    color: color,
    clipPos: cPos,
    clipSize: cSize,
    maskUv: m0
  ))
  sk.drawer.layers[layer].add(DrawerVertex(
    pos: pos1,
    uv: uv1,
    color: color,
    clipPos: cPos,
    clipSize: cSize,
    maskUv: m1
  ))
  sk.drawer.layers[layer].add(DrawerVertex(
    pos: pos2,
    uv: uv2,
    color: color,
    clipPos: cPos,
    clipSize: cSize,
    maskUv: m2
  ))
  sk.drawer.layers[layer].add(DrawerVertex(
    pos: pos0,
    uv: uv0,
    color: color,
    clipPos: cPos,
    clipSize: cSize,
    maskUv: m0
  ))
  sk.drawer.layers[layer].add(DrawerVertex(
    pos: pos2,
    uv: uv2,
    color: color,
    clipPos: cPos,
    clipSize: cSize,
    maskUv: m2
  ))
  sk.drawer.layers[layer].add(DrawerVertex(
    pos: pos3,
    uv: uv3,
    color: color,
    clipPos: cPos,
    clipSize: cSize,
    maskUv: m3
  ))

proc drawTexture*(
  sk: Silky,
  texture: uint32,
  pos, size, pixels: Vec2,
  color = rgbx(255, 255, 255, 255)
) =
  ## Queues an independent image with ordinary clipping and layer ordering.
  if texture == 0 or size.x <= 0 or size.y <= 0:
    return
  let
    layer = sk.drawer.currentLayer
    first = sk.drawer.layers[layer].len
  sk.drawQuad(pos, size, vec2(0), pixels, color)
  for i in first ..< sk.drawer.layers[layer].len:
    sk.drawer.layers[layer][i].texture = texture

proc drawTriangle*(
  sk: Silky,
  positions: array[3, Vec2],
  uvs: array[3, Vec2],
  colors: array[3, ColorRGBX],
  clipPos = vec2(-1, -1),
  clipSize = vec2(-1, -1)
) =
  ## Appends one raw triangle to the current drawer layer.
  let
    cPos =
      if clipPos.x < 0: sk.clipRect.xy
      else: clipPos
    cSize =
      if clipSize.x < 0: sk.clipRect.wh
      else: clipSize
    layer = sk.drawer.currentLayer
  sk.recordVertexClip(
    layer,
    3,
    rect(cPos, cSize),
    clipPos.x < 0 and clipSize.x < 0
  )
  for i in 0 ..< 3:
    sk.drawer.layers[layer].add(DrawerVertex(
      pos: positions[i],
      uv: uvs[i],
      color: colors[i],
      clipPos: cPos,
      clipSize: cSize,
      maskUv: vec2(-1, -1)
    ))

proc drawText*(
  sk: Silky,
  font: string,
  text: string,
  pos: Vec2,
  color: ColorRGBX,
  maxWidth = float32.high,
  maxHeight = float32.high,
  clip = true,
  wordWrap = false,
  hAlign: HorizontalAlignment = LeftAlign,
  vAlign: VerticalAlignment = TopAlign
): Vec2 {.measure.} =
  ## Queues text glyphs using atlas-backed font data.
  assert sk.inFrame
  if font notin sk.atlas.fonts:
    echo "[Warning] Font not found in atlas: " & font
    return
  if clip and (maxWidth <= 0 or maxHeight <= 0):
    return

  var glyphClip = clip
  if hAlign != LeftAlign or vAlign != TopAlign:
    glyphClip = false

  let
    fontData = sk.atlas.fonts[font]
    density = max(fontData.pixelScale, 0.001'f)
    displayScale = max(sk.uiScale, 0.001'f)
    maxPos = pos + vec2(maxWidth, maxHeight)
    hasSubpixel = fontData.subpixelSteps > 0
    layer = sk.drawer.currentLayer
    needsHAlign = hAlign != LeftAlign
    needsVAlign = vAlign != TopAlign
  var currentPos = pos + vec2(0, fontData.ascent)

  if clip:
    sk.pushClipRect(rect(pos, vec2(maxWidth, maxHeight)))
  defer:
    if clip:
      sk.popClipRect()

  let textStartIdx = sk.drawer.layers[layer].len
  var lineStartIdx = textStartIdx

  template alignLine(lineWidth: float32) =
    ## Applies horizontal alignment to the current buffered line.
    if needsHAlign:
      let dx =
        case hAlign:
        of LeftAlign:
          0.0'f
        of CenterAlign:
          floor((maxWidth - lineWidth) * 0.5 * displayScale) / displayScale
        of RightAlign:
          floor((maxWidth - lineWidth) * displayScale) / displayScale
      if dx != 0:
        for j in lineStartIdx ..< sk.drawer.layers[layer].len:
          sk.drawer.layers[layer][j].pos.x += dx
      lineStartIdx = sk.drawer.layers[layer].len

  var
    i = 0
    previousRune = Rune(0)
    hasPreviousRune = false
  while i < text.len:
    let runeStart = i
    let rune = text.nextRune(i)

    if rune == LineFeedRune:
      alignLine(currentPos.x - pos.x)
      currentPos.x = pos.x
      currentPos.y += fontData.lineHeight
      hasPreviousRune = false
      continue

    if wordWrap and currentPos.x > pos.x and rune != SpaceRune:
      let isWordStart =
        not hasPreviousRune or
        previousRune == SpaceRune or
        previousRune == LineFeedRune
      if isWordStart:
        var
          wordW = 0.0'f
          j = runeStart
        while j < text.len:
          let wordRune = text.nextRune(j)
          if wordRune == SpaceRune or wordRune == LineFeedRune:
            break
          var wordEntry: ptr LetterEntry
          if fontData.lookupLetter(wordRune, 0, wordEntry):
            wordW += wordEntry.advance
        if currentPos.x + wordW > pos.x + maxWidth:
          alignLine(currentPos.x - pos.x)
          currentPos.x = pos.x
          currentPos.y += fontData.lineHeight

    let variant =
      if hasSubpixel:
        let
          rasterX = currentPos.x * density
          frac = rasterX - rasterX.floor
        (frac * fontData.subpixelSteps.float32).int mod
          fontData.subpixelSteps
      else:
        0

    if currentPos.x >= maxPos.x:
      if wordWrap:
        alignLine(currentPos.x - pos.x)
        currentPos.x = pos.x
        currentPos.y += fontData.lineHeight
      elif glyphClip:
        while i < text.len:
          var next: Rune
          if not text.peekRune(i, next) or next == LineFeedRune:
            break
          discard text.nextRune(i)
        continue

    var entry: ptr LetterEntry
    if not sk.builder.lookupLetter(fontData, rune, variant, entry):
      previousRune = rune
      hasPreviousRune = true
      continue

    if glyphClip and currentPos.y + entry.boundsY >= maxPos.y:
      break

    if entry.boundsWidth > 0 and entry.boundsHeight > 0:
      let
        glyphX =
          if hasSubpixel:
            floor(currentPos.x * density) / density + entry.boundsX
          else:
            floor((currentPos.x + entry.boundsX) * displayScale) /
              displayScale
        # Keep every glyph on one baseline, including mismatched atlas scales.
        glyphPos = vec2(
          glyphX,
          round(currentPos.y * displayScale) / displayScale + entry.boundsY
        )
        glyphSize = vec2(entry.boundsWidth, entry.boundsHeight)
      sk.drawQuad(
        glyphPos,
        glyphSize,
        vec2(entry.x.float32, entry.y.float32),
        glyphSize * density,
        color
      )

    currentPos.x += entry.advance
    var next: Rune
    if text.peekRune(i, next):
      currentPos.x += fontData.lookupKerning(rune, next)

    previousRune = rune
    hasPreviousRune = true

  alignLine(currentPos.x - pos.x)

  if needsVAlign:
    let
      textHeight =
        currentPos.y - pos.y - fontData.ascent + fontData.lineHeight
      dy =
        case vAlign:
        of TopAlign:
          0.0'f
        of MiddleAlign:
          floor((maxHeight - textHeight) * 0.5 * displayScale) / displayScale
        of BottomAlign:
          floor((maxHeight - textHeight) * displayScale) / displayScale
    if dy != 0:
      for j in textStartIdx ..< sk.drawer.layers[layer].len:
        sk.drawer.layers[layer][j].pos.y += dy

  currentPos - pos

proc getTextSize*(sk: Silky, font: string, text: string): Vec2 {.measure.} =
  ## Returns the size of text in pixels.
  if font notin sk.atlas.fonts:
    return vec2(0, 0)

  let fontData = sk.atlas.fonts[font]
  var
    i = 0
    currentPos = vec2(0, fontData.lineHeight)
    maxWidth = 0.0'f

  while i < text.len:
    let rune = text.nextRune(i)
    if rune == LineFeedRune:
      maxWidth = max(maxWidth, currentPos.x)
      currentPos.x = 0
      currentPos.y += fontData.lineHeight
      continue

    var entry: ptr LetterEntry
    if not fontData.lookupLetter(rune, 0, entry):
      continue

    currentPos.x += entry.advance
    var next: Rune
    if text.peekRune(i, next):
      currentPos.x += fontData.lookupKerning(rune, next)

  maxWidth = max(maxWidth, currentPos.x)
  vec2(maxWidth, currentPos.y)

proc newSilky*(
  window: Window,
  builder: AtlasBuilder,
  drawer: Drawer = nil,
  externalAtlas = false
): Silky =
  ## Keeps the builder's sources when embedding an already rasterized atlas.
  ## A host using its own GPU texture can manage uploads via externalAtlas.
  if builder == nil or (externalAtlas and drawer == nil):
    raise newException(SilkyAtlasError, "Expected an atlas and compatible drawer")
  result = Silky()
  result.image = builder.atlasImage
  result.atlas = builder.atlas
  result.builder = builder
  result.uiScale = builder.rasterScale
  result.externalAtlas = externalAtlas
  result.window = window
  result.drawer = if drawer == nil: newDrawer(window, result.image) else: drawer
  result.inputs = newTextInputs(window)

proc newSilky*(
  window: Window,
  image: Image,
  atlas: SilkyAtlas,
  drawer: Drawer = nil
): Silky {.measure.} =
  ## Creates a Silky context from an already packed image and its metadata.
  result = newSilky(window, newAtlasBuilderFromAtlas(atlas, image), drawer)
  result.uiScale = 1

proc newSilky*(window: Window, sources: AtlasSources, scale = 1.0'f): Silky =
  ## Rebuilds from the original artwork whenever uiScale changes before beginUi.
  newSilky(window, sources.build(scale))

proc newSilky*(
  window: Window,
  atlasPngPath: string,
  drawer: Drawer = nil
): Silky {.measure.} =
  ## Creates a new Silky from one atlas PNG file.
  let atlasData = readAtlas(atlasPngPath)
  newSilky(window, atlasData.image, atlasData.atlas, drawer)

proc uploadAtlas*(sk: Silky) =
  ## Push the current CPU atlas image to the GPU drawer.
  when not defined(useCpu):
    if not sk.externalAtlas:
      sk.drawer.uploadAtlas(sk.image)

proc uploadAtlasRegion*(sk: Silky, x, y, width, height: int) =
  ## Uploads a changed rectangle or refreshes the full atlas when required.
  when defined(useDirectX) or defined(useVulkan):
    if width > 0 and height > 0:
      sk.uploadAtlas()
  elif not defined(useCpu):
    if not sk.externalAtlas:
      sk.drawer.uploadAtlasRegion(sk.image, x, y, width, height)

proc allocateTexture*(sk: Silky, width, height: int, nearest = false): uint32 =
  ## Reserves independent image storage with linear or nearest-neighbor sampling.
  sk.drawer.allocateTexture(width, height, nearest)

proc uploadTextureRows*(
  sk: Silky,
  texture: uint32,
  image: Image,
  firstRow, rowCount: int
) =
  ## Uploads selected image rows for incremental preparation across frames.
  sk.drawer.uploadTextureRows(texture, image, firstRow, rowCount)

proc deleteTexture*(sk: Silky, texture: uint32) =
  ## Releases independent image storage after its last queued frame.
  sk.drawer.deleteTexture(texture)

proc addAtlasImage*(sk: Silky, name: string, image: Image) =
  ## Pack an image into the runtime atlas and reupload the GPU texture.
  if sk.builder == nil:
    sk.builder = newAtlasBuilderFromAtlas(sk.atlas, sk.image)
  if not sk.builder.addRuntimeImage(name, image):
    var size = max(sk.builder.size * 2, 64)
    let need = max(image.width, image.height) + sk.builder.margin * 4
    while size < need:
      size *= 2
    sk.builder.growAtlas(size)
    if not sk.builder.addRuntimeImage(name, image):
      raise newException(
        SilkyAtlasError,
        "Failed to pack atlas image: " & name
      )
  sk.image = sk.builder.atlasImage
  sk.atlas = sk.builder.atlas
  sk.uploadAtlas()

proc alignPixels(pos: Vec2, scale: float32): Vec2 =
  ## Aligns a logical point to the framebuffer's pixel grid.
  vec2(round(pos.x * scale), round(pos.y * scale)) / scale

proc drawImage*(
  sk: Silky,
  name: string,
  pos: Vec2,
  color = rgbx(255, 255, 255, 255),
  mask: string = ""
) {.measure.} =
  ## Queues an atlas image draw.
  if name notin sk.atlas.entries:
    echo "[Warning] Sprite not found in atlas: " & name
    return
  let
    uv = sk.atlas.entries[name]
    density = uv.rasterScale
    alignedPos = alignPixels(pos, sk.uiScale)
  var
    mPos = vec2(-1, -1)
    mSize = vec2(0, 0)
  if mask.len > 0 and mask in sk.atlas.entries:
    let m = sk.atlas.entries[mask]
    mPos = vec2(m.x.float32, m.y.float32)
    mSize = vec2(m.width.float32, m.height.float32)
  sk.drawQuad(
    alignedPos,
    vec2(uv.width.float32, uv.height.float32) / density,
    vec2(uv.x.float32, uv.y.float32),
    vec2(uv.width.float32, uv.height.float32),
    color,
    maskUvPos = mPos,
    maskUvSize = mSize
  )

proc drawRect*(sk: Silky, pos, size: Vec2, color: ColorRGBX) =
  ## Queues a solid-colored rectangle draw.
  let
    uv = sk.atlas.entries[WhiteTileKey]
    center =
      vec2(uv.x.float32, uv.y.float32) +
      vec2(uv.width.float32, uv.height.float32) / 2
  sk.drawQuad(pos, size, center, vec2(0, 0), color)

proc draw9Patch*(
  sk: Silky,
  name: string,
  top, right, bottom, left: int,
  pos: Vec2,
  size: Vec2,
  color = rgbx(255, 255, 255, 255)
) {.measure.} =
  ## Queues a 9-patch image draw with independent border sizes.
  if name notin sk.atlas.entries:
    echo "[Warning] Sprite not found in atlas: " & name
    return
  let
    scale = max(sk.sliceScale, 1)
    uv = sk.atlas.entries[name]
    density = uv.rasterScale
    displayScale = sk.uiScale
    alignedPos = alignPixels(pos, displayScale)
    alignedSize = alignPixels(size, displayScale)

  proc borders(first, last, pixels: int, length: float32): (int, int) =
    ## Leaves a stretch texel even when fractional borders round outwards.
    let
      a = max(0, first * scale)
      b = max(0, last * scale)
      limit = max(0, min(pixels - 1, round(length * density).int))
      start = round(a.float32 * density).int
      finish = round(b.float32 * density).int
    if start + finish <= limit:
      return (start, finish)
    let split = round(limit.float32 * a.float32 / (a + b).float32).int
    (split, limit - split)

  proc displayBorders(first, last: int, length: float32): (float32, float32) =
    ## Snaps fixed-density patches to the display without overlapping corners.
    let
      start = first.float32 / density
      finish = last.float32 / density
    if density == displayScale:
      return (start, finish)
    let
      snapped = alignPixels(vec2(start, finish), displayScale)
      near = min(snapped.x, length)
    (near, min(snapped.y, length - near))

  let
    (leftS, rightS) = borders(left, right, uv.width, alignedSize.x)
    (topS, bottomS) = borders(top, bottom, uv.height, alignedSize.y)
    (l, r) = displayBorders(leftS, rightS, alignedSize.x)
    (u, d) = displayBorders(topS, bottomS, alignedSize.y)
    srcXOffsets = [0.int, leftS, uv.width - rightS]
    srcWidths = [leftS, uv.width - leftS - rightS, rightS]
    srcYOffsets = [0.int, topS, uv.height - bottomS]
    srcHeights = [topS, uv.height - topS - bottomS, bottomS]
    dstXOffsets = [0.0'f, l, alignedSize.x - r]
    dstWidths = [l, alignedSize.x - l - r, r]
    dstYOffsets = [0.0'f, u, alignedSize.y - d]
    dstHeights = [u, alignedSize.y - u - d, d]
    order = [
      (0, 0), (2, 0), (0, 2), (2, 2),
      (1, 0), (0, 1), (2, 1), (1, 2),
      (1, 1)
    ]

  for (x, y) in order:
    let
      sw = srcWidths[x]
      sh = srcHeights[y]
      dw = dstWidths[x]
      dh = dstHeights[y]
    if dw <= 0.001 or dh <= 0.001 or sw <= 0 or sh <= 0:
      continue
    sk.drawQuad(
      alignedPos + vec2(dstXOffsets[x], dstYOffsets[y]),
      vec2(dw, dh),
      vec2(
        (uv.x + srcXOffsets[x]).float32,
        (uv.y + srcYOffsets[y]).float32
      ),
      vec2(sw.float32, sh.float32),
      color
    )

proc draw9Patch*(
  sk: Silky,
  name: string,
  patch: int,
  pos: Vec2,
  size: Vec2,
  color = rgbx(255, 255, 255, 255)
) =
  ## Queues a 9-patch image draw.
  sk.draw9Patch(name, patch, patch, patch, patch, pos, size, color)

proc drawRoundedImage*(
  sk: Silky,
  name: string,
  pos: Vec2,
  size: Vec2,
  radius: float32,
  color = rgbx(255, 255, 255, 255)
) {.measure.} =
  ## Queues an atlas image draw filling size with rounded corners.
  ## The image keeps its aspect ratio: it is scaled uniformly to cover
  ## the destination rect, centered, and the overflow is cropped.
  ## Builds the shape from an inner rect, four edge rects and four
  ## triangle fans, keeping UVs mapped to the destination rect throughout.
  if name notin sk.atlas.entries:
    echo "[Warning] Sprite not found in atlas: " & name
    return
  if size.x <= 0.001 or size.y <= 0.001:
    return
  let
    entry = sk.atlas.entries[name]
    entrySize = vec2(entry.width.float32, entry.height.float32)
    cover = max(size.x / entrySize.x, size.y / entrySize.y)
    uvOrigin =
      vec2(entry.x.float32, entry.y.float32) +
      (entrySize - size / cover) / 2
    uvScale = vec2(1 / cover, 1 / cover)
    r = clamp(radius, 0.0'f, min(size.x, size.y) / 2)

  template uvAt(p: Vec2): Vec2 =
    uvOrigin + (p - pos) * uvScale

  template piece(piecePos, pieceSize: Vec2) =
    if pieceSize.x > 0.001 and pieceSize.y > 0.001:
      sk.drawQuad(
        piecePos,
        pieceSize,
        uvAt(piecePos),
        pieceSize * uvScale,
        color
      )

  if r < 0.5:
    piece(pos, size)
    return

  # Inner rect plus the four edge rects between the corners.
  piece(pos + vec2(r, r), size - vec2(r, r) * 2)
  piece(pos + vec2(r, 0), vec2(size.x - r * 2, r))
  piece(pos + vec2(r, size.y - r), vec2(size.x - r * 2, r))
  piece(pos + vec2(0, r), vec2(r, size.y - r * 2))
  piece(pos + vec2(size.x - r, r), vec2(r, size.y - r * 2))

  # Quarter-circle fans, one segment per ~2px of arc on screen.
  let
    arcLength = r * PI.float32 / 2 * max(sk.uiScale, 1.0'f)
    segments = max(4, ceil(arcLength / 2).int)
    corners = [
      (pos + vec2(r, r), PI.float32),
      (pos + vec2(size.x - r, r), PI.float32 * 1.5),
      (pos + vec2(size.x - r, size.y - r), 0.0'f),
      (pos + vec2(r, size.y - r), PI.float32 * 0.5)
    ]
  for (pivot, startAngle) in corners:
    var previous = pivot + vec2(cos(startAngle), sin(startAngle)) * r
    for i in 1 .. segments:
      let
        angle = startAngle + PI.float32 / 2 * i.float32 / segments.float32
        current = pivot + vec2(cos(angle), sin(angle)) * r
      sk.drawTriangle(
        [pivot, previous, current],
        [uvAt(pivot), uvAt(previous), uvAt(current)],
        [color, color, color]
      )
      previous = current

proc contains*(sk: Silky, name: string): bool =
  ## Returns true if the atlas contains one image entry.
  name in sk.atlas.entries

proc getAtlasEntry*(sk: Silky, name: string, entry: var Entry): bool =
  ## Gets one atlas entry by name.
  if name notin sk.atlas.entries:
    return false
  entry = sk.atlas.entries[name]
  true

proc atlasImageSize*(sk: Silky): IVec2 =
  ## Returns the atlas image size.
  ivec2(sk.image.width.int32, sk.image.height.int32)

proc clear*(sk: Silky) =
  ## Clears the queued draw data for the next frame.
  sk.drawer.layers[NormalLayer].setLen(0)
  sk.drawer.layers[PopupsLayer].setLen(0)
  sk.drawer.currentLayer = NormalLayer
  sk.drawer.layerStack.setLen(0)
  for layer in 0 ..< sk.vertexClips.len:
    sk.vertexClips[layer].setLen(0)

proc setAtlas*(sk: Silky, builder: AtlasBuilder) =
  ## Replaces the pixels and matching layout together between frames.
  if sk.inFrame or builder == nil:
    raise newException(SilkyAtlasError, "Expected a new atlas between frames")
  when not defined(useCpu):
    if not sk.externalAtlas:
      sk.drawer.uploadAtlas(builder.atlasImage)
  sk.builder = builder
  sk.image = builder.atlasImage
  sk.atlas = builder.atlas

proc refreshAtlas*(sk: Silky) =
  ## Refreshes the UI raster before a standalone or host-managed frame.
  if sk.autoScaleAtlas and sk.builder.needsRebuild(sk.uiScale):
    sk.setAtlas(sk.builder.rebuild(sk.uiScale))

proc beginUi*(sk: Silky, window: Window, size: IVec2) =
  ## Begins a new UI frame.
  sk.refreshAtlas()
  sk.drawer.beginFrame(window, size)
  sk.beginUiShared(window, size)

proc clearScreen*(sk: Silky, color: ColorRGBX) {.measure.} =
  ## Clears or updates the frame clear color through the drawer.
  sk.drawer.clearScreen(color)

proc endUi*(sk: Silky) =
  ## Flushes the queued draws through the active drawer.
  let update = sk.builder.takeGlyphUpdate()
  if update.success:
    sk.image = sk.builder.atlasImage
    sk.uploadAtlasRegion(update.x, update.y, update.width, update.height)
  for i in 1 ..< sk.drawer.layers.len:
    sk.drawer.layers[NormalLayer].add(sk.drawer.layers[i])

  # Convert layout coordinates to framebuffer pixels once.
  # UVs already address the matching raster and the layers clear after drawing.
  let quadCount = sk.drawer.layers[NormalLayer].len
  var quadsPtr: pointer
  if quadCount > 0:
    if sk.uiScale != 1:
      for vertex in sk.drawer.layers[NormalLayer].mitems:
        vertex.pos *= sk.uiScale
        vertex.clipPos *= sk.uiScale
        vertex.clipSize *= sk.uiScale
    quadsPtr = addr sk.drawer.layers[NormalLayer][0]
  sk.drawer.endFrame(
    sk.image,
    sk.framebufferSize.vec2,
    quadsPtr,
    quadCount
  )
  sk.endUiShared()

proc buttonDown*(sk: Silky): ButtonView =
  ## Returns held buttons, excluding keyboard keys during text entry.
  result = sk.inputs.filterButtons(sk.window.buttonDown)
  if sk.touchScrolling:
    result = ButtonView(set[Button](result) - {MouseLeft})

proc buttonPressed*(sk: Silky): ButtonView =
  ## Returns pressed buttons, excluding keyboard keys during text entry.
  result = sk.inputs.filterButtons(sk.window.buttonPressed)
  if sk.touchScrolling:
    result = ButtonView(set[Button](result) - {MouseLeft})

proc buttonReleased*(sk: Silky): ButtonView =
  ## Returns released buttons, excluding keyboard keys during text entry.
  result = sk.inputs.filterButtons(sk.window.buttonReleased)
  if sk.touchScrolling:
    result = ButtonView(set[Button](result) - {MouseLeft})

when not defined(useDirectX) and
    not defined(useVulkan) and
    not defined(useMetal4) and
    not defined(useCpu):
  proc atlasTextureId*(sk: Silky): GLuint =
    ## Returns the OpenGL texture id of the atlas.
    sk.drawer.atlasTextureId()

proc beginWidget*(
  sk: Silky,
  kind: string,
  name = "",
  text = "",
  rect = rect(0'f, 0'f, 0'f, 0'f)
) {.inline.} =
  ## No-op semantic begin hook for GPU backends.
  discard

proc endWidget*(sk: Silky) {.inline.} =
  ## No-op semantic end hook for GPU backends.
  discard

proc setWidgetState*(
  sk: Silky,
  enabled = true,
  focused = false,
  pressed = false,
  hovered = false,
  checked = false,
  value = ""
) {.inline.} =
  ## No-op semantic state update for GPU backends.
  discard

proc setWidgetRect*(sk: Silky, rect: Rect) {.inline.} =
  ## No-op semantic rectangle update for GPU backends.
  discard

proc semanticSnapshot*(sk: Silky): string =
  ## Returns an empty semantic snapshot for GPU backends.
  ""

proc semanticReset*(sk: Silky) =
  ## Resets semantic capture for GPU backends.
  discard

proc semanticEnabled*(sk: Silky): bool =
  ## Returns false for GPU backends.
  false
