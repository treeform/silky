import
  std/[tables, unicode, times],
  vmath, bumpy, chroma,
  silky/atlas, silky/internal/[inputs, textpresses]

## Multi-line text box widget.
##
## Features:
## * Typing at location of cursor.
## * Cursor going left and right.
## * Backspace and delete.
## * Cursor going up and down must take into account font and line wrap.
## * Clicking should select a character edge. Closest edge wins.
## * Click and drag should select text, selected text will be between text cursor and select cursor.
## * Any insert when typing or copy pasting and have selected text, it should get removed and then do normal action.
## * Copy text should set it to system clipboard.
## * Cut text should copy and remove selected text.
## * Paste text should paste at current text cursor, if there is selection it needs to be removed.
## * Clicking before text should select first character.
## * Clicking at the end of text should select last character.
## * Click at the end of the end of the line should select character before the new line.
## * Click at the end of the start of the line should select character first character and not the newline.
## * Double click should select current word and space (TODO: stop on non-word characters, TODO: enter word selection mode).
## * Double click again should select current paragraph.
## * Double click again should select everything.
## * TODO: Selecting during word selection mode should select whole words.
## * Text area needs to be able to have margins that can be clicked.
## * There should be a scroll bar and a scroll window.
## * Scroll window should stay with the text cursor.
## * Backspace and delete with selected text remove selected text and don't perform their normal action.

when defined(silkyTesting):
  import silky/[semantics, testing, profiles]
else:
  import silky/[contexts, profiles], windy

const
  LF = Rune(10)
  CR = Rune(13)
  Space = Rune(32)
  CursorWidth* = 2.0f
  DoubleClickTime = 0.4
  SelectionColor = rgbx(30, 60, 130, 128)

when defined(macos):
  const TextBoxScrollSpeed = 10.0f
else:
  const TextBoxScrollSpeed = -10.0f

type
  TextBoxState* = ref object
    ## State for a multi-line text box widget.
    onInput*: proc(state: TextBoxState, event: InputEvent): bool
      ## Returns true to consume an ordered editable input event.
    runes*: seq[Rune]
    cursor*: int
    selector*: int
    scrollPos*: Vec2
    scrollIndicator*: ScrollIndicator
    savedX*: float32
    focused*: bool
    focusEpoch: uint64
    touchBlur: bool
    touchPress*: TextPress
    layout*: seq[Rect]
    positionedLayout*: bool
      ## Selection geometry may have variable line heights and gaps.
    layoutHeight*: float32
    layoutCursor*: Rect
    dirty*: bool
    undoStack*: seq[(seq[Rune], int)]
    redoStack*: seq[(seq[Rune], int)]
    clickCount*: int
    lastClickTime*: float64
    dragging*: bool
    lineHeight*: float32
    boxSize*: Vec2
    lastMaxWidth*: float32
    blinkTime*: float64
    wordWrap*: bool
    scrollingY*: bool
    scrollingX*: bool
    scrollDragOffset*: Vec2
    singleLine*: bool
    submitOnEnter*: bool
    submitted*: bool
    enabled*: bool = true
    password*: bool
    passwordChar*: Rune = Rune('*')
    allowedChars*: seq[Rune]
    lastFont: FontAtlas
    textCache: string
    textCacheValid: bool
    displayCache: string
    displayCacheValid: bool
    displayCachePassword: bool
    displayCachePasswordChar: Rune

var
  textBoxStates*: Table[string, TextBoxState]

proc vec2(v: SomeNumber): Vec2 =
  ## Create a Vec2 from a single number.
  vec2(v.float32, v.float32)

proc vec2[A, B](x: A, y: B): Vec2 =
  ## Create a Vec2 from two numbers.
  vec2(x.float32, y.float32)

proc isAllowed*(state: TextBoxState, rune: Rune): bool =
  ## Returns true if the rune is allowed in this text box.
  ## Empty allowedChars means all characters are allowed.
  state.allowedChars.len == 0 or rune in state.allowedChars

proc resetBlink*(state: TextBoxState) =
  ## Resets the cursor blink timer so the cursor is immediately visible.
  state.blinkTime = epochTime()

proc focus*(state: TextBoxState, sk: Silky, window: Window, id: string) =
  ## Focuses a registered field and captures input before its next draw.
  let inputs = sk.textInputs
  inputs.submitInput(window, id, true, state.enabled)
  state.focused = true
  state.focusEpoch = inputs.focusEpoch
  state.dragging = false
  state.touchBlur = false
  state.touchPress = TextPress()
  state.resetBlink()
  sk.requestFrame()

proc cursorVisible*(state: TextBoxState): bool =
  ## Returns true when the blinking cursor should be drawn.
  ## Blinks 0.5s on, 0.5s off, always starting visible after a reset.
  ((epochTime() - state.blinkTime) * 2).int mod 2 == 0

proc invalidateTextCaches(state: TextBoxState) {.inline.} =
  ## Marks cached UTF-8 text as stale after rune edits.
  state.textCacheValid = false
  state.displayCacheValid = false

proc markTextDirty(state: TextBoxState) {.inline.} =
  ## Marks layout and UTF-8 caches dirty after content changes.
  state.dirty = true
  state.invalidateTextCaches()

proc getText*(state: TextBoxState): string =
  ## Returns the current text content.
  if not state.textCacheValid:
    state.textCache = $state.runes
    state.textCacheValid = true
  state.textCache

proc displayText*(state: TextBoxState): lent string =
  ## Returns the text to display. In password mode, all chars are masked.
  if not state.displayCacheValid or
      state.displayCachePassword != state.password or
      (state.password and
        state.displayCachePasswordChar != state.passwordChar):
    if state.password:
      state.displayCache.setLen(0)
      for _ in state.runes:
        state.displayCache.add($state.passwordChar)
    else:
      state.displayCache = state.getText()
    state.displayCacheValid = true
    state.displayCachePassword = state.password
    state.displayCachePasswordChar = state.passwordChar
  state.displayCache

proc sameText*(state: TextBoxState, text: string): bool =
  ## Compares rune content to a UTF-8 string without allocating.
  var
    i = 0
    runeIdx = 0
  while i < text.len and runeIdx < state.runes.len:
    var rune: Rune
    fastRuneAt(text, i, rune, true)
    if rune != state.runes[runeIdx]:
      return false
    inc runeIdx
  result = i == text.len and runeIdx == state.runes.len

