import
  std/[math, os, strutils, tables, unicode],
  pixie, jsony, vmath, crunchy,
  pixie/fileformats/[png, svg],
  flatty/binny,
  allocator

const
  WhiteTileKey* = "_white_tile_"
  AtlasJsonChunkType* = "siAT"
  AsciiGlyphs* = static:
    var arr: seq[string]
    for c in " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~":
      arr.add($c)
    arr

type
  SilkyAtlasError* = object of CatchableError
    ## Raised when an atlas cannot be built, saved or loaded.

  Entry* = object
    ## The position and size of a sprite in the atlas.
    x*: int
    y*: int
    width*: int
    height*: int
    pixelScale*: float32 = 1
      ## The number of texture pixels per logical pixel.
    logicalWidth*, logicalHeight*: float32
      ## Preserve the original dimensions when raster sizes round to pixels.

  LetterEntry* = object
    ## The position and size of a letter in the font atlas.
    x*: int
    y*: int
    boundsX*: float32
    boundsY*: float32
    boundsWidth*: float32
    boundsHeight*: float32
    advance*: float32
    kerning*: Table[string, float32]

  GlyphEntries* = ref object
    ## Runtime reference to the stored variants for one glyph.
    entries*: seq[LetterEntry]
    pending: bool
      ## Only the logical advance is available until the first draw.

  GlyphLookup* = object
    ## Keeps cached glyphs and pair adjustments out of the serialized atlas.
    entries*: Table[Rune, GlyphEntries]
    kerning*: Table[uint64, float32]
    typeface: Typeface
    columnWidth: float32

  FontAtlas* = ref object
    ## The font atlas that is used to draw text.
    size*: float32
    lineHeight*: float32
    descent*: float32
    ascent*: float32
    lineGap*: float32
    subpixelSteps*: int
    pixelScale*: float32 = 1
      ## The glyph raster density; font metrics remain logical.
    entries*: Table[string, seq[LetterEntry]]
    lookup*: GlyphLookup

  SilkyAtlas* = ref object
    ## The pixel atlas that gets converted to JSON.
    size*: int
    entries*: Table[string, Entry]
    fonts*: Table[string, FontAtlas]
    vectors: Table[string, string]
      ## Keep SVG markup in packaged atlases for later rasterization.

  SpriteSource = object
    image: Image
    svg: string
    size: Vec2

  FontSource = object
    typeface: Typeface
    size: float32
    chars: seq[string]
    subpixelSteps: int
    dynamic, monospace: bool

  AtlasSources* = ref object
    ## Keeps original assets for rebuilding a UI at any pixel density.
    size, margin: int
    sprites: OrderedTable[string, SpriteSource]
    fonts: OrderedTable[string, FontSource]
    base: AtlasBuilder
      ## Reuse the fixed artwork and its packing layout at every zoom.
    packed: SilkyAtlas
    pixels: Image
      ## Older atlas files may only contain the original raster pixels.

  AtlasBuilder* = ref object
    ## Packs fonts and sprites into a single texture.
    size*: int
    margin*: int
    allocator*: SkylineAllocator
    atlasImage*: Image
    atlas*: SilkyAtlas
    sources: AtlasSources
    ownsSources: bool
    pixelScale: float32 = 1
    mixedDensity: bool
    glyphUpdate: AllocationResult

  FontAtlasObject = typeof(FontAtlas()[])

proc skipHook*(T: typedesc[FontAtlasObject], key: static string): bool =
  ## Skips runtime-only lookup tables during atlas JSON serialization.
  key == "lookup"

proc rasterScale*(builder: AtlasBuilder): float32 {.inline.} =
  ## Returns the UI scale used to rasterize this builder's sources.
  builder.pixelScale

proc rasterScale*(entry: Entry): float32 {.inline.} =
  ## Accepts older atlases that omit the sprite density.
  if entry.pixelScale > 0:
    entry.pixelScale
  else:
    1.0'f

proc logicalSize*(entry: Entry): Vec2 {.inline.} =
  ## Returns the original layout size even at fractional raster densities.
  if entry.logicalWidth > 0 and entry.logicalHeight > 0:
    return vec2(entry.logicalWidth, entry.logicalHeight)
  vec2(entry.width.float32, entry.height.float32) / entry.rasterScale

proc checkScale(scale: float32) =
  ## Rejects invalid densities before allocating images.
  if scale <= 0 or scale.classify != fcNormal:
    raise newException(SilkyAtlasError, "Expected a finite positive scale")

proc newAtlasSources*(size, margin: int): AtlasSources =
  ## Sets the atlas side at 1x and retains sources across zoom levels.
  if margin < 0 or size < 16 or margin > (size - 16) div 2:
    raise newException(SilkyAtlasError, "Atlas cannot fit the white tile")
  AtlasSources(size: size, margin: margin)

proc newAtlasSources*(base: AtlasBuilder, margin: int): AtlasSources =
  ## Starts each build with the same fixed artwork, glyphs and aliases.
  ## Finish packing the base before sharing it with these sources.
  if base == nil:
    raise newException(SilkyAtlasError, "Expected a packed base atlas")
  result = newAtlasSources(base.size, margin)
  result.base = base

