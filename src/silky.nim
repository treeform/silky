import std/[tables]
from silky/common import SilkyError
export SilkyError

when defined(silkyTesting):
  import silky/[
    semantics, atlas, widgets, textboxes, richtextboxes, testing, dsl, menus,
    profiles
  ]
  export semantics except textInputs
  export atlas, tables, textboxes, richtextboxes, testing, dsl, menus, profiles
  export widgets except
    button, checkBox, clickableIcon, dropDown, frame, group, h1text, icon,
    iconButton, image, listBox, progressBar, radioButton, ribbon, scrubber, text
else:
  import windy
  when not defined(useDirectX) and
      not defined(useVulkan) and
      not defined(useMetal4) and
      not defined(useCpu):
    import opengl
  import silky/[contexts, atlas, widgets, textboxes, richtextboxes, dsl, menus]
  when not defined(useDirectX) and
      not defined(useVulkan) and
      not defined(useMetal4) and
      not defined(useCpu):
    export opengl
  export contexts except textInputs
  export windy, atlas, tables, textboxes, richtextboxes, dsl, menus
  export widgets except
    button, checkBox, clickableIcon, dropDown, frame, group, h1text, icon,
    iconButton, image, listBox, progressBar, radioButton, ribbon, scrubber, text

proc handleZoom*(sk: Silky, window: Window) =
  ## Handles Ctrl or Command with plus and minus before beginUi.
  if not (window.buttonDown[KeyLeftControl] or
    window.buttonDown[KeyRightControl] or
    window.buttonDown[KeyLeftSuper] or
    window.buttonDown[KeyRightSuper]):
      return
  if window.buttonPressed[KeyEqual] or window.buttonPressed[NumpadAdd]:
    sk.uiScale = min(sk.uiScale + 0.25'f, 4.0'f)
  elif window.buttonPressed[KeyMinus] or window.buttonPressed[NumpadSubtract]:
    sk.uiScale = max(sk.uiScale - 0.25'f, 0.25'f)