proc setText*(
  state: TextBoxState,
  text: string,
  preserveSelection = false
) =
  ## Sets text, optionally retaining the selection while content streams.
  ## In single-line mode, newlines are converted to spaces.
  ## Disallowed characters are removed.
  state.runes = text.toRunes
  if state.singleLine:
    for i in 0 ..< state.runes.len:
      if state.runes[i] == LF or state.runes[i] == CR:
        state.runes[i] = Space
  if state.allowedChars.len > 0:
    var filtered: seq[Rune]
    for r in state.runes:
      if r in state.allowedChars:
        filtered.add(r)
    state.runes = filtered
  if preserveSelection:
    state.cursor = clamp(state.cursor, 0, state.runes.len)
    state.selector = clamp(state.selector, 0, state.runes.len)
  else:
    state.cursor = state.runes.len
    state.selector = state.cursor
  state.dirty = true
  state.invalidateTextCaches()

proc selection*(state: TextBoxState): HSlice[int, int] =
  ## Returns the ordered selection range.
  min(state.cursor, state.selector) .. max(state.cursor, state.selector)

proc computeLayout*(state: TextBoxState, fontData: FontAtlas, maxWidth: float32) =
  ## Computes per-character selection rectangles in local coordinates.
  ## Mirrors the glyph-walking logic from drawText but stores positions
  ## instead of emitting GPU vertices.
  state.positionedLayout = false
  state.layoutHeight = 0
  state.layoutCursor = rect(0, 0, 0, 0)
  state.lastFont = fontData
  state.layout.setLen(0)
  state.lineHeight = fontData.lineHeight
  state.lastMaxWidth = maxWidth
  var currentPos = vec2(0, 0)
  var i = 0
  while i < state.runes.len:
    let rune = state.runes[i]
    let displayRune =
      if state.password:
        state.passwordChar
      else:
        rune
    if rune == LF:
      # Newline gets a zero-width rect at line end.
      state.layout.add rect(currentPos.x, currentPos.y, 0, fontData.lineHeight)
      currentPos.x = 0
      currentPos.y += fontData.lineHeight
      inc i
      continue
    # Word wrap: at the start of a word check if it fits on this line.
    if state.wordWrap and maxWidth < float32.high and
        currentPos.x > 0 and rune != Rune(32):
      let isWordStart = (i == 0) or
        state.runes[i - 1] == Rune(32) or
        state.runes[i - 1] == LF
      if isWordStart:
        var
          wordW = 0.0f
          j = i
        while j < state.runes.len and
            state.runes[j] != Rune(32) and
            state.runes[j] != LF:
          var wordEntry: ptr LetterEntry
          if fontData.lookupLetter(state.runes[j], 0, wordEntry):
            wordW += wordEntry.advance
          inc j
        if currentPos.x + wordW > maxWidth:
          currentPos.x = 0
          currentPos.y += fontData.lineHeight
    var entry: ptr LetterEntry
    if not fontData.lookupLetter(displayRune, 0, entry):
      state.layout.add rect(currentPos.x, currentPos.y, 0, fontData.lineHeight)
      inc i
      continue
    # Character-level wrap fallback for words wider than maxWidth.
    if state.wordWrap and maxWidth < float32.high and
        currentPos.x >= maxWidth:
      currentPos.x = 0
      currentPos.y += fontData.lineHeight
    state.layout.add rect(
      currentPos.x, currentPos.y, entry.advance, fontData.lineHeight
    )
    currentPos.x += entry.advance
    # Kerning.
    if i < state.runes.len - 1:
      currentPos.x += fontData.lookupKerning(displayRune, state.runes[i + 1])
    inc i
  state.dirty = false

proc pickGlyphAt*(state: TextBoxState, pos: Vec2): int =
  ## Finds the character index closest to the given position.
  ## Returns -1 if no character found on that line.
  var minGlyph = -1
  var minDistance = -1.0f
  for i, selectRect in state.layout:
    if selectRect.y <= pos.y and pos.y < selectRect.y + selectRect.h:
      let dist = abs(pos.x - selectRect.x)
      if minDistance < 0 or dist < minDistance:
        minDistance = dist
        minGlyph = i
  if minGlyph < 0 and state.positionedLayout:
    var nearestY = float32.high
    for i, bounds in state.layout:
      let
        distanceY = max(bounds.y - pos.y, pos.y - bounds.y - bounds.h)
        distanceX = abs(pos.x - bounds.x)
      if distanceY < nearestY or
        (distanceY == nearestY and distanceX < minDistance):
          nearestY = distanceY
          minDistance = distanceX
          minGlyph = i
  return minGlyph

proc getSelectionRects*(layout: seq[Rect], start, stop: int): seq[Rect] =
  ## Computes merged selection highlight rectangles for a range.
  if start == stop:
    return
  for i, selectRect in layout:
    if i >= start and i < stop:
      if result.len > 0:
        let onSameLine = result[^1].y == selectRect.y and
          result[^1].h == selectRect.h
        let notTooFar = selectRect.x - result[^1].x < result[^1].w * 2
        if onSameLine and notTooFar:
          result[^1].w = selectRect.x - result[^1].x + selectRect.w
          continue
      result.add selectRect

proc innerHeight*(state: TextBoxState): float32 =
  ## Returns the total content height, including the final empty editable line.
  if state.positionedLayout:
    return state.layoutHeight
  if state.layout.len > 0:
    let lastPos = state.layout[^1]
    if not state.singleLine and state.runes.len > 0 and state.runes[^1] == LF:
      return lastPos.y + lastPos.h + state.lineHeight
    return lastPos.y + lastPos.h
  return state.lineHeight

proc innerWidth*(state: TextBoxState): float32 =
  ## Returns the widest line in the content.
  for r in state.layout:
    let lineEnd = r.x + r.w
    if lineEnd > result:
      result = lineEnd

proc locationRect*(state: TextBoxState, loc: int): Rect =
  ## Returns the rectangle where the cursor should be drawn.
  if state.positionedLayout:
    if loc >= state.layout.len:
      result = state.layoutCursor
    elif loc >= 0:
      result = state.layout[loc]
    result.w = CursorWidth
    return
  if state.layout.len > 0:
    if loc >= state.layout.len:
      let selectRect = state.layout[^1]
      if state.runes.len > 0 and state.runes[^1] == LF:
        result.x = 0
        result.y = selectRect.y + state.lineHeight
      else:
        result = selectRect
        result.x += selectRect.w
    else:
      result = state.layout[loc]
  result.w = CursorWidth
  result.h = state.lineHeight

proc cursorPos*(state: TextBoxState): Vec2 =
  ## Returns the position of the text cursor.
  state.locationRect(state.cursor).xy