proc rasterScale*(fontAtlas: FontAtlas): float32 {.inline.} =
  ## Returns physical glyph density while accepting legacy atlas metadata.
  if fontAtlas.pixelScale > 0:
    fontAtlas.pixelScale
  else:
    1.0'f

proc kerningKey(left, right: Rune): uint64 {.inline.} =
  ## Packs two Unicode scalar values into one table key.
  (uint64(uint32(int32(left))) shl 32) or uint64(uint32(int32(right)))

proc rebuildGlyphLookups*(fontAtlas: FontAtlas) =
  ## Rebuilds runtime Unicode lookup tables from serialized atlas entries.
  fontAtlas.lookup.entries = initTable[Rune, GlyphEntries](
    fontAtlas.entries.len
  )
  fontAtlas.lookup.kerning = initTable[uint64, float32]()

  for glyphStr, entries in fontAtlas.entries:
    if glyphStr.len == 0:
      continue
    let left = glyphStr.runeAt(0)
    fontAtlas.lookup.entries[left] = GlyphEntries(entries: entries)
    if entries.len == 0:
      continue
    for rightStr, adjustment in entries[0].kerning:
      if rightStr.len == 0:
        continue
      let right = rightStr.runeAt(0)
      fontAtlas.lookup.kerning[kerningKey(left, right)] = adjustment

proc rebuildGlyphLookups*(atlas: SilkyAtlas) =
  ## Rebuilds runtime text lookup tables for every font in an atlas.
  for fontAtlas in atlas.fonts.mvalues:
    fontAtlas.rebuildGlyphLookups()

proc glyphAdvance(
  font: FontAtlas,
  typeface: Typeface,
  rune: Rune
): float32 =
  ## Keeps fallback glyphs on the same grid without widening combining marks.
  result = typeface.getAdvance(rune) * (font.size / typeface.scale)
  if font.lookup.columnWidth > 0 and result != 0:
    result = font.lookup.columnWidth

proc measureGlyph(font: FontAtlas, rune: Rune): GlyphEntries =
  ## Measures missing glyphs without rasterizing offscreen text.
  let typeface = font.lookup.typeface
  if typeface == nil or rune.int < 32 or rune.int == 127 or
    typeface.fallbackTypeface(rune) == nil:
      return nil
  result = GlyphEntries(
    entries: @[LetterEntry(advance: font.glyphAdvance(typeface, rune))],
    pending: true
  )
  font.lookup.entries[rune] = result

proc resolveGlyph(font: FontAtlas, rune: Rune): GlyphEntries {.inline.} =
  ## Returns cached metrics or measures a new character on first use.
  result = font.lookup.entries.getOrDefault(rune)
  if result == nil:
    result = font.measureGlyph(rune)

proc selectVariant(
  font: FontAtlas,
  glyph: GlyphEntries,
  variant: int,
  entry: var ptr LetterEntry
): bool {.inline.} =
  ## Falls back to the first question mark variant for unsupported runes.
  if glyph != nil and glyph.entries.len > 0:
    entry = unsafeAddr glyph.entries[min(variant, glyph.entries.high)]
    return true
  let fallback = font.lookup.entries.getOrDefault(Rune('?'))
  if fallback != nil and fallback.entries.len > 0:
    entry = unsafeAddr fallback.entries[0]
    return true

proc lookupLetter*(
  fontAtlas: FontAtlas,
  rune: Rune,
  variant: int,
  entry: var ptr LetterEntry
): bool {.inline.} =
  ## Returns layout metrics even before a dynamic glyph has been drawn.
  ## Use the builder overload when texture coordinates are needed.
  fontAtlas.selectVariant(fontAtlas.resolveGlyph(rune), variant, entry)

proc lookupKerning*(fontAtlas: FontAtlas, left, right: Rune): float32 {.inline.} =
  ## Caches only pairs encountered in text for fonts with a live typeface.
  const MaxCachedPairs = 8192
  let
    key = kerningKey(left, right)
    typeface = fontAtlas.lookup.typeface
  if typeface == nil:
    return fontAtlas.lookup.kerning.getOrDefault(key)
  if fontAtlas.lookup.columnWidth > 0:
    return 0
  fontAtlas.lookup.kerning.withValue(key, value):
    return value[]
  result = typeface.getKerningAdjustment(left, right) *
    (fontAtlas.size / typeface.scale)
  if fontAtlas.lookup.kerning.len < MaxCachedPairs:
    fontAtlas.lookup.kerning[key] = result

