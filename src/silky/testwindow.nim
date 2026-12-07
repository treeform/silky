## Test harness for Silky UI testing without a real window or GPU.

import
  std/unicode,
  vmath, bumpy
from windy/common import
  Button, PointerSource, CursorKind, Cursor, TextInputState, TextInputEdit,
  TextInputEditKind, TextInputEditCallback, TextEditAction
export
  Button, PointerSource, CursorKind, Cursor, unicode, TextInputState, TextInputEdit,
  TextInputEditKind, TextInputEditCallback, TextEditAction

type Window* = ref object
  ## Test window that simulates a windy Window.
  size*: IVec2
  focused*: bool = true
  mousePrevPos*: IVec2
  mousePos*: IVec2
  mouseDelta*: IVec2
  buttonDown*: array[Button, bool]
  buttonPressed*: array[Button, bool]
  buttonReleased*: array[Button, bool]
  scrollDelta*: Vec2
  pointerSource*: PointerSource
  pointerVelocity*: Vec2
  ## Starts true so `while not window.closeRequested` loops exit immediately in tests.
  closeRequested*: bool = true
  cursor*: Cursor = Cursor(kind: ArrowCursor)
  runeInputEnabled*: bool
  imePos*: IVec2
  contentScale*: float32 = 1
  onRune*: proc(rune: Rune)
  onTextInput*: proc(text: string)
  onTextEdit*: TextInputEditCallback
  onPasteTextInput*: proc(): bool
  textInput*: TextInputState
  textInputKeyboardEnabled*: bool
  editMenuBounds*: Rect
  editMenuActions*: set[TextEditAction]
  editMenuCallback*: proc(action: TextEditAction)
  editMenuShows*: int
  onButtonPress*: proc(button: Button)
  onButtonRelease*: proc(button: Button)
  onFocusChange*: proc()
  onFrame*: proc()

var clipboard: string

proc setTextInputState*(window: Window, state: TextInputState) =
  ## Records the editor exposed to native text services.
  window.textInput = state
  window.textInputKeyboardEnabled = window.runeInputEnabled

proc pasteTextInput*(window: Window): bool =
  ## Delivers a native paste or delegates to a simulated platform handler.
  if window.onPasteTextInput != nil:
    return window.onPasteTextInput()
  if window.runeInputEnabled and window.onTextInput != nil and clipboard != "":
    window.onTextInput(clipboard)
    return true

proc showTextEditMenu*(
  window: Window, bounds: Rect, actions: set[TextEditAction],
  callback: proc(action: TextEditAction)
): bool {.discardable.} =
  ## Records a native menu request without changing keyboard ownership.
  window.editMenuBounds = bounds
  window.editMenuActions = actions
  window.editMenuCallback = callback
  inc window.editMenuShows
  true

proc dismissTextEditMenu*(window: Window) =
  ## Dismisses a simulated native menu and invalidates its actions.
  window.editMenuActions = {}
  window.editMenuCallback = nil

proc newWindow*(width = 800, height = 600): Window =
  ## Creates a new test window with the given dimensions.
  Window(
    size: ivec2(width.int32, height.int32),
    mousePrevPos: ivec2(0, 0),
    mouseDelta: ivec2(0, 0),
    mousePos: ivec2(0, 0)
  )

proc newWindow*(title: string, size: IVec2, vsync = true): Window =
  ## Creates a new test window with windy-compatible signature.
  Window(
    size: size,
    mousePrevPos: ivec2(0, 0),
    mouseDelta: ivec2(0, 0),
    mousePos: ivec2(0, 0)
  )

proc swapBuffers*(window: Window) {.inline.} =
  ## Stub for swapping buffers.
  discard

proc pollEvents*() {.inline.} =
  ## Stub for polling events.
  discard

proc getClipboardString*(): string =
  ## Returns the simulated clipboard content.
  clipboard

proc setClipboardString*(value: string) =
  ## Updates the simulated clipboard content.
  clipboard = value

proc makeContextCurrent*(window: Window) {.inline.} =
  ## Stub for OpenGL context creation.
  discard

proc loadExtensions*() {.inline.} =
  ## Stub for loading OpenGL extensions.
  discard

proc resetInputState*(w: Window) =
  ## Resets button pressed and released states for a new frame.
  for i in Button:
    w.buttonPressed[i] = false
    w.buttonReleased[i] = false
  w.mouseDelta = ivec2(0, 0)
  w.scrollDelta = vec2(0, 0)

proc pressButton*(w: Window, button: Button) =
  ## Simulates pressing a button, including repeated presses.
  if button == MouseLeft and w.pointerSource == TouchPointer:
    w.mouseDelta = ivec2(0, 0)
    w.pointerVelocity = vec2(0)
  w.buttonDown[button] = true
  w.buttonPressed[button] = true
  if w.onButtonPress != nil:
    w.onButtonPress(button)

proc releaseButton*(w: Window, button: Button) =
  ## Simulates releasing a button.
  w.buttonDown[button] = false
  w.buttonReleased[button] = true
  if w.onButtonRelease != nil:
    w.onButtonRelease(button)

proc typeRune*(w: Window, rune: Rune) =
  ## Delivers a printable rune when text input is enabled.
  if not w.runeInputEnabled:
    return
  if rune.int32 < 32 or rune.int32 in 127 .. 159:
    return
  if w.onTextInput != nil:
    w.onTextInput($rune)
  elif w.onRune != nil:
    w.onRune(rune)

proc typeText*(w: Window, text: string) =
  ## Delivers one committed text edit without synthesizing Enter key presses.
  if not w.runeInputEnabled or text.len == 0:
    return
  if w.onTextInput != nil:
    w.onTextInput(text)
  else:
    for rune in text.runes:
      w.typeRune(rune)

proc changeFocus*(w: Window) =
  ## Releases held buttons and delivers a window focus change.
  for button in Button:
    if w.buttonDown[button]:
      w.releaseButton(button)
  if w.onFocusChange != nil:
    w.onFocusChange()

proc moveMouse*(w: Window, x, y: int) =
  ## Moves the simulated mouse cursor to the given position.
  let newPos = ivec2(x.int32, y.int32)
  w.mousePrevPos = w.mousePos
  if w.pointerSource == TouchPointer:
    w.mouseDelta += newPos - w.mousePos
  else:
    w.mouseDelta = newPos - w.mousePos
  w.mousePos = newPos

template mousePos*(w: Window): Vec2 =
  ## Returns the mouse position as a Vec2.
  w.mousePos.vec2

template mouseDelta*(w: Window): Vec2 =
  ## Returns the mouse delta as a Vec2.
  w.mouseDelta.vec2

template buttonDown*(w: Window, btn: Button): bool =
  ## Returns true if the button is currently held down.
  w.buttonDown[btn]

template buttonPressed*(w: Window, btn: Button): bool =
  ## Returns true if the button was just pressed this frame.
  w.buttonPressed[btn]

template buttonReleased*(w: Window, btn: Button): bool =
  ## Returns true if the button was just released this frame.
  w.buttonReleased[btn]
