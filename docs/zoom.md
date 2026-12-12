# Scaling a Silky UI

Load the original assets once so Silky can rasterize the UI at each zoom
level. The examples use Ctrl with plus or minus, or Command on macOS.
The number pad works too.

```nim
let sources = newAtlasSources(1024, 4)
sources.addDir("data/", "data/")
sources.addFont("data/IBMPlexSans-Regular.ttf", "Default", 18)
let sk = newSilky(window, sources)

window.onFrame = proc() =
  sk.handleZoom(window)
  sk.beginUi(window, window.size)
  sk.clearScreen(rgbx(30, 30, 30, 255))
  ui:
    button "Apply":
      echo "Applied"
  sk.endUi()
  window.swapBuffers()
```

For custom zoom controls, set `sk.uiScale` before `beginUi`. Pass
`scale = window.contentScale` to `newSilky` to start at the display density.
The shortcut helper steps by 25 percentage points from 25% to 400%.
Programmatic scales can use other positive values.

At 125%, a 1024-pixel atlas starts at 1280 pixels per side. Silky grows it
if packing requires more room. A scale change repacks the atlas and uploads
the texture before layout. Reuse sprite names across frames since texture
coordinates can change. Layout sizes, mouse coordinates and font metrics
stay in logical units.

## SVG icons and nine-patches

Use an SVG with an integer viewBox for each control state. For example,
`check.off.svg` and `check.on.svg` both use `viewBox="0 0 22 22"`. The
checkbox occupies 22 logical units at every scale. At 150% each state gets
a fresh 33 by 33 pixel image in the atlas. Keep the same viewBox for both
states so changing the selection leaves layout and hit testing unchanged.

Save nine-patch artwork as `button.9patch.svg` with an integer
`viewBox="0 0 33 34"` for a 33 by 34 logical sprite. Silky removes the
file extension and prefers the SVG if a PNG with the same name exists.
Use `sources.addSvg("button.9patch", markup)` for in-memory SVG text.

Keep curved corners inside the border passed to `draw9Patch`. For an
eight-unit border, each corner uses ten texture pixels per side at 125%.
The middle of each edge stretches along its length and the center fills the
remaining space. Glyphs, natural-size sprites and corners use one texture
pixel per framebuffer pixel.

## Loading glyphs on demand

Set `dynamic = true` on a font source to preload printable ASCII and
rasterize other supported characters when they are first drawn.

```nim
sources.addFont("data/IBMPlexSans-Regular.ttf", "Default", 18, dynamic = true)
```

Pass a shorter `chars` list to start with fewer glyphs. Include `"?"` for
missing characters. Use `monospace = true` for code fonts whose fallback
glyphs should match the width of a space. Combining marks with zero
advance keep their original width.

Measuring text only caches its metrics. Silky batches new glyph pixels
into one update before drawing the frame. A zoom starts with the initial
glyphs again. A saved PNG contains only the glyphs packed at save time.

## Sharing one texture with fixed artwork

Pack portraits and other fixed-resolution artwork once. Add the controls
and UI fonts to a set of sources based on that artwork.

```nim
let art = newAtlasBuilder(2048, 4)
if not art.addImage("portrait", readImage("portrait.png")):
  raise newException(SilkyAtlasError, "The portrait needs a larger atlas.")
let sources = newAtlasSources(art, 2)
sources.addSvg("check", readFile("check.svg"), vec2(32))
sources.addFont("Rubik-Regular.ttf", "Default", 18)
let sk = newSilky(window, sources)
```

Treat the packed artwork as read-only. Each zoom starts with its original
pixels and coordinates, then fills the free space with the new controls
and glyphs. There is one GPU texture. The CPU retains the original artwork
for later builds. If a custom renderer caches normalized texture coordinates,
refresh them when `sk.atlas.size` changes.

To replace the game artwork, prepare new sources and call
`sk.setAtlas(sources.build(sk.uiScale))` between frames. For an interface
that needs to keep its baked pixels at all scales, set
`sk.autoScaleAtlas = false`.

## Application-owned renderers

When the game supplies a Silky drawer, build the atlas once with
`let builder = sources.build(scale)`. Initialize the drawer with
`builder.atlasImage` and call `newSilky(window, builder, drawer)`.
Silky keeps the original sources and the initial scale for later zooms.

If the game also owns the GPU texture, pass `externalAtlas = true` with
the drawer. Set `sk.uiScale`, call `sk.refreshAtlas()` and then start
the frame with `sk.beginUiShared(window, size)`. Upload the new `sk.image`
before sampling it, and use the corresponding coordinates in `sk.atlas`.
The host handles uploads for runtime image edits as well.

## Packaged assets

`sources.build(1.25'f).write("atlas.png")` saves an atlas at 125%.
The PNG includes SVG markup, dimensions and font metrics. Loading it with
`newSilky(window, "atlas.png")` can rasterize those vectors again. Bitmap
sprites and baked glyphs are resampled from their original pixels on each
scale change. Use the source-based constructor with the original typeface
for sharp text at higher zoom levels.