proc newAtlasBuilder*(size, margin: int): AtlasBuilder =
  ## Generate a pixel atlas from the given directories.
  let
    atlasImage = newImage(size, size)
    atlas = SilkyAtlas(size: size)
    allocator = newSkylineAllocator(size, margin)

  # Always add a pure white square to the atlas.
  let whiteTile = newImage(16, 16)
  whiteTile.fill(color(1, 1, 1, 1))
  let allocation = allocator.allocate(whiteTile.width, whiteTile.height)
  if allocation.success:
    atlasImage.draw(whiteTile, translate(vec2(allocation.x.float32, allocation.y.float32)), OverwriteBlend)
    atlas.entries[WhiteTileKey] = Entry(
      x: allocation.x,
      y: allocation.y,
      width: whiteTile.width,
      height: whiteTile.height
    )

  result = AtlasBuilder(
    size: size,
    margin: margin,
    allocator: allocator,
    atlasImage: atlasImage,
    atlas: atlas
  )

proc addPngChunk(buffer: var string, chunkType, chunkData: string) =
  ## Appends one PNG chunk to the output buffer.
  buffer.addUint32(chunkData.len.uint32.swap())
  buffer.add(chunkType)
  buffer.add(chunkData)
  let chunkStart = buffer.len - (chunkData.len + 4)
  buffer.addUint32(crc32(
    buffer[chunkStart].addr,
    chunkData.len + 4
  ).swap())

proc validatePngSignature(data: string) =
  ## Validates PNG magic bytes.
  if data.len < 8:
    raise newException(SilkyAtlasError, "Invalid PNG data: missing signature")
  let signature = cast[array[8, uint8]](data.readUint64(0))
  if signature != pngSignature:
    raise newException(SilkyAtlasError, "Invalid PNG data: bad signature")

proc eachPngChunk(
  data: string,
  fn: proc(chunkType, chunkData: string, chunkStart, nextStart: int): bool
) =
  ## Iterates PNG chunks and validates chunk bounds and CRC.
  validatePngSignature(data)
  var pos = 8
  while pos < data.len:
    if pos + 8 > data.len:
      raise newException(SilkyAtlasError, "Invalid PNG data: truncated chunk header")
    let
      chunkLen = data.readUint32(pos).swap().int
      chunkType = data.readStr(pos + 4, 4)
      chunkDataStart = pos + 8
      chunkDataEnd = chunkDataStart + chunkLen
      crcStart = chunkDataEnd
      nextStart = crcStart + 4
    if chunkLen < 0:
      raise newException(SilkyAtlasError, "Invalid PNG data: negative chunk size")
    if nextStart > data.len:
      raise newException(SilkyAtlasError, "Invalid PNG data: truncated chunk data")
    let expected = crc32(data[pos + 4].addr, chunkLen + 4)
    let found = data.readUint32(crcStart).swap()
    if expected != found:
      raise newException(SilkyAtlasError, "Invalid PNG data: CRC mismatch")
    let chunkData = data.readStr(chunkDataStart, chunkLen)
    let stop = fn(chunkType, chunkData, pos, nextStart)
    if stop:
      return
    pos = nextStart
  raise newException(SilkyAtlasError, "Invalid PNG data: missing IEND")

proc embedAtlasJsonInPng*(pngData, atlasJson: string): string =
  ## Embeds atlas JSON in a custom PNG ancillary chunk.
  var iendStart = -1
  eachPngChunk(
    pngData,
    proc(chunkType, chunkData: string, chunkStart, nextStart: int): bool =
      if chunkType == "IEND":
        iendStart = chunkStart
        return true
      false
  )
  if iendStart < 0:
    raise newException(SilkyAtlasError, "Invalid PNG data: missing IEND")
  result = newStringOfCap(pngData.len + atlasJson.len + 12)
  result.add(pngData[0 ..< iendStart])
  result.addPngChunk(AtlasJsonChunkType, atlasJson)
  result.add(pngData[iendStart .. ^1])

proc extractAtlasJsonFromPng*(pngData: string): string =
  ## Extracts embedded atlas JSON from a PNG custom chunk.
  var
    atlasJson = ""
    found = false
    seenIend = false
  eachPngChunk(
    pngData,
    proc(chunkType, chunkData: string, chunkStart, nextStart: int): bool =
      if chunkType == AtlasJsonChunkType:
        atlasJson = chunkData
        found = true
      if chunkType == "IEND":
        seenIend = true
        return true
      false
  )
  if not seenIend:
    raise newException(SilkyAtlasError, "Invalid PNG data: missing IEND")
  if not found:
    raise newException(
      SilkyAtlasError,
      "Atlas PNG is missing embedded JSON metadata"
    )
  result = atlasJson

proc readAtlasFromPng*(path: string): SilkyAtlas =
  ## Reads and decodes the atlas JSON embedded in an atlas PNG file.
  try:
    result = extractAtlasJsonFromPng(readFile(path)).fromJson(SilkyAtlas)
    result.rebuildGlyphLookups()
  except IOError as e:
    raise newException(SilkyAtlasError, e.msg, e)

proc readAtlas*(
  path: string
): tuple[atlas: SilkyAtlas, image: Image] =
  ## Reads atlas metadata and image from one PNG file read.
  try:
    let pngData = readFile(path)
    result.atlas = extractAtlasJsonFromPng(pngData).fromJson(SilkyAtlas)
    result.atlas.rebuildGlyphLookups()
    result.image = decodePng(pngData).convertToImage()
  except IOError as e:
    raise newException(SilkyAtlasError, e.msg, e)