proc requestCursorFrame*(
  sk: Silky,
  window: Window,
  state: TextBoxState,
  bounds: Rect,
  focusEpoch: uint64,
  textOffset = vec2(0)
) =
  ## Schedules blinking only for a visible caret that still owns focus.
  if sk.renderMode != OnDemandRender or not state.focused or
    focusEpoch != sk.textInputs.focusEpoch or
    sk.clipRect.w <= 0 or sk.clipRect.h <= 0:
      return
  when compiles(window.focused):
    if not window.focused:
      return
  let
    cursor = state.locationRect(state.cursor)
    placed = rect(bounds.xy + textOffset - state.scrollPos + cursor.xy, cursor.wh)
  if not placed.overlaps(bounds) or not placed.overlaps(sk.clipRect):
    return
  let elapsed = (max(0.0, epochTime() - state.blinkTime) * 1000).int64
  sk.requestFrame(500 - (elapsed mod 500).int)

proc requestCursorFrame*(
  sk: Silky,
  window: Window,
  state: TextBoxState,
  bounds: Rect
) =
  ## Schedules a plain editor caret using its captured focus generation.
  sk.requestCursorFrame(window, state, bounds, state.focusEpoch)

proc undoSave*(state: TextBoxState) =
  ## Saves current state for undo.
  state.undoStack.add((state.runes, state.cursor))
  state.redoStack.setLen(0)

proc undo*(state: TextBoxState) =
  ## Goes back in history.
  if state.undoStack.len > 0:
    state.redoStack.add((state.runes, state.cursor))
    (state.runes, state.cursor) = state.undoStack.pop()
    state.selector = state.cursor
    state.markTextDirty()
    state.resetBlink()

proc redo*(state: TextBoxState) =
  ## Goes forward in history.
  if state.redoStack.len > 0:
    state.undoStack.add((state.runes, state.cursor))
    (state.runes, state.cursor) = state.redoStack.pop()
    state.selector = state.cursor
    state.markTextDirty()
    state.resetBlink()

proc removedSelection*(state: TextBoxState): bool =
  ## Removes selected runes and returns true if anything was removed.
  let sel = state.selection
  if sel.a != sel.b:
    for i in countdown(sel.b - 1, sel.a):
      state.runes.delete(i)
    state.cursor = sel.a
    state.selector = state.cursor
    state.markTextDirty()
    return true
  return false

proc removeSelection*(state: TextBoxState) =
  ## Removes selected runes.
  discard state.removedSelection()

proc scrollToCursor*(state: TextBoxState) =
  ## Adjusts scroll so the cursor stays visible.
  let r = state.locationRect(state.cursor)
  if r.y < state.scrollPos.y:
    state.scrollPos.y = r.y
  if r.y + r.h > state.scrollPos.y + state.boxSize.y:
    state.scrollPos.y = r.y + r.h - state.boxSize.y
  if not state.wordWrap:
    if r.x < state.scrollPos.x:
      state.scrollPos.x = r.x
    if r.x + CursorWidth > state.scrollPos.x + state.boxSize.x:
      state.scrollPos.x = r.x + CursorWidth - state.boxSize.x

proc typeCharacter*(state: TextBoxState, rune: Rune) =
  ## Adds a character at the cursor position.
  ## Blocked by: disabled, single-line newlines, and allowedChars filter.
  if not state.enabled:
    return
  if state.singleLine and (rune == LF or rune == CR):
    return
  if not state.isAllowed(rune):
    return
  state.undoSave()
  state.removeSelection()
  if state.cursor >= state.runes.len:
    state.runes.add(rune)
  else:
    state.runes.insert(rune, state.cursor)
  inc state.cursor
  state.selector = state.cursor
  state.markTextDirty()
  state.scrollToCursor()
  state.resetBlink()

proc typeCharacters*(state: TextBoxState, s: string) =
  ## Adds multiple characters at the cursor position.
  ## In single-line mode, newlines are converted to spaces. Disabled blocks edits.
  if not state.enabled:
    return
  state.undoSave()
  state.removeSelection()
  for rune in runes(s):
    if rune == CR:
      continue
    var r = rune
    if state.singleLine and r == LF:
      r = Space
    if not state.isAllowed(r):
      continue
    if state.cursor >= state.runes.len:
      state.runes.add(r)
    else:
      state.runes.insert(r, state.cursor)
    inc state.cursor
  state.selector = state.cursor
  state.markTextDirty()
  state.scrollToCursor()
  state.resetBlink()

proc copyText*(state: TextBoxState): string =
  ## Returns the text in the current selection.
  let sel = state.selection
  if sel.a != sel.b:
    return $state.runes[sel.a ..< sel.b]

proc pasteText*(state: TextBoxState, s: string) =
  ## Pastes a string at the cursor. Disabled state blocks edits.
  if not state.enabled:
    return
  state.typeCharacters(s)
  state.savedX = state.cursorPos.x

proc cutText*(state: TextBoxState): string =
  ## Cuts selected text and returns it. Disabled state returns copy only.
  result = state.copyText()
  if not state.enabled or result == "":
    return
  state.undoSave()
  state.removeSelection()
  state.savedX = state.cursorPos.x
  state.resetBlink()

proc backspace*(state: TextBoxState) =
  ## Deletes the character before the cursor. Disabled state blocks edits.
  if not state.enabled:
    return
  if state.cursor != state.selector:
    state.undoSave()
    discard state.removedSelection()
    state.resetBlink()
    return
  if state.cursor > 0:
    state.undoSave()
    state.runes.delete(state.cursor - 1)
    dec state.cursor
    state.selector = state.cursor
    state.markTextDirty()
  state.scrollToCursor()
  state.resetBlink()

proc delete*(state: TextBoxState) =
  ## Deletes the character after the cursor. Disabled state blocks edits.
  if not state.enabled:
    return
  if state.cursor != state.selector:
    state.undoSave()
    discard state.removedSelection()
    state.resetBlink()
    return
  if state.cursor < state.runes.len:
    state.undoSave()
    state.runes.delete(state.cursor)
    state.markTextDirty()
  state.scrollToCursor()
  state.resetBlink()

proc backspaceWord*(state: TextBoxState) =
  ## Deletes the word before the cursor. If starting on a space, eats spaces
  ## first then the word. Otherwise just eats the word.
  if not state.enabled:
    return
  if state.cursor != state.selector:
    state.undoSave()
    discard state.removedSelection()
    state.resetBlink()
    return
  if state.cursor > 0:
    state.undoSave()
    if state.runes[state.cursor - 1].isWhiteSpace():
      while state.cursor > 0 and
          state.runes[state.cursor - 1].isWhiteSpace():
        state.runes.delete(state.cursor - 1)
        dec state.cursor
    while state.cursor > 0 and
        not state.runes[state.cursor - 1].isWhiteSpace():
      state.runes.delete(state.cursor - 1)
      dec state.cursor
    state.selector = state.cursor
    state.markTextDirty()
  state.scrollToCursor()
  state.resetBlink()

