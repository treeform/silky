import
  std/[importutils, math, os, strutils],
  bumpy, pixie, pixie/fileformats/svg, vmath,
  silky

const
  Patch = "button.9patch"
  Artwork = """<svg viewBox="0 0 33 34">
    <rect width="33" height="34" rx="6" fill="#123456"/>
    <circle cx="8" cy="7" r="1.5" fill="#ffffff"/>
  </svg>"""
  FontPath = "tests/data/IBMPlexSans-Regular.ttf"

proc close(a, b: float32): bool =
  ## Allows for single precision coordinates on the framebuffer.
  abs(a - b) < 0.001'f

proc fixture(builder: AtlasBuilder, scale: float32): Silky =
  ## Queues native drawer vertices without requiring a desktop window.
  privateAccess(Silky)
  result = Silky(
    builder: builder,
    atlas: builder.atlas,
    image: builder.atlasImage,
    uiScale: scale,
    inFrame: true
  )
  new(result.drawer)
  result.pushLayout(vec2(0), vec2(500))
  result.pushClipRect(rect(0, 0, 500, 500))

proc checkQuads(sk: Silky, patch = false) =
  ## Checks one texel per pixel on every fixed axis of each quad.
  let vertices = sk.drawer.layers[NormalLayer]
  doAssert vertices.len > 0
  if patch:
    doAssert vertices.len == 54
  for vertex in vertices:
    let pixel = vertex.pos * sk.uiScale
    doAssert close(pixel.x, round(pixel.x)) and close(pixel.y, round(pixel.y))
    doAssert close(vertex.uv.x, round(vertex.uv.x))
    doAssert close(vertex.uv.y, round(vertex.uv.y))
  for i in countup(0, vertices.high, 6):
    let
      dest = (vertices[i + 2].pos - vertices[i].pos) * sk.uiScale
      source = vertices[i + 2].uv - vertices[i].uv
    if not patch or i div 6 in [0, 1, 2, 3, 5, 6]:
      doAssert close(dest.x, source.x)
    if not patch or i div 6 in [0, 1, 2, 3, 4, 7]:
      doAssert close(dest.y, source.y)
  sk.clear()

proc checkPatch(builder: AtlasBuilder, scale: float32) =
  ## Compares every packed texel with direct SVG rasterization at this scale.
  let
    entry = builder.atlas.entries[Patch]
    width = round(33 * scale).int
    height = round(34 * scale).int
    expected = newImage(parseSvg(Artwork, width, height))
  doAssert entry.width == width and entry.height == height
  doAssert entry.logicalSize == vec2(33, 34)
  doAssert entry.pixelScale == scale
  for y in 0 ..< height:
    for x in 0 ..< width:
      doAssert builder.atlasImage[entry.x + x, entry.y + y] == expected[x, y]