proc writePng*(path, json: string, image: Image) =
  ## Writes a PNG with embedded atlas JSON metadata.
  let dir = path.splitPath().head
  if dir.len > 0:
    createDir(dir)
  let encoded = image.encodeImage(PngFormat)
  let withMetadata = embedAtlasJsonInPng(encoded, json)
  try:
    writeFile(path, withMetadata)
  except IOError as e:
    raise newException(SilkyAtlasError, e.msg, e)

proc markOccupiedEntry(builder: AtlasBuilder, x, y, width, height: int) =
  ## Mark a drawn sprite rect as used in the skyline (with margin).
  let
    m = builder.margin
    px = max(x - m, 0)
    py = max(y - m, 0)
    pw = width + m * 2
    ph = height + m * 2
  builder.allocator.markRegion(px, py, pw, ph)

proc checkAtlasPixels(image: Image, size: int) =
  ## Rejects an incomplete square before copying a packed pixel buffer.
  if image == nil or size <= 0 or image.width != size or
    image.height != size or image.data.len div size < size:
      raise newException(
        SilkyAtlasError,
        "Expected a square atlas with complete pixel data."
      )

proc newAtlasBuilderFromAtlas*(
  atlas: SilkyAtlas,
  image: Image,
  margin = 1
): AtlasBuilder =
  ## Live builder seeded from a loaded atlas image and entries.
  if atlas == nil or image == nil:
    raise newException(SilkyAtlasError, "Expected atlas metadata and pixels.")
  image.checkAtlasPixels(image.width)
  result = AtlasBuilder(
    size: image.width,
    margin: margin,
    allocator: newSkylineAllocator(image.width, margin),
    atlasImage: image,
    atlas: atlas
  )
  result.atlas.size = image.width
  var
    density = 0.0'f
    mixed = false

  proc includeScale(scale: float32) =
    ## Mixed densities require repacking even on the first frame.
    if density == 0:
      density = scale
    elif density != scale:
      mixed = true

  for name, entry in atlas.entries:
    if name != WhiteTileKey:
      includeScale(entry.rasterScale)
    result.markOccupiedEntry(entry.x, entry.y, entry.width, entry.height)
  for fontAtlas in atlas.fonts.values:
    includeScale(fontAtlas.rasterScale)
    for variants in fontAtlas.entries.values:
      for letter in variants:
        let
          w = round(letter.boundsWidth * fontAtlas.rasterScale).int
          h = round(letter.boundsHeight * fontAtlas.rasterScale).int
        if w > 0 and h > 0:
          result.markOccupiedEntry(letter.x, letter.y, w, h)
  result.mixedDensity = mixed
  if not mixed and density > 0:
    result.pixelScale = density

proc growAtlas*(builder: AtlasBuilder, newSize: int) =
  ## Enlarge the atlas image and free the new border for packing.
  if newSize <= builder.size:
    return
  builder.atlasImage.checkAtlasPixels(builder.size)
  let
    oldImage = builder.atlasImage
    image = newImage(newSize, newSize)
  for y in 0 ..< builder.size:
    copyMem(
      image.data[y * newSize].addr,
      oldImage.data[y * builder.size].addr,
      builder.size * sizeof(ColorRGBX)
    )
  builder.atlasImage = image
  builder.size = newSize
  builder.atlas.size = newSize
  builder.allocator.grow(newSize)

proc allocate(builder: AtlasBuilder, width, height: int): AllocationResult =
  ## Grows live atlases without moving any previously packed entries.
  result = builder.allocator.allocate(width, height)
  if not result.success and builder.sources != nil:
    # Leave a strip wide enough for the next entry without doubling large art.
    let
      padding = builder.margin * 2
      growth =
        if builder.sources.base == nil:
          builder.size
        else:
          builder.size div 4
      size = max(
        builder.size + max(growth, min(width, height) + padding),
        max(width, height) + padding
      )
    builder.growAtlas(size)
    result = builder.allocator.allocate(width, height)

proc packImage(
  builder: AtlasBuilder,
  name: string,
  image: Image,
  pixelScale: float32,
  logicalSize: Vec2
): bool =
  ## Packs physical pixels and their corresponding logical dimensions.
  let allocation = builder.allocate(image.width, image.height)
  if not allocation.success:
    return false
  builder.atlasImage.draw(
    image,
    translate(vec2(allocation.x.float32, allocation.y.float32)),
    OverwriteBlend
  )
  builder.atlas.vectors.del(name)
  builder.atlas.entries[name] = Entry(
    x: allocation.x,
    y: allocation.y,
    width: image.width,
    height: image.height,
    pixelScale: pixelScale,
    logicalWidth: logicalSize.x,
    logicalHeight: logicalSize.y
  )
  true