proc deleteWord*(state: TextBoxState) =
  ## Deletes the word after the cursor, then any trailing spaces.
  if not state.enabled:
    return
  if state.cursor != state.selector:
    state.undoSave()
    discard state.removedSelection()
    state.resetBlink()
    return
  if state.cursor < state.runes.len:
    state.undoSave()
    while state.cursor < state.runes.len and
        not state.runes[state.cursor].isWhiteSpace():
      state.runes.delete(state.cursor)
    while state.cursor < state.runes.len and
        state.runes[state.cursor].isWhiteSpace():
      state.runes.delete(state.cursor)
    state.markTextDirty()
  state.scrollToCursor()
  state.resetBlink()

proc left*(state: TextBoxState, shift = false) =
  ## Moves the cursor left by one character.
  if state.cursor > 0:
    dec state.cursor
    if not shift:
      state.selector = state.cursor
    state.savedX = state.cursorPos.x
  state.scrollToCursor()
  state.resetBlink()

proc right*(state: TextBoxState, shift = false) =
  ## Moves the cursor right by one character.
  if state.cursor < state.runes.len:
    inc state.cursor
    if not shift:
      state.selector = state.cursor
    state.savedX = state.cursorPos.x
  state.scrollToCursor()
  state.resetBlink()

proc adjacentLine(state: TextBoxState, forward: bool): int =
  ## Finds a neighboring visual line when cached lines vary in height.
  let currentY = state.cursorPos.y
  var
    nearest = float32.high
    targetY = currentY
  for bounds in state.layout:
    let distance =
      if forward:
        bounds.y - currentY
      else:
        currentY - bounds.y
    if distance > 0 and distance < nearest:
      nearest = distance
      targetY = bounds.y + bounds.h * 0.5'f
  if nearest == float32.high:
    if forward:
      return state.runes.len
    return 0
  state.pickGlyphAt(vec2(state.savedX, targetY))

proc down*(state: TextBoxState, shift = false) =
  ## Moves the cursor down one line.
  if state.layout.len > 0:
    let
      curPos = state.cursorPos
      index =
        if state.positionedLayout:
          state.adjacentLine(true)
        else:
          state.pickGlyphAt(
            vec2(state.savedX, curPos.y + state.lineHeight * 1.5)
          )
    if index != -1:
      state.cursor = index
      if not shift:
        state.selector = state.cursor
    elif curPos.y >= state.layout[^1].y:
      state.cursor = state.runes.len
      if not shift:
        state.selector = state.cursor
  state.scrollToCursor()
  state.resetBlink()

proc up*(state: TextBoxState, shift = false) =
  ## Moves the cursor up one line.
  if state.layout.len > 0:
    let
      curPos = state.cursorPos
      index =
        if state.positionedLayout:
          state.adjacentLine(false)
        else:
          state.pickGlyphAt(
            vec2(state.savedX, curPos.y - state.lineHeight * 0.5)
          )
    if index != -1:
      state.cursor = index
      if not shift:
        state.selector = state.cursor
    elif curPos.y <= state.layout[0].y:
      state.cursor = 0
      if not shift:
        state.selector = state.cursor
  state.scrollToCursor()
  state.resetBlink()

proc leftWord*(state: TextBoxState, shift = false) =
  ## Moves the cursor left by one word.
  if state.cursor > 0:
    dec state.cursor
  while state.cursor > 0 and
      not state.runes[state.cursor - 1].isWhiteSpace():
    dec state.cursor
  if not shift:
    state.selector = state.cursor
  state.savedX = state.cursorPos.x
  state.scrollToCursor()
  state.resetBlink()

proc rightWord*(state: TextBoxState, shift = false) =
  ## Moves the cursor right by one word.
  if state.cursor < state.runes.len:
    inc state.cursor
  while state.cursor < state.runes.len and
      not state.runes[state.cursor].isWhiteSpace():
    inc state.cursor
  if not shift:
    state.selector = state.cursor
  state.savedX = state.cursorPos.x
  state.scrollToCursor()
  state.resetBlink()

proc startOfLine*(state: TextBoxState, shift = false) =
  ## Moves the cursor to the start of the current line.
  while state.cursor > 0 and state.runes[state.cursor - 1] != LF:
    dec state.cursor
  if not shift:
    state.selector = state.cursor
  state.savedX = state.cursorPos.x
  state.scrollToCursor()
  state.resetBlink()

proc endOfLine*(state: TextBoxState, shift = false) =
  ## Moves the cursor to the end of the current line.
  while state.cursor < state.runes.len and state.runes[state.cursor] != LF:
    inc state.cursor
  if not shift:
    state.selector = state.cursor
  state.savedX = state.cursorPos.x
  state.scrollToCursor()
  state.resetBlink()

proc pageUp*(state: TextBoxState, shift = false) =
  ## Moves the cursor up by half the box height.
  if state.layout.len == 0:
    return
  let
    curPos = state.cursorPos
    pos = vec2(state.savedX, curPos.y - state.boxSize.y * 0.5)
    index = state.pickGlyphAt(pos)
  if index != -1:
    state.cursor = index
    if not shift:
      state.selector = state.cursor
  elif pos.y <= state.layout[0].y:
    state.cursor = 0
    if not shift:
      state.selector = state.cursor
  state.scrollToCursor()
  state.resetBlink()

proc pageDown*(state: TextBoxState, shift = false) =
  ## Moves the cursor down by half the box height.
  if state.layout.len == 0:
    return
  let
    curPos = state.cursorPos
    pos = vec2(state.savedX, curPos.y + state.boxSize.y * 0.5)
    index = state.pickGlyphAt(pos)
  if index != -1:
    state.cursor = index
    if not shift:
      state.selector = state.cursor
  elif pos.y > state.layout[^1].y:
    state.cursor = state.runes.len
    if not shift:
      state.selector = state.cursor
  state.scrollToCursor()
  state.resetBlink()

proc mouseAction*(state: TextBoxState, mousePos: Vec2, click = true,
    shift = false) =
  ## Handles a mouse click or drag action on the text.
  let index = state.pickGlyphAt(mousePos)
  if index != -1 and index < state.runes.len:
    state.cursor = index
    if state.runes[index] != LF:
      let selectRect = state.layout[index]
      let pickOffset = mousePos.x - selectRect.x
      if pickOffset > selectRect.w / 2:
        inc state.cursor
  else:
    if mousePos.y < 0:
      state.cursor = 0
    elif mousePos.y >= state.innerHeight:
      state.cursor = state.runes.len
  state.savedX = mousePos.x
  if not shift and click:
    state.selector = state.cursor
  state.scrollToCursor()
  state.resetBlink()