proc checkSkin(directory: string) =
  ## Checks that every shipped sprite is vector artwork and draws at 1:1.
  let sources = newAtlasSources(1024, 4)
  var count = 0
  for path in walkDirRec(directory):
    let ext = path.splitFile.ext.toLowerAscii
    doAssert ext != ".png", "Unexpected bitmap in skin " & path
    if ext == ".svg":
      let markup = readFile(path).toLowerAscii
      doAssert "<image" notin markup and "data:image" notin markup, path
      inc count
  doAssert count > 0, directory
  sources.addDirRecursive(directory, directory & DirSep)
  let
    builder = sources.build(1.25'f)
    sk = fixture(builder, 1.25'f)
  doAssert builder.atlas.entries.len == count + 1, directory
  for name, entry in builder.atlas.entries:
    if name == WhiteTileKey:
      continue
    let label = directory / name
    doAssert entry.pixelScale == sk.uiScale, label
    var visible = false
    for y in entry.y ..< entry.y + entry.height:
      for x in entry.x ..< entry.x + entry.width:
        if builder.atlasImage[x, y].a > 0:
          visible = true
          break
      if visible:
        break
    doAssert visible, "Empty sprite " & label
    sk.drawImage(name, vec2(12.23, 8.5))
    sk.checkQuads()

block:
  echo "Testing vector controls and icons in all bundled skins"
  checkSkin("tests/data")
  for kind, path in walkDir("examples"):
    if kind == pcDir and dirExists(path / "data"):
      checkSkin(path / "data")

block:
  echo "Testing native atlas zoom, including subpixel glyphs and live images"
  let
    sources = newAtlasSources(256, 1)
    origin = vec2(13.33, 19.71)
    icon = newImage(19, 13)
  icon.fill(rgbx(199, 150, 77, 255))
  sources.addSvg(Patch, Artwork)
  sources.addImage("icon", icon)
  sources.addFont(FontPath, "Default", 18, @["A", "V"], subpixelSteps = 3)
  var builder = sources.build()
  let initial = builder.atlasImage
  doAssert builder.addRuntimeImage("runtime", newImage(11, 7))
  doAssert "runtime" notin sources.build().atlas.entries
  for i in 1 .. 16:
    let scale = i.float32 / 4
    doAssert builder.needsRebuild(scale)
    builder = builder.rebuild(scale)
    doAssert not builder.needsRebuild(scale)
    doAssert builder.size == (256 * scale).int
    doAssert builder.atlasImage.width == builder.size
    doAssert builder.atlasImage.height == builder.size
    doAssert builder.atlas.fonts["Default"].pixelScale == scale
    builder.checkPatch(scale)
    let sk = fixture(builder, scale)
    doAssert sk.getImageSize("icon") == vec2(19, 13)
    doAssert sk.getImageSize("runtime") == vec2(11, 7)
    doAssert sk.getImageSize(Patch) == vec2(33, 34)
    sk.drawImage("icon", origin)
    sk.drawImage("runtime", origin)
    sk.drawImage(Patch, origin)
    discard sk.drawText("Default", "AV", origin, rgbx(255, 255, 255, 255))
    sk.checkQuads()
    sk.draw9Patch(Patch, 3, 7, 5, 8, origin, vec2(125.4, 60.2))
    sk.checkQuads(patch = true)
  builder = builder.rebuild(1)
  builder.checkPatch(1)
  doAssert builder.size == initial.width
  doAssert builder.atlasImage != initial
  doAssert builder.atlas.entries["runtime"].width == 11

block:
  echo "Testing runtime art added before a dense atlas changes scale"
  let
    base = newAtlasBuilder(128, 2)
    icon = newImage(7, 5)
    crop = vec2(3, 2)
  icon[2, 1] = rgbx(200, 100, 50, 255)
  doAssert base.addImage("dense", newImage(32, 32), pixelScale = 2)
  let
    fixed = newAtlasSources(base, 2).build(1.25'f)
    dense = fixed.atlas.entries["dense"]
  doAssert fixed.cropPixels("dense", dense, crop) == crop
  let live = newAtlasBuilderFromAtlas(base.atlas, base.atlasImage)
  doAssert live.addRuntimeImage("icon", icon)
  let packed = live.atlas.entries["icon"]
  doAssert live.cropPixels("icon", packed, crop) == crop * 2
  let
    restored = live.rebuild(1)
    entry = restored.atlas.entries["icon"]
  doAssert entry.width == icon.width and entry.height == icon.height
  for y in 0 ..< icon.height:
    for x in 0 ..< icon.width:
      doAssert restored.atlasImage[entry.x + x, entry.y + y] == icon[x, y]
  doAssert live.addRuntimeImage("later", icon)
  doAssert "later" notin restored.rebuild(2).atlas.entries

block:
  echo "Testing malformed atlas images are rejected before copying"
  let
    base = newAtlasBuilder(64, 2)
    sources = newAtlasSources(base, 2)
  for image in [newImage(64, 32), newImage(32, 64)]:
    var rejected = false
    try:
      discard newAtlasBuilderFromAtlas(base.atlas, image)
    except SilkyAtlasError:
      rejected = true
    doAssert rejected
  base.atlasImage.data.setLen(1)
  var rejected = false
  try:
    discard sources.build()
  except SilkyAtlasError:
    rejected = true
  doAssert rejected
  rejected = false
  try:
    base.growAtlas(128)
  except SilkyAtlasError:
    rejected = true
  doAssert rejected

block:
  echo "Testing fixed artwork alongside zoomable controls and text"
  let
    base = newAtlasBuilder(96, 2)
    icon = newImage(19, 13)
  icon.fill(rgbx(43, 121, 203, 255))
  doAssert base.addImage("icon", icon)
  base.atlas.entries["alias"] = base.atlas.entries["icon"]
  base.addFont(FontPath, "WorldName", 16, @["A"])
  let
    pixels = base.atlasImage.data
    sprite = base.atlas.entries["icon"]
    letter = base.atlas.fonts["WorldName"].entries["A"][0]
    sources = newAtlasSources(base, 2)
  sources.addSvg(Patch, Artwork)
  sources.addSvg("large", Artwork, vec2(54, 60))
  sources.addFont(FontPath, "Default", 18, @["A"])
  var builder = sources.build()
  let initialSize = builder.size
  for scale in [1.0'f, 1.25'f, 4.0'f, 0.5'f, 1.0'f]:
    if scale != builder.atlas.fonts["Default"].pixelScale:
      doAssert builder.needsRebuild(scale)
      builder = builder.rebuild(scale)
    doAssert not builder.needsRebuild(scale)
    if scale == 4:
      doAssert builder.size > initialSize
    let atlas = builder.atlas
    doAssert atlas.entries["icon"] == sprite
    doAssert atlas.entries["alias"] == sprite
    doAssert atlas.fonts["WorldName"].pixelScale == 1
    doAssert atlas.fonts["WorldName"].entries["A"][0] == letter
    doAssert atlas.fonts["Default"].pixelScale == scale
    doAssert atlas.entries["large"].logicalSize == vec2(54, 60)
    doAssert atlas.entries["large"].width == round(54 * scale).int
    doAssert atlas.entries["large"].height == round(60 * scale).int
    builder.checkPatch(scale)

    var occupied = newSeq[bool](atlas.size * atlas.size)
    proc checkRegion(area: Entry, fixed: bool) =
      ## Checks unique atlas coverage and the original fixed pixels.
      for y in area.y ..< area.y + area.height:
        for x in area.x ..< area.x + area.width:
          let index = y * atlas.size + x
          doAssert not occupied[index]
          occupied[index] = true
          if fixed:
            doAssert builder.atlasImage[x, y] == pixels[y * base.size + x]

    checkRegion(sprite, true)
    checkRegion(atlas.entries[WhiteTileKey], true)
    checkRegion(atlas.entries[Patch], false)
    checkRegion(atlas.entries["large"], false)
    for name, font in atlas.fonts:
      let glyph = font.entries["A"][0]
      checkRegion(Entry(
        x: glyph.x,
        y: glyph.y,
        width: round(glyph.boundsWidth * font.pixelScale).int,
        height: round(glyph.boundsHeight * font.pixelScale).int
      ), name == "WorldName")
  doAssert builder.size == initialSize
  doAssert base.atlas.size == 96 and base.atlasImage.data == pixels
  doAssert Patch notin base.atlas.entries and "Default" notin base.atlas.fonts

block:
  echo "Testing thin nine-patch centers at small scales"
  let sources = newAtlasSources(128, 1)
  sources.addSvg("bar", """<svg viewBox="0 0 33 13">
    <rect width="33" height="13" fill="#ff0000"/>
  </svg>""")
  for scale in [0.25'f, 0.75'f, 1.25'f, 1.4'f]:
    let
      builder = sources.build(scale)
      sk = fixture(builder, scale)
      size = vec2(111, 13)
    sk.draw9Patch("bar", 6, vec2(0), size)
    let vertices = sk.drawer.layers[NormalLayer]
    var area = 0.0'f
    for i in countup(0, vertices.high, 6):
      let extent = (vertices[i + 2].pos - vertices[i].pos) * scale
      area += extent.x * extent.y
    doAssert close(area, round(size.x * scale) * round(size.y * scale))

block:
  echo "Testing SVG preference, nested keys and saved fractional dimensions"
  const Dir = "tests/dist/zoom/"
  createDir(Dir & "skin")
  writeFile(Dir & "skin/" & Patch & ".svg", Artwork)
  newImage(1, 1).writeFile(Dir & "skin/" & Patch & ".png")
  let
    sources = newAtlasSources(128, 1)
    packed = newAtlasBuilder(128, 1)
  sources.addDirRecursive(Dir & "skin", Dir)
  packed.addDir(Dir & "skin/", Dir & "skin/", pixelScale = 1.25'f)
  packed.checkPatch(1.25'f)
  doAssert sources.build(1.25'f).atlas.entries["skin/" & Patch].width == 41
  packed.addFont(
    FontPath,
    "Default",
    18,
    @["A", "V", " "],
    pixelScale = 1.25'f
  )
  doAssert packed.addImage("legacy", newImage(16, 8))
  packed.write(Dir & "packed.png")
  let entry = readAtlasFromPng(Dir & "packed.png").entries[Patch]
  doAssert entry.logicalSize == vec2(33, 34)
  doAssert entry.rasterScale == 1.25'f

  echo "Testing a prepacked atlas after multiple zooms"
  let
    loaded = readAtlas(Dir & "packed.png")
    original = loaded.atlas.fonts["Default"]
  var builder = newAtlasBuilderFromAtlas(loaded.atlas, loaded.image)
  doAssert builder.needsRebuild(1.0'f)
  for scale in [2.0'f, 0.75'f, 1.25'f]:
    doAssert builder.needsRebuild(scale)
    builder = builder.rebuild(scale)
    builder.checkPatch(scale)
    let sprite = builder.atlas.entries["legacy"]
    doAssert sprite.width == round(16 * scale).int
    doAssert builder.cropPixels("legacy", sprite, vec2(8, 4)) ==
      vec2(8, 4) * scale
    let
      sk = fixture(builder, scale)
      current = sk.atlas.fonts["Default"]
    doAssert current.pixelScale == scale
    doAssert current.lineHeight == original.lineHeight
    doAssert current.entries["A"][0].advance == original.entries["A"][0].advance
    sk.drawImage("legacy", vec2(0))
    discard sk.drawText("Default", "A V", vec2(0), rgbx(255, 255, 255, 255))
    sk.checkQuads()

block:
  echo "Testing a host-managed atlas without a Silky GPU device"
  privateAccess(Silky)
  let sources = newAtlasSources(128, 2)
  sources.addSvg(Patch, Artwork)
  let
    initial = sources.build(1.25'f)
    sk = Silky(externalAtlas: true, uiScale: initial.rasterScale)
  sk.setAtlas(initial)
  sk.refreshAtlas()
  doAssert sk.builder == initial
  sk.uiScale = 2
  sk.refreshAtlas()
  doAssert sk.image == sk.builder.atlasImage
  doAssert sk.atlas == sk.builder.atlas
  doAssert sk.image != initial.atlasImage
  sk.builder.checkPatch(2)
  sk.addAtlasImage("portrait", newImage(16, 16))
  sk.uiScale = 1
  sk.refreshAtlas()
  doAssert "portrait" in sk.atlas.entries
  sk.builder.checkPatch(1)

block:
  echo "Testing invalid zoom and malformed vector sources"
  let sources = newAtlasSources(64, 1)
  for scale in [0.0'f, -1.0'f, NaN.float32, Inf.float32]:
    var rejected = false
    try:
      discard sources.build(scale)
    except SilkyAtlasError:
      rejected = true
    doAssert rejected
  sources.addSvg("bad", "<svg/>")
  var invalid = false
  try:
    discard sources.build()
  except SilkyAtlasError:
    invalid = true
  doAssert invalid

echo "All atlas zoom tests passed."