proc addImage*(
  builder: AtlasBuilder,
  name: string,
  image: Image,
  pixelScale: int | float32 = 1
): bool =
  ## Packs an existing raster at its native density, returning false if full.
  checkScale(pixelScale.float32)
  let size = vec2(image.width.float32, image.height.float32)
  builder.packImage(name, image, pixelScale.float32, size / pixelScale.float32)

proc addImage*(
  sources: AtlasSources,
  name: string,
  image: Image,
  pixelScale: int | float32 = 1
) =
  ## Keeps a bitmap at its original density for future zoom levels.
  checkScale(pixelScale.float32)
  let size = vec2(image.width.float32, image.height.float32)
  sources.sprites[name] = SpriteSource(
    image: image,
    size: size / pixelScale.float32
  )

proc addSvg*(sources: AtlasSources, name, data: string, size = vec2(0)) =
  ## Uses the vector's own dimensions unless a logical size is supplied.
  sources.sprites[name] = SpriteSource(svg: data, size: size)

proc packSprite(
  builder: AtlasBuilder,
  name: string,
  source: SpriteSource,
  pixelScale: float32
): bool =
  ## Rasterizes vectors directly or resamples a bitmap from its original.
  try:
    var
      size = source.size
      image = source.image
      vector: Svg
    if image == nil and size == vec2(0):
      vector = parseSvg(source.svg)
      size = vec2(vector.width.float32, vector.height.float32)
    if size.x <= 0 or size.y <= 0:
      raise newException(SilkyAtlasError, "Invalid dimensions for " & name)
    let
      width = max(1, round(size.x * pixelScale).int)
      height = max(1, round(size.y * pixelScale).int)
    if image == nil:
      if vector == nil or width != vector.width or height != vector.height:
        vector = parseSvg(source.svg, width, height)
      image = newImage(vector)
    elif width != image.width or height != image.height:
      image = image.resize(width, height)
    result = builder.packImage(name, image, pixelScale, size)
    if result and vector != nil:
      builder.atlas.vectors[name] = source.svg
  except PixieError as error:
    raise newException(
      SilkyAtlasError,
      "Could not rasterize " & name & ". " & error.msg,
      error
    )

proc addSvg*(
  builder: AtlasBuilder,
  name, data: string,
  pixelScale: float32 = 1
): bool =
  ## Rasterizes SVG markup at the requested density, returning false if full.
  checkScale(pixelScale)
  builder.packSprite(name, SpriteSource(svg: data), pixelScale)

proc addDir*(
  builder: AtlasBuilder | AtlasSources,
  path: string,
  removePrefix: string = "",
  pixelScale: int | float32 = 1
) =
  ## Loads PNG and SVG sprites, preferring SVG when both share a key.
  checkScale(pixelScale.float32)
  let prefix = removePrefix.replace("\\", "/")
  for file in walkDir(path):
    let vector = file.path.endsWith(".svg")
    if file.kind notin {pcFile, pcLinkToFile}:
      continue
    if not vector:
      if not file.path.endsWith(".png") or
        fileExists(file.path.changeFileExt("svg")):
          continue
    var
      key = file.path.replace("\\", "/")
      packed = true
    key.removePrefix(prefix)
    key.setLen(key.len - 4)
    try:
      if vector:
        let data = readFile(file.path)
        when builder is AtlasSources:
          builder.addSvg(key, data)
        else:
          packed = builder.addSvg(key, data, pixelScale.float32)
      else:
        let image = readImage(file.path)
        when builder is AtlasSources:
          builder.addImage(key, image, pixelScale)
        else:
          packed = builder.addImage(key, image, pixelScale)
    except IOError, PixieError:
      raise newException(
        SilkyAtlasError,
        "Could not load " & file.path & ". " & getCurrentExceptionMsg(),
        getCurrentException()
      )
    if not packed:
      raise newException(SilkyAtlasError, "Atlas is full loading " & file.path)

proc addDirRecursive*(
  builder: AtlasBuilder | AtlasSources,
  path: string,
  removePrefix: string = "",
  pixelScale: int | float32 = 1
) =
  ## Adds all images in the given directory and its subdirectories.
  builder.addDir(path, removePrefix, pixelScale)
  for entry in walkDir(path):
    if entry.kind == pcDir:
      builder.addDirRecursive(entry.path, removePrefix, pixelScale)

proc finiteBounds(bounds: Rect): Rect =
  ## Glyphs with no outline (such as space) compute to infinite/NaN bounds,
  ## which poison the layout math later, so treat them as empty instead.
  const Finite = {fcNormal, fcSubnormal, fcZero, fcNegZero}
  if bounds.x.classify in Finite and bounds.y.classify in Finite and
    bounds.w.classify in Finite and bounds.h.classify in Finite:
    bounds
  else:
    rect(0, 0, 0, 0)

proc markGlyph(builder: AtlasBuilder, area: AllocationResult) =
  ## Combines this frame's new glyphs into a single texture update.
  let old = builder.glyphUpdate
  if not old.success:
    builder.glyphUpdate = area
    return
  let
    x = min(old.x, area.x)
    y = min(old.y, area.y)
  builder.glyphUpdate = AllocationResult(
    success: true,
    x: x,
    y: y,
    width: max(old.x + old.width, area.x + area.width) - x,
    height: max(old.y + old.height, area.y + area.height) - y
  )