proc selectAll*(state: TextBoxState) =
  ## Selects all text.
  state.cursor = 0
  state.selector = state.runes.len

proc selectWord*(state: TextBoxState, mousePos: Vec2) =
  ## Selects the word under the mouse position (double click).
  state.mouseAction(mousePos, click = true)
  while state.cursor > 0 and
      not state.runes[state.cursor - 1].isWhiteSpace():
    dec state.cursor
  while state.selector < state.runes.len and
      not state.runes[state.selector].isWhiteSpace():
    inc state.selector

proc selectParagraph*(state: TextBoxState, mousePos: Vec2) =
  ## Selects the paragraph under the mouse position (triple click).
  state.mouseAction(mousePos, click = true)
  while state.cursor > 0 and state.runes[state.cursor - 1] != LF:
    dec state.cursor
  while state.selector < state.runes.len and
      state.runes[state.selector] != LF:
    inc state.selector

proc selectionContains*(state: TextBoxState, point: Vec2): bool =
  ## Tests actual selected glyph rectangles instead of nearby whitespace.
  let selected = state.selection
  for i in selected.a ..< min(selected.b, state.layout.len):
    if point.overlaps(state.layout[i]):
      return true

proc glyphContains*(state: TextBoxState, point: Vec2): bool =
  ## Reports whether a touch is over a laid-out text glyph.
  for bounds in state.layout:
    if point.overlaps(bounds):
      return true

proc textMenuActions*(state: TextBoxState): set[TextEditAction] =
  ## Exposes only operations allowed by this field's editing policy.
  if state.enabled:
    result.incl(PasteTextAction)
  if not state.password:
    if state.cursor != state.selector:
      result.incl(CopyTextAction)
      if state.enabled:
        result.incl(CutTextAction)
    if state.runes.len > 0:
      result.incl(SelectAllTextAction)

proc touchMenu*(
  state: TextBoxState, sk: Silky, window: Window, inside: bool
): TextPressResult =
  ## Advances a text hold without letting scrolling or hidden widgets claim it.
  when defined(ios) or defined(silkyTesting):
    result = state.touchPress.updateTextPress(
      sk.mousePos, window.buttonDown[MouseLeft],
      window.buttonReleased[MouseLeft],
      not inside or not window.focused or not state.focused or
        sk.touchScrolling or window.scrollDelta != vec2(0),
      scrollMilliseconds()
    )
    if result == WaitingTextPress:
      sk.requestFrame(max(1, int(
        TextPressDelay - (scrollMilliseconds() - state.touchPress.started)
      )))

proc scrollBy*(state: TextBoxState, amount, viewportHeight: float32) =
  ## Scrolls the text box vertically by the given amount.
  state.scrollPos.y += amount
  let maxScroll = max(0.0f, state.innerHeight - viewportHeight)
  state.scrollPos.y = clamp(state.scrollPos.y, 0.0f, maxScroll)

proc handleKey(state: TextBoxState, event: InputEvent) =
  ## Applies one keyboard press using its captured modifiers.
  # AltGr can appear as Control+Alt and must not trigger editing shortcuts.
  let
    ctrl = event.super or (event.control and not event.alt)
    shift = event.shift
  when defined(macosx):
    let
      wordMod = event.alt
      lineMod = ctrl
  else:
    let
      wordMod = ctrl
      lineMod = false
  case event.button
  of KeyBackspace:
    if wordMod:
      state.backspaceWord()
    else:
      state.backspace()
  of KeyDelete:
    if wordMod:
      state.deleteWord()
    else:
      state.delete()
  of KeyLeft:
    if wordMod:
      state.leftWord(shift)
    elif lineMod:
      state.startOfLine(shift)
    else:
      state.left(shift)
  of KeyRight:
    if wordMod:
      state.rightWord(shift)
    elif lineMod:
      state.endOfLine(shift)
    else:
      state.right(shift)
  of KeyUp:
    if lineMod:
      state.cursor = 0
      if not shift:
        state.selector = state.cursor
    else:
      state.up(shift)
  of KeyDown:
    if lineMod:
      state.cursor = state.runes.len
      if not shift:
        state.selector = state.cursor
    else:
      state.down(shift)
  of KeyHome:
    if ctrl:
      state.cursor = 0
      if not shift:
        state.selector = state.cursor
    else:
      state.startOfLine(shift)
  of KeyEnd:
    if ctrl:
      state.cursor = state.runes.len
      if not shift:
        state.selector = state.cursor
    else:
      state.endOfLine(shift)
  of KeyPageUp:
    state.pageUp(shift)
  of KeyPageDown:
    state.pageDown(shift)
  of KeyEnter:
    if state.submitOnEnter and not shift:
      state.submitted = state.enabled
    elif not state.singleLine:
      state.typeCharacter(LF)
  of KeyA:
    if ctrl:
      state.selectAll()
  of KeyC:
    if ctrl and not state.password:
      let copied = state.copyText()
      if copied.len > 0:
        setClipboardString(copied)
  of KeyX:
    if ctrl and not state.password:
      let cut = state.cutText()
      if cut.len > 0:
        setClipboardString(cut)
  of KeyV:
    if ctrl and state.enabled:
      let clip = getClipboardString()
      if clip.len > 0:
        state.pasteText(clip)
  of KeyZ:
    if ctrl and state.enabled:
      if shift:
        state.redo()
      else:
        state.undo()
  of KeyY:
    if ctrl and state.enabled:
      state.redo()
  else:
    discard

proc handleSelectionInput*(state: TextBoxState, inputs: TextInputs): bool
    {.discardable.} =
  ## Drains read-only input and reports navigation for parent scrolling.
  assert not state.enabled
  let
    epoch = inputs.focusEpoch
    events = inputs.takeInput()
  for event in events:
    if inputs.focusEpoch != epoch:
      break
    if event.kind == InputKind.KeyDown:
      state.handleKey(event)
      if event.button in {
        KeyLeft, KeyRight, KeyUp, KeyDown, KeyHome, KeyEnd,
        KeyPageUp, KeyPageDown
      }:
        result = true
  if events.len > 0:
    state.scrollToCursor()

