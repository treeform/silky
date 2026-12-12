## Exercises sampling through the CPU triangle rasterizer without opening a window.
include ../src/silky/drawers/cpu

let
  drawer = Drawer(framebuffer: newImage(8, 4))
  atlas = newImage(1, 1)
  image = newImage(2, 1)
  nearest = drawer.allocateTexture(2, 1, nearest = true)
  linear = drawer.allocateTexture(2, 1)
  red = rgbx(255, 0, 0, 255)
  blue = rgbx(0, 0, 255, 255)

image[0, 0] = red
image[1, 0] = blue
drawer.uploadTextureRows(nearest, image, 0, 1)
drawer.uploadTextureRows(linear, image, 0, 1)

proc vertex(x, y: float32, texture: uint32): DrawerVertex =
  DrawerVertex(pos: vec2(x, y), uv: vec2(0.75, 0.5), color: rgbx(255, 255, 255, 255),
    clipSize: vec2(8, 4), maskUv: vec2(-1), texture: texture)

drawer.rasterTriangle(atlas, vertex(0, 0, nearest), vertex(4, 0, nearest),
  vertex(0, 4, nearest))
drawer.rasterTriangle(atlas, vertex(4, 0, linear), vertex(8, 0, linear),
  vertex(4, 4, linear))
doAssert drawer.framebuffer[1, 1] == red
let blended = drawer.framebuffer[5, 1]
doAssert abs(blended.r.int - 191) <= 1 and abs(blended.b.int - 64) <= 1
doAssert blended.g == 0 and blended.a == 255

drawer.deleteTexture(nearest)
drawer.framebuffer[1, 1] = blue
drawer.rasterTriangle(atlas, vertex(0, 0, nearest), vertex(4, 0, nearest),
  vertex(0, 4, nearest))
doAssert drawer.framebuffer[1, 1] == blue