proc takeGlyphUpdate*(builder: AtlasBuilder): AllocationResult =
  ## Consumes the region to upload before drawing the current frame.
  if builder != nil:
    result = builder.glyphUpdate
    builder.glyphUpdate = AllocationResult()

proc packGlyph(
  builder: AtlasBuilder,
  font: FontAtlas,
  typeface: Typeface,
  rune: Rune,
  advance: float32,
  track: bool
): seq[LetterEntry] =
  ## Packs all physical variants of a glyph at the current density.
  let
    density = font.rasterScale
    numVariants = max(1, font.subpixelSteps)
    glyphPath = typeface.getGlyphPath(rune)
    scaleMat = scale(vec2(font.size * density / typeface.scale))
    baseBounds = glyphPath.computeBounds(scaleMat).snapToPixels().finiteBounds()
  result = newSeq[LetterEntry](numVariants)
  for variant in 0 ..< numVariants:
    # Shifted outlines may need one more pixel on the right.
    let
      width = baseBounds.w.ceil.int + int(variant > 0 and baseBounds.w > 0)
      height = baseBounds.h.ceil.int
    result[variant] = LetterEntry(
      boundsX: baseBounds.x / density,
      boundsY: baseBounds.y / density,
      boundsWidth: width.float32 / density,
      boundsHeight: height.float32 / density,
      advance: advance
    )
    if width > 0 and height > 0:
      let
        glyphImage = newImage(width, height)
        subpixelOffset = variant.float32 / numVariants.float32
        origin = vec2(-baseBounds.x + subpixelOffset, -baseBounds.y)
      glyphImage.fillPath(
        glyphPath,
        color(1, 1, 1, 1),
        translate(origin) * scaleMat
      )
      let allocation = builder.allocate(glyphImage.width, glyphImage.height)
      if not allocation.success:
        raise newException(
          SilkyAtlasError,
          "Atlas too small for glyph " & $rune & " variant " & $variant
        )
      builder.atlasImage.draw(
        glyphImage,
        translate(vec2(allocation.x.float32, allocation.y.float32)),
        OverwriteBlend
      )
      if track:
        builder.markGlyph(allocation)
      result[variant].x = allocation.x
      result[variant].y = allocation.y

proc lookupLetter*(
  builder: AtlasBuilder,
  font: FontAtlas,
  rune: Rune,
  variant: int,
  entry: var ptr LetterEntry
): bool =
  ## Packs a new glyph on its first draw, preserving all existing UVs.
  let glyph = font.resolveGlyph(rune)
  if builder != nil and glyph != nil and glyph.pending:
    glyph.entries = builder.packGlyph(
      font,
      font.lookup.typeface,
      rune,
      glyph.entries[0].advance,
      true
    )
    glyph.pending = false
    font.entries[$rune] = glyph.entries
  font.selectVariant(glyph, variant, entry)

proc addKerning(font: FontAtlas, typeface: Typeface) =
  ## Stores all pairs only for static atlases without a runtime typeface.
  let logicalScale = font.size / typeface.scale
  for left, entries in font.entries.mpairs:
    let rune = left.runeAt(0)
    for right in font.entries.keys:
      let adjustment = typeface.getKerningAdjustment(rune, right.runeAt(0))
      if adjustment != 0:
        entries[0].kerning[right] = adjustment * logicalScale

proc packFont(
  builder: AtlasBuilder,
  name: string,
  source: FontSource,
  pixelScale: float32
) =
  ## Packs the initial glyphs and metrics for one font style.
  checkScale(pixelScale)
  let
    typeface = source.typeface
    fontAtlas = FontAtlas(
      size: source.size,
      subpixelSteps: source.subpixelSteps,
      pixelScale: pixelScale
    )
    logicalScale = source.size / typeface.scale
  fontAtlas.lineHeight =
    (typeface.ascent - typeface.descent + typeface.lineGap) * logicalScale
  fontAtlas.ascent = typeface.ascent * logicalScale
  fontAtlas.descent = typeface.descent * logicalScale
  fontAtlas.lineGap = typeface.lineGap * logicalScale
  if source.dynamic:
    fontAtlas.lookup.typeface = typeface
  if source.monospace:
    fontAtlas.lookup.columnWidth = typeface.getAdvance(Rune(' ')) * logicalScale
  for glyphStr in source.chars:
    let rune = glyphStr.runeAt(0)
    fontAtlas.entries[glyphStr] = builder.packGlyph(
      fontAtlas,
      typeface,
      rune,
      fontAtlas.glyphAdvance(typeface, rune),
      false
    )
  if not source.dynamic and not source.monospace:
    fontAtlas.addKerning(typeface)
  fontAtlas.rebuildGlyphLookups()
  builder.atlas.fonts[name] = fontAtlas