proc handleInput(
  state: TextBoxState,
  inputs: TextInputs,
  fontData: FontAtlas,
  maxWidth: float32
) =
  ## Drains ordered input and refreshes layout before cursor navigation.
  if not state.enabled:
    state.handleSelectionInput(inputs)
    return
  let
    epoch = inputs.focusEpoch
    events = inputs.takeInput()
  for event in events:
    if inputs.focusEpoch != epoch:
      break
    let handled = state.onInput != nil and state.onInput(state, event)
    if inputs.focusEpoch != epoch:
      break
    if handled:
      continue
    case event.kind
    of TextInput:
      state.typeCharacter(event.rune)
    of TextCommit:
      state.pasteText(event.text)
    of NativeEdit:
      if state.enabled:
        let first = clamp(event.edit.start, 0, state.runes.len)
        state.selector = first
        state.cursor = first + clamp(
          event.edit.length, 0, state.runes.len - first
        )
        case event.edit.kind
        of ReplaceText:
          state.pasteText(event.edit.text)
        of SelectText:
          state.resetBlink()
    of InputKind.KeyDown:
      if state.dirty and event.button in {
        KeyLeft, KeyRight, KeyUp, KeyDown, KeyHome, KeyEnd,
        KeyPageUp, KeyPageDown
      }:
        state.computeLayout(fontData, maxWidth)
      state.handleKey(event)
    of InputKind.KeyUp:
      discard
  if events.len > 0:
    if state.dirty:
      state.computeLayout(fontData, maxWidth)
    state.scrollToCursor()

proc drawScrollbars*(
  sk: Silky,
  state: TextBoxState,
  window: Window,
  outerRect, innerRect: Rect,
  mouseVec: Vec2,
  clipRect: Rect,
  measuredWidth = -1.0'f
) =
  ## Draws scrollbar tracks and handles, and processes drag interaction.
  let contentH = state.innerHeight
  let contentW =
    if measuredWidth >= 0: measuredWidth
    else: state.innerWidth
  let scrollMaxY = max(0.0f, contentH - innerRect.h)
  let scrollMaxX = max(0.0f, contentW - innerRect.w)
  let hasScrollY = contentH > innerRect.h
  let hasScrollX = not state.wordWrap and contentW > innerRect.w
  let
    wheel = mouseVec.overlaps(outerRect) and mouseVec.overlaps(clipRect) and
      ((hasScrollX and window.scrollDelta.x != 0) or
        (hasScrollY and window.scrollDelta.y != 0) or
        (hasScrollX and window.scrollDelta.y != 0 and
          (window.buttonDown[KeyLeftShift] or window.buttonDown[KeyRightShift])))
    opacity = sk.scrollbarOpacity(
      state.scrollIndicator, cast[pointer](state),
      wheel or state.scrollingX or state.scrollingY
    )
    scrollbarColor = rgbx(255, 255, 255, (opacity * 255).uint8)
  var tracks, thumbs: array[2, Rect]
  # Y scrollbar.
  if hasScrollY:
    let trackRect = rect(
      outerRect.x + outerRect.w - 10,
      outerRect.y + 1,
      8,
      max(0'f32, outerRect.h - 2 - (if hasScrollX: 10.0f else: 0.0f))
    )
    if opacity > 0:
      sk.draw9Patch("scrollbar.track.9patch", sk.theme.scrollbarTrackPatch,
        trackRect.xy, trackRect.wh, scrollbarColor)
    let
      posPct = if scrollMaxY > 0: state.scrollPos.y / scrollMaxY else: 0.0f
      thumbHeight = min(trackRect.h,
        max(16.0'f, trackRect.h * innerRect.h / contentH))
    let handleRect = rect(
      trackRect.x,
      trackRect.y + (trackRect.h - thumbHeight) * posPct,
      8,
      thumbHeight
    )
    tracks[1] = trackRect
    thumbs[1] = handleRect
    if state.scrollingY:
      let relY = mouseVec.y - state.scrollDragOffset.y - trackRect.y
      let availH = trackRect.h - handleRect.h
      if availH > 0:
        state.scrollPos.y = clamp(relY / availH, 0.0f, 1.0f) * scrollMaxY
    elif window.pointerSource != TouchPointer and
      mouseVec.overlaps(handleRect) and mouseVec.overlaps(clipRect):
        if window.buttonPressed[MouseLeft]:
          state.scrollingY = window.buttonDown[MouseLeft]
          state.scrollDragOffset.y = mouseVec.y - handleRect.y
    if opacity > 0:
      sk.draw9Patch("scrollbar.9patch", sk.theme.scrollbarPatch,
        handleRect.xy, handleRect.wh, scrollbarColor)
  # X scrollbar.
  if hasScrollX:
    let trackRect = rect(
      outerRect.x + 1,
      outerRect.y + outerRect.h - 10,
      max(0'f32, outerRect.w - 2 - (if hasScrollY: 10.0f else: 0.0f)),
      8
    )
    if opacity > 0:
      sk.draw9Patch("scrollbar.track.9patch", sk.theme.scrollbarTrackPatch,
        trackRect.xy, trackRect.wh, scrollbarColor)
    let
      posPct = if scrollMaxX > 0: state.scrollPos.x / scrollMaxX else: 0.0f
      thumbWidth = min(trackRect.w,
        max(16.0'f, trackRect.w * innerRect.w / contentW))
    let handleRect = rect(
      trackRect.x + (trackRect.w - thumbWidth) * posPct,
      trackRect.y,
      thumbWidth,
      8
    )
    tracks[0] = trackRect
    thumbs[0] = handleRect
    if state.scrollingX:
      let relX = mouseVec.x - state.scrollDragOffset.x - trackRect.x
      let availW = trackRect.w - handleRect.w
      if availW > 0:
        state.scrollPos.x = clamp(relX / availW, 0.0f, 1.0f) * scrollMaxX
    elif window.pointerSource != TouchPointer and
      mouseVec.overlaps(handleRect) and mouseVec.overlaps(clipRect):
        if window.buttonPressed[MouseLeft]:
          state.scrollingX = window.buttonDown[MouseLeft]
          state.scrollDragOffset.x = mouseVec.x - handleRect.x
    if opacity > 0:
      sk.draw9Patch("scrollbar.9patch", sk.theme.scrollbarPatch,
        handleRect.xy, handleRect.wh, scrollbarColor)

  # Release scrollbar drag when mouse released.
  if state.scrollingY and
      (window.buttonReleased[MouseLeft] or not window.buttonDown[MouseLeft]):
    state.scrollingY = false
  if state.scrollingX and
      (window.buttonReleased[MouseLeft] or not window.buttonDown[MouseLeft]):
    state.scrollingX = false
  sk.registerTouchScroll(
    cast[pointer](state), outerRect, state.scrollPos,
    vec2(if hasScrollX: scrollMaxX else: 0.0'f, scrollMaxY),
    vec2(1, 1), tracks, thumbs, sk.layoutStack.len + 1,
    proc(position: Vec2) =
      state.scrollPos = position
  )

proc textBox*(
  sk: Silky,
  window: Window,
  id: string,
  t: var string,
  boxWidth, boxHeight: float32,
  wrapWords: bool,
  singleLine: bool = false,
  enabled: bool = true,
  error: bool = false,
  password: bool = false,
  passwordChar: Rune = Rune('*'),
  allowedChars: seq[Rune] = default(seq[Rune]),
  submitOnEnter: bool = false,
  centerVertically: bool = false,
  rightAlign: bool = false
) {.measure.} =
  ## Edits text with selection, scrolling, input filtering, and password masking.
  ## Disabled fields allow selection and copying. Error styling is visual only.
  ## Single-line fields can center text vertically or align it to the right.
  var state: TextBoxState
  let effectiveWrap = if singleLine: false else: wrapWords
  if id notin textBoxStates:
    let newState = TextBoxState(
      dirty: true, wordWrap: effectiveWrap, singleLine: singleLine,
      password: password, passwordChar: passwordChar,
      allowedChars: allowedChars)
    newState.setText(t)
    textBoxStates[id] = newState
  state = textBoxStates[id]
  state.submitOnEnter = submitOnEnter
  state.submitted = false
  let inputs = sk.textInputs
  if state.focused and state.focusEpoch != inputs.focusEpoch:
    state.focused = false
    state.touchBlur = false
    state.touchPress = TextPress()
    state.dragging = false
    if not enabled:
      state.selector = state.cursor
  state.enabled = enabled
  state.allowedChars = allowedChars
  if state.password != password:
    state.password = password
    state.dirty = true
    state.displayCacheValid = false
  if state.passwordChar != passwordChar:
    state.passwordChar = passwordChar
    state.dirty = true
    state.displayCacheValid = false
  if state.singleLine != singleLine:
    state.singleLine = singleLine
    state.dirty = true
  if state.wordWrap != effectiveWrap:
    state.wordWrap = effectiveWrap
    state.dirty = true
  if (not state.focused or not enabled) and not state.sameText(t):
    state.setText(t, preserveSelection = not enabled)
  let
    firstVertex = sk.vertexMark()
    textLayer = sk.currentDrawLayer()
    padding = sk.theme.padding.float32
    outerRect = rect(sk.at, vec2(boxWidth, boxHeight))
    innerRect = rect(
      sk.at.x + padding, sk.at.y + padding,
      boxWidth - padding * 2, boxHeight - padding * 2
    )
    capital = sk.atlas.fonts[sk.textStyle].entries.getOrDefault("H")
    inkCenter = if capital.len > 0:
      round(sk.atlas.fonts[sk.textStyle].ascent+capital[0].boundsY)+capital[0].boundsHeight/2
      else: sk.atlas.fonts[sk.textStyle].lineHeight/2
  var textOffset = vec2(0, if centerVertically and singleLine:
    max(0'f, floor(boxHeight / 2 - padding - inkCenter)) else: 0'f)
  template alignSingleLine() =
    ## Aligns short values to the right and keeps overflowing values scrollable.
    if singleLine and rightAlign:
      let
        textEnd = state.locationRect(state.runes.len).x + CursorWidth
        overflow = textEnd - innerRect.w
      textOffset.x = max(0'f, -overflow)
      state.scrollPos.x = clamp(state.scrollPos.x, 0'f, max(0'f, overflow))
  state.boxSize = vec2(innerRect.w, innerRect.h)
  if state.dirty or state.layout.len == 0 or
      state.lastMaxWidth != innerRect.w or state.lastFont != sk.atlas.fonts[sk.textStyle]:
    state.computeLayout(sk.atlas.fonts[sk.textStyle], innerRect.w)
  alignSingleLine()
  let shift = window.buttonDown[KeyLeftShift] or
    window.buttonDown[KeyRightShift]
  let mouseVec = sk.mousePos
  let mouseInside = mouseVec.overlaps(outerRect) and
    mouseVec.overlaps(sk.clipRect)
  let
    onScrollbar = mouseInside and not mouseVec.overlaps(innerRect)
    touchPointer =
      when defined(ios) or defined(silkyTesting):
        sk.touchScroll.touchInput
      else:
        false
    localMouse = mouseVec - innerRect.xy - textOffset + state.scrollPos
  var openMenu = false
  if sk.touchScrolling:
    if state.dragging:
      state.selector = state.cursor
    state.dragging = false
  if sk.buttonPressed[MouseLeft]:
    state.touchBlur = sk.touchScroll.touchInput and state.focused and
      not mouseInside
    if mouseInside and not onScrollbar:
      state.focused = true
      let preserve = touchPointer and state.selectionContains(localMouse)
      if touchPointer:
        state.touchPress = beginTextPress(
          mouseVec - window.mouseDelta.vec2 / sk.uiScale,
          scrollMilliseconds(), preserve
        )
      let now = epochTime()
      if now - state.lastClickTime < DoubleClickTime:
        inc state.clickCount
      else:
        state.clickCount = 1
      state.lastClickTime = now
      if not preserve:
        case state.clickCount:
        of 1:
          state.mouseAction(localMouse, click = true, shift = shift)
          state.dragging = not touchPointer
        of 2: state.selectWord(localMouse)
        of 3: state.selectParagraph(localMouse)
        else: state.selectAll()
  case state.touchMenu(sk, window, mouseInside and not onScrollbar)
  of HeldTextPress:
    if state.cursor == state.selector and not state.password:
      state.selectWord(localMouse)
    state.dragging = false
    openMenu = true
    sk.resetInteractions()
  of ReleasedTextPress:
    if state.touchPress.preserve:
      state.mouseAction(localMouse)
  else:
    discard
  let
    outsidePress = sk.buttonPressed[MouseLeft] and
      not sk.touchScroll.touchInput
    outsideTap = sk.buttonReleased[MouseLeft] and
      state.touchBlur and sk.touchTap()
  if window.buttonReleased[MouseLeft] or not window.buttonDown[MouseLeft]:
    state.touchBlur = false
  if not mouseInside and (outsidePress or outsideTap):
    # Keep keyboard-driven layout stable until a finger finishes its tap.
    state.focused = false
    state.dragging = false
    if not enabled:
      state.selector = state.cursor
  if state.dragging and not state.scrollingX and not state.scrollingY:
    if sk.buttonDown[MouseLeft] and not sk.buttonPressed[MouseLeft]:
      let localMouse = mouseVec - innerRect.xy - textOffset + state.scrollPos
      state.mouseAction(localMouse, click = false, shift = true)
    if window.buttonReleased[MouseLeft] or not window.buttonDown[MouseLeft]:
      state.dragging = false
  inputs.submitInput(window, id, state.focused, enabled)
  if state.focused:
    state.focusEpoch = inputs.focusEpoch
    state.handleInput(inputs, sk.atlas.fonts[sk.textStyle], innerRect.w)
    t = state.getText()
  if state.dirty:
    state.computeLayout(sk.atlas.fonts[sk.textStyle], innerRect.w)
  alignSingleLine()
  let maxScrollY = max(0.0f, state.innerHeight - innerRect.h)
  state.scrollPos.y = clamp(state.scrollPos.y, 0.0f, maxScrollY)
  if state.wordWrap:
    state.scrollPos.x = 0
  else:
    state.scrollPos.x = max(0.0f, state.scrollPos.x)
  let patch =
    if error: "textbox.error.9patch"
    elif not enabled: "textbox.disabled.9patch"
    else: "textbox.9patch"
  let textColor =
    if error: sk.theme.errorTextColor
    elif not enabled: sk.theme.disabledTextColor
    else: sk.theme.textColor
  if state.focused and enabled:
    sk.draw9Patch(patch, sk.theme.textboxPatch, outerRect.xy, outerRect.wh,
      sk.theme.frameFocusColor)
  else:
    sk.draw9Patch(patch, sk.theme.textboxPatch, outerRect.xy, outerRect.wh)
  sk.pushClipRect(innerRect)
  let textOrigin = innerRect.xy + textOffset - state.scrollPos
  if state.cursor != state.selector:
    let sel = state.selection
    let selRects = getSelectionRects(state.layout, sel.a, sel.b)
    for r in selRects:
      sk.drawRect(
        vec2(textOrigin.x + r.x, textOrigin.y + r.y),
        vec2(r.w, r.h), SelectionColor)
  discard sk.drawText(
    sk.textStyle,
    state.displayText,
    textOrigin,
    textColor,
    maxWidth = innerRect.w,
    wordWrap = state.wordWrap,
    clip = false
  )
  sk.requestCursorFrame(window, state, innerRect, state.focusEpoch, textOffset)
  if state.focused and state.cursorVisible:
    let cr = state.locationRect(state.cursor)
    sk.drawRect(
      vec2(textOrigin.x + cr.x, textOrigin.y + cr.y),
      vec2(CursorWidth, cr.h), textColor)
  sk.popClipRect()
  sk.drawScrollbars(state, window, outerRect, innerRect,
    sk.mousePos, sk.clipRect)
  if sk.mousePos.overlaps(outerRect) and
      sk.mousePos.overlaps(sk.clipRect) and
      window.scrollDelta.y != 0:
    state.scrollBy(
      window.scrollDelta.y * TextBoxScrollSpeed, innerRect.h)
  if state.focused and enabled:
    let
      localCaret = state.locationRect(state.cursor)
      caretBounds = rect(
        (innerRect.xy + textOffset - state.scrollPos + localCaret.xy) *
          sk.uiScale,
        localCaret.wh * sk.uiScale
      )
    inputs.publishImeCaret(caretBounds, textLayer, firstVertex)
    if not password or defined(ios):
      let selection = state.selection
      var
        visibleStart = state.runes.len
        visibleEnd = 0
      for i, bounds in state.layout:
        if bounds.y + bounds.h > state.scrollPos.y and
          bounds.y < state.scrollPos.y + innerRect.h and
          bounds.x + bounds.w >= state.scrollPos.x and
          bounds.x < state.scrollPos.x + innerRect.w:
            visibleStart = min(visibleStart, i)
            visibleEnd = i + 1
      if visibleEnd == 0:
        visibleStart = min(state.cursor, state.runes.len)
        visibleEnd = visibleStart
      var textInput = TextInputState(
        id: id,
        text: t,
        selectionStart: selection.a,
        selectionEnd: selection.b,
        visibleStart: visibleStart,
        visibleEnd: visibleEnd,
        bounds: rect(innerRect.xy * sk.uiScale, innerRect.wh * sk.uiScale),
        multiline: not singleLine,
        password: password
      )
      when compiles(textInput.caret):
        textInput.caret = caretBounds
      inputs.publishTextInput(textInput, textLayer, firstVertex)
  when defined(ios) or defined(silkyTesting):
    if openMenu:
      let anchor = rect(
        (mouseVec - vec2(1, state.lineHeight)) * sk.uiScale,
        vec2(2, state.lineHeight) * sk.uiScale
      )
      inputs.publishTextMenu(
        id, anchor, state.textMenuActions(), textLayer, firstVertex
      )
  sk.advance(vec2(boxWidth, boxHeight))

template textBox*(
  id: string,
  t: var string,
  boxWidth, boxHeight: float32,
  wrapWords = true,
  singleLine = false,
  isEnabled = true,
  isError = false,
  isPassword = false,
  passChar: Rune = Rune('*'),
  chars: seq[Rune] = default(seq[Rune]),
  submitOnEnter = false,
  centerVertically = false,
  rightAlign = false
) =
  ## Text box widget. Set singleLine for a single-line input.
  ## submitOnEnter reports Enter in state.submitted and preserves Shift+Enter.
  sk.textBox(window, id, t, boxWidth, boxHeight, wrapWords, singleLine,
    isEnabled, isError, isPassword, passChar, chars, submitOnEnter,
    centerVertically, rightAlign
  )

template textInput*(
  id: string,
  t: var string,
  isEnabled: bool = true,
  isError: bool = false,
  chars: seq[Rune] = default(seq[Rune])
) =
  ## Single-line text input widget.
  let itFont = sk.atlas.fonts[sk.textStyle]
  let itHeight = itFont.lineHeight + sk.theme.padding.float32 * 2
  let itWidth = sk.size.x - sk.theme.padding.float32 * 3
  sk.textBox(window, id, t, itWidth, itHeight,
    wrapWords = false, singleLine = true, enabled = isEnabled,
    error = isError, allowedChars = chars)

template passwordInput*(
  id: string,
  t: var string,
  isEnabled: bool = true,
  isError: bool = false,
  passChar: Rune = Rune('*')
) =
  ## Single-line password input widget. Characters are masked.
  let piFont = sk.atlas.fonts[sk.textStyle]
  let piHeight = piFont.lineHeight + sk.theme.padding.float32 * 2
  let piWidth = sk.size.x - sk.theme.padding.float32 * 3
  sk.textBox(
    window,
    id,
    t,
    piWidth,
    piHeight,
    wrapWords = false,
    singleLine = true,
    enabled = isEnabled,
    error = isError,
    password = true,
    passwordChar = passChar
  )