proc addFont*(
  builder: AtlasBuilder,
  typeface: Typeface,
  name: string,
  size: float32,
  chars: seq[string] = AsciiGlyphs,
  subpixelSteps: int = 0,
  pixelScale: float32 = 1
) =
  ## Rasterizes a font at pixelScale with logical layout metrics.
  let source = FontSource(
    typeface: typeface,
    size: size,
    chars: chars,
    subpixelSteps: subpixelSteps
  )
  builder.packFont(name, source, pixelScale)

proc addFont*(
  builder: AtlasBuilder,
  path: string,
  name: string,
  size: float32,
  chars: seq[string] = AsciiGlyphs,
  subpixelSteps: int = 0,
  pixelScale: float32 = 1
) =
  ## Loads a font file and rasterizes it at the requested pixel density.
  try:
    builder.addFont(
      readTypeface(path), name, size, chars, subpixelSteps, pixelScale
    )
  except PixieError as error:
    raise newException(SilkyAtlasError, "Could not load font: " & error.msg)

proc addFont*(
  sources: AtlasSources,
  typeface: Typeface,
  name: string,
  size: float32,
  chars: seq[string] = AsciiGlyphs,
  subpixelSteps: int = 0,
  dynamic: bool = false,
  monospace: bool = false
) =
  ## Dynamic fonts preload chars and add further glyphs on first draw.
  ## Monospace fonts align all nonzero advances to the space character.
  sources.fonts[name] = FontSource(
    typeface: typeface,
    size: size,
    chars: chars,
    subpixelSteps: subpixelSteps,
    dynamic: dynamic,
    monospace: monospace
  )

proc addFont*(
  sources: AtlasSources,
  path, name: string,
  size: float32,
  chars: seq[string] = AsciiGlyphs,
  subpixelSteps: int = 0,
  dynamic: bool = false,
  monospace: bool = false
) =
  ## Reads a typeface once for use across zoom levels.
  try:
    sources.addFont(
      readTypeface(path),
      name,
      size,
      chars,
      subpixelSteps,
      dynamic,
      monospace
    )
  except PixieError as error:
    raise newException(
      SilkyAtlasError,
      "Could not load font " & path & ". " & error.msg,
      error
    )

proc packedSources(builder: AtlasBuilder): AtlasSources =
  ## Keeps the original packed pixels when no font files are available.
  let
    side = round(builder.size.float32 / builder.pixelScale).int
    packed = SilkyAtlas()
  packed[] = builder.atlas[]
  result = AtlasSources(
    size: side,
    margin: builder.margin,
    packed: packed,
    pixels: builder.atlasImage
  )

proc repackFont(
  builder: AtlasBuilder,
  font: FontAtlas,
  pixels: Image
): FontAtlas =
  ## Resizes each original bitmap glyph independently, preserving advances.
  let
    density = builder.pixelScale
    original = font.rasterScale
  result = FontAtlas(
    size: font.size,
    lineHeight: font.lineHeight,
    ascent: font.ascent,
    descent: font.descent,
    lineGap: font.lineGap,
    subpixelSteps: font.subpixelSteps,
    pixelScale: density
  )
  for name, variants in font.entries:
    var entries: seq[LetterEntry]
    for entry in variants:
      var glyph = entry
      if entry.boundsWidth > 0 and entry.boundsHeight > 0:
        let
          width = max(1, round(entry.boundsWidth * density).int)
          height = max(1, round(entry.boundsHeight * density).int)
          image = pixels.subImage(
            entry.x,
            entry.y,
            round(entry.boundsWidth * original).int,
            round(entry.boundsHeight * original).int
          )
          allocation = builder.allocate(width, height)
        if not allocation.success:
          raise newException(SilkyAtlasError, "Could not pack glyph " & name)
        glyph.x = allocation.x
        glyph.y = allocation.y
        glyph.boundsX = round(entry.boundsX * density) / density
        glyph.boundsY = round(entry.boundsY * density) / density
        glyph.boundsWidth = width.float32 / density
        glyph.boundsHeight = height.float32 / density
        builder.atlasImage.draw(
          image.resize(width, height),
          translate(vec2(glyph.x.float32, glyph.y.float32)),
          OverwriteBlend
        )
      entries.add(glyph)
    result.entries[name] = entries
  result.rebuildGlyphLookups()

proc repack(builder: AtlasBuilder, sources: AtlasSources) =
  ## Uses embedded vectors where available and falls back to original pixels.
  try:
    for name, entry in sources.packed.entries:
      if name == WhiteTileKey or name in sources.sprites:
        continue
      var sprite = SpriteSource(size: entry.logicalSize)
      if name in sources.packed.vectors:
        sprite.svg = sources.packed.vectors[name]
      else:
        sprite.image = sources.pixels.subImage(
          entry.x,
          entry.y,
          entry.width,
          entry.height
        )
      if not builder.packSprite(name, sprite, builder.pixelScale):
        raise newException(SilkyAtlasError, "Could not repack image " & name)
    for name, font in sources.packed.fonts:
      builder.atlas.fonts[name] = builder.repackFont(font, sources.pixels)
  except PixieError as error:
    raise newException(
      SilkyAtlasError,
      "Could not repack atlas. " & error.msg,
      error
    )

proc copyBase(sources: AtlasSources): AtlasBuilder =
  ## Preserves fixed texture coordinates while packing into the free space.
  sources.base.atlasImage.checkAtlasPixels(sources.base.size)
  let
    base = sources.base
    allocator = SkylineAllocator()
    atlas = SilkyAtlas()
    image = newImage(base.size, base.size)
  allocator[] = base.allocator[]
  allocator.margin = sources.margin
  atlas[] = base.atlas[]
  # Mutable glyph coordinates must stay local to the image they address.
  for font in atlas.fonts.mvalues:
    if font.lookup.typeface != nil:
      let local = FontAtlas()
      local[] = font[]
      local.rebuildGlyphLookups()
      font = local
  copyMem(
    image.data[0].addr,
    base.atlasImage.data[0].addr,
    image.data.len * sizeof(ColorRGBX)
  )
  AtlasBuilder(
    size: base.size,
    margin: sources.margin,
    allocator: allocator,
    atlasImage: image,
    atlas: atlas
  )

proc build*(sources: AtlasSources, pixelScale: float32 = 1): AtlasBuilder =
  ## Builds a fresh atlas from the original assets at one framebuffer density.
  checkScale(pixelScale)
  if sources.base != nil:
    result = sources.copyBase()
  else:
    let side = max(
      16 + sources.margin * 2,
      round(sources.size.float32 * pixelScale).int
    )
    result = newAtlasBuilder(side, sources.margin)
  result.sources = sources
  result.pixelScale = pixelScale
  if sources.packed != nil:
    result.repack(sources)
  for name, source in sources.sprites:
    if not result.packSprite(name, source, pixelScale):
      raise newException(SilkyAtlasError, "Failed to pack atlas image " & name)
  for name, font in sources.fonts:
    result.packFont(name, font, pixelScale)

proc needsRebuild*(builder: AtlasBuilder, scale: float32): bool {.inline.} =
  ## Reports when the next frame needs a new raster density.
  builder != nil and (builder.mixedDensity or builder.pixelScale != scale)

proc rebuild*(builder: AtlasBuilder, scale: float32): AtlasBuilder =
  ## Keeps the previous atlas intact until its replacement is ready.
  if builder.sources == nil:
    return builder.packedSources().build(scale)
  builder.ownsSources = false
  builder.sources.build(scale)

proc addRuntimeImage*(builder: AtlasBuilder, name: string, image: Image): bool =
  ## Preserves runtime images at their original resolution for future zooms.
  if builder.sources == nil and builder.pixelScale == 1:
    return builder.addImage(name, image)
  let source = SpriteSource(
    image: image,
    size: vec2(image.width.float32, image.height.float32)
  )
  result = builder.packSprite(name, source, builder.pixelScale)
  if result:
    # Detach on the first runtime edit so other windows keep their own art.
    if builder.sources == nil:
      builder.sources = builder.packedSources()
    elif not builder.ownsSources:
      let local = AtlasSources()
      local[] = builder.sources[]
      builder.sources = local
    builder.ownsSources = true
    builder.sources.sprites[name] = source

proc cropPixels*(
  builder: AtlasBuilder,
  name: string,
  entry: Entry,
  crop: Vec2
): Vec2 =
  ## Maps a crop in original image pixels to the current atlas.
  let pixels = vec2(entry.width.float32, entry.height.float32)
  if crop.x <= 0 or crop.y <= 0:
    return pixels
  if builder == nil or builder.sources == nil:
    return min(crop, pixels)
  let sources = builder.sources
  var original = entry.logicalSize
  if name in sources.sprites:
    let image = sources.sprites[name].image
    if image != nil:
      original = vec2(image.width.float32, image.height.float32)
  elif sources.packed != nil and name in sources.packed.entries:
    let packed = sources.packed.entries[name]
    original = vec2(packed.width.float32, packed.height.float32)
  elif sources.base != nil and name in sources.base.atlas.entries:
    return min(crop, pixels)
  let extent = min(crop / original, vec2(1)) * pixels
  vec2(round(extent.x), round(extent.y))

proc write*(builder: AtlasBuilder, outputPngPath: string) =
  ## Write atlas image and JSON metadata into a single PNG.
  var snapshot = builder.atlas
  for name, font in builder.atlas.fonts:
    if font.lookup.typeface != nil and font.lookup.columnWidth == 0:
      # Packed fonts must retain spacing even without their source typeface.
      if snapshot == builder.atlas:
        snapshot = SilkyAtlas()
        snapshot[] = builder.atlas[]
      let frozen = FontAtlas()
      frozen[] = font[]
      frozen.addKerning(font.lookup.typeface)
      snapshot.fonts[name] = frozen
  writePng(outputPngPath, snapshot.toJson(), builder.atlasImage)
