--[[--
A second, richer layer of KOReader stubs: just enough real geometry for the
window's components to lay out headlessly.

The plain stubs (stubs.lua) answer dialogs with recorders — enough to check
what would have been shown. The window is different: it is composed of
containers whose sizes decide the layout, so the smoke test needs VerticalGroup
to sum its children and FrameContainer to add its padding. This file installs
those (recording fields as it goes, so a test can still reach inside), over
the plain recorders, and clears them from the module cache. The suite loads it
last, on purpose: the dialog tests keep their plain recorders.
]]

local M = {}

local function class(name)
  local c = {}
  c.__index = c
  c._kind = name
  function c:new(fields)
    local inst = fields or {}
    setmetatable(inst, c)
    if inst.init then inst:init() end
    return inst
  end
  return c
end

-- Fixed metrics for the fake fonts: every glyph 12px wide, a line 22px tall.
-- The components only ever use sizes to divide space, never to draw, so the
-- exact numbers matter less than the arithmetic being consistent.
local CHAR_W, LINE_H = 12, 22

local function text_width(text, max_width)
  local w = #tostring(text or "") * CHAR_W
  if max_width and max_width > 0 then w = math.min(w, max_width) end
  return w
end

local function wrapped_height(text, width)
  local cpl = math.max(1, math.floor((width or 100) / CHAR_W))
  local lines = 0
  for _, segment in ipairs(require("pl_util").split_lines(tostring(text or ""))) do
    lines = lines + math.max(1, math.ceil(#segment / cpl))
  end
  return lines * LINE_H
end

-- A tiny helper the stubs need; kept under an odd name so it can never
-- shadow a real module.
package.preload["pl_util"] = function()
  return { split_lines = function(text)
    local parts = {}
    for part in (text .. "\n"):gmatch("(.-)\n") do parts[#parts + 1] = part end
    return parts
  end }
end

function M.install()
  -- The device's screen learns to scale (1:1 — the harness's "device" is
  -- already in the pixels the components will compute with).
  local device = package.preload["device"] and package.preload["device"]()
    or require("device")
  if device.screen and not device.screen.scaleBySize then
    device.screen.scaleBySize = function(_self, px) return px end
  end

  local Geom = class("geom")
  function Geom:new(fields)
    local inst = fields or {}
    inst.x = inst.x or 0
    inst.y = inst.y or 0
    setmetatable(inst, self)
    return inst
  end

  local GestureRange = class("gesturerange")

  local TextWidget = class("textwidget")
  function TextWidget:init()
    -- The real TextWidget dereferences self.face.size immediately; a font
    -- name string would crash the window on the device while every stubbed
    -- test stayed green. Fail here, loudly, so the suite catches it.
    if type(self.face) ~= "table" then
      error("TextWidget face must be a Font:getFace object", 0)
    end
  end
  function TextWidget:getSize()
    return { w = text_width(self.text, self.max_width), h = LINE_H }
  end
  function TextWidget:setText(text) self.text = text end
  function TextWidget:free() self._freed = true end

  local TextBoxWidget = class("textboxwidget")
  function TextBoxWidget:init()
    if type(self.face) ~= "table" then
      error("TextBoxWidget face must be a Font:getFace object", 0)
    end
    local full_height = wrapped_height(self.text, self.width)
    if self.height and full_height > self.height and self.height_overflow_show_ellipsis then
      self.line_with_ellipsis = math.max(1, math.floor(self.height / LINE_H))
    end
  end
  function TextBoxWidget:getSize()
    local h = wrapped_height(self.text, self.width)
    if self.height then h = self.height_adjust and math.min(h, self.height) or self.height end
    return { w = self.width or 100, h = h }
  end

  local LineWidget = class("linewidget")
  function LineWidget:getSize() return self.dimen end

  local IconWidget = class("iconwidget")
  function IconWidget:getSize() return { w = self.width, h = self.height } end
  function IconWidget:free() self._freed = true end

  local VerticalSpan = class("verticalspan")
  function VerticalSpan:getSize() return { w = 0, h = self.width or 0 } end

  local HorizontalSpan = class("horizontalspan")
  function HorizontalSpan:getSize() return { w = self.width or 0, h = 0 } end

  local VerticalGroup = class("verticalgroup")
  function VerticalGroup:getSize()
    local w, h = 0, 0
    for _, child in ipairs(self) do
      local size = child:getSize()
      w = math.max(w, size.w)
      h = h + size.h
    end
    return { w = w, h = h }
  end

  local HorizontalGroup = class("horizontalgroup")
  function HorizontalGroup:getSize()
    local w, h = 0, 0
    for _, child in ipairs(self) do
      local size = child:getSize()
      w = w + size.w
      h = math.max(h, size.h)
    end
    return { w = w, h = h }
  end

  -- Containers with their own dimen: the size is the dimen's.
  local function sized_container(name)
    local c = class(name)
    function c:getSize()
      if self.dimen then return self.dimen end
      return self[1] and self[1]:getSize() or { w = 0, h = 0 }
    end
    return c
  end
  local CenterContainer = sized_container("centercontainer")
  local LeftContainer = sized_container("leftcontainer")
  local RightContainer = sized_container("rightcontainer")
  local ScrollableContainer = sized_container("scrollablecontainer")
  function ScrollableContainer:initState()
    local content = self[1] and self[1]:getSize() or { w = 0, h = 0 }
    self._max_scroll_offset_y = math.max(0, content.h - self.dimen.h)
  end
  function ScrollableContainer:scrollToRatio(rx, ry)
    if not self._max_scroll_offset_y then self:initState() end
    self._scroll_offset_y = (ry or 0) * self._max_scroll_offset_y
  end
  function ScrollableContainer:setScrolledOffset(point)
    self._scroll_offset_y = point and point.y or 0
  end
  function ScrollableContainer:getScrolledOffset()
    return { y = self._scroll_offset_y or 0 }
  end

  local FrameContainer = class("framecontainer")
  function FrameContainer:getSize()
    local pad_x = (self.padding_left or self.padding or 0)
      + (self.padding_right or self.padding or 0)
      + 2 * ((self.margin or 0) + (self.bordersize or 0))
    local pad_y = (self.padding_top or self.padding or 0)
      + (self.padding_bottom or self.padding or 0)
      + 2 * ((self.margin or 0) + (self.bordersize or 0))
    local w, h
    -- Native FrameContainer's width/height affect painting, not getSize().
    -- Only child size plus padding contributes to a group's layout.
    if self[1] then
      w = self[1]:getSize().w + pad_x
    else
      w = pad_x
    end
    if self[1] then
      h = self[1]:getSize().h + pad_y
    else
      h = pad_y
    end
    return { w = w, h = h }
  end

  local Button = class("button")
  function Button:getSize()
    local w = self.width or (text_width(self.text) + 2 * (self.padding_h or 0))
    -- The real Button caps its frame (padding included) at `max_width` and
    -- truncates the label; the stub must do the same or a pill meant to
    -- truncate (the header title, a long chip) reports an over-wide size and
    -- the "does it fit" checks pass while the real screen overflows.
    if self.max_width and self.max_width > 0 then w = math.min(w, self.max_width) end
    -- `height` is the label area; the frame adds the vertical padding on
    -- top — the real Button's contract, which the pill arithmetic relies on.
    local label_h = self.height or LINE_H
    local h = label_h + 2 * (self.padding_v or 0)
    return { w = w, h = h }
  end

  local InputText = class("inputtext")
  function InputText:init()
    -- The device's tap path calls self.parent.onSwitchFocus first thing; a
    -- nil parent made the keyboard unreachable on the real device while
    -- every stubbed test stayed green. Fail here, loudly.
    if not self.parent or type(self.parent.onSwitchFocus) ~= "function" then
      error("InputText needs a parent with onSwitchFocus (the keyboard's door)", 0)
    end
    -- The keyboard lifecycle the composer wires through the parent.
    self._keyboard_shown = false
  end
  function InputText:getText() return self.text or "" end
  function InputText:getSize()
    return { w = self.width or 100, h = self.height
      or wrapped_height(self.text ~= "" and self.text or self.hint, self.width) }
  end
  function InputText:initTextBox(text)
    self.text = text or self.text or ""
    -- The repaint the real InputText does through UIManager:setDirty(parent).
    -- A parent that is not a widget UIManager knows about means the typed
    -- character never repaints on the device — the "3 minutes to show" bug.
    require("ui/uimanager"):setDirty(self.parent, "ui")
    if self.edit_callback then self.edit_callback(true) end
  end
  function InputText:setText(text) self:initTextBox(text) end
  function InputText:addChars(text) self:initTextBox((self.text or "") .. text) end
  function InputText:focus() self.focused = true end
  function InputText:unfocus() self.focused = false end
  function InputText:onShowKeyboard()
    self._keyboard_shown = true
    if self.parent then self.parent._shown_through = true end
  end
  function InputText:onCloseKeyboard()
    self._keyboard_shown = false
  end
  function InputText:isKeyboardVisible() return self._keyboard_shown end
  function InputText:getKeyboardDimen()
    return { w = self.width or 100, h = math.min(512, math.floor(device.screen:getHeight() * 0.45)) }
  end

  local IconButton = class("iconbutton")
  function IconButton:getSize()
    return { w = (self.width or 30) + 2 * (self.padding or 0),
             h = (self.height or 30) + 2 * (self.padding or 0) }
  end

  -- InputContainer is the whole point of the gesture/key wiring: KOReader
  -- reads `ges_events` only inside InputContainer:onGesture and `key_events`
  -- only inside onKeyPress, so a bare FrameContainer's tap/Back bindings are
  -- dead on the device while the stub classes stay green — exactly the bug
  -- that made every kit row and page untappable. The stub models the real
  -- dispatch so a widget that attached its gesture to a non-InputContainer
  -- is caught by the suite, not by the reader mid-tap.
  local InputContainer = class("inputcontainer")
  function InputContainer:getSize()
    -- WidgetContainer.getSize: a fixed dimen wins, else the first child.
    if self.dimen then return self.dimen end
    return self[1] and self[1]:getSize() or { w = 0, h = 0 }
  end
  function InputContainer:paintTo() end
  function InputContainer:onKeyPress(key)
    for name, seq in pairs(self.key_events or {}) do
      for _, oneseq in ipairs(seq) do
        if key ~= nil then
          local ok = false
          if type(oneseq) == "table" and oneseq.event then oneseq = oneseq.event end
          if oneseq == key or (type(oneseq) == "table" and oneseq[1] == key) then
            ok = true
          end
          if ok then
            local eventname = seq.event or name
            if self["on" .. eventname] then
              return self["on" .. eventname](self)
            end
          end
        end
      end
    end
  end
  function InputContainer:onGesture(ev)
    for name, gsseq in pairs(self.ges_events or {}) do
      for _, gs in ipairs(gsseq) do
        local range = gs
        if range and range.range then range = range.range end
        -- A function range resolves at match time (the real contract).
        if type(range) == "function" then range = range(self) end
        if range and ev and ev.ges == gs.ges
            or (ev and range == nil and gs.ges == (ev.ges or "")) then
          local eventname = gs.event or name
          if self["on" .. eventname] then
            return self["on" .. eventname](self, ev)
          end
        end
      end
    end
  end

  local Blitbuffer = {
    COLOR_WHITE = 15, COLOR_BLACK = 0,
    COLOR_GRAY_E = 14, COLOR_LIGHT_GRAY = 12, COLOR_DARK_GRAY = 7,
    COLOR_GRAY = 9,
    TYPE_BB8 = 4,
  }
  -- A fake framebuffer: big enough for the switch, filled lazily.
  function Blitbuffer.new(w, h, kind)
    return {
      w = w, h = h,
      fill = function() end,
      paintRect = function() end,
    }
  end

  local Size = {
    padding = { small = 2, default = 5, large = 10 },
    margin = { small = 2, default = 5, large = 10 },
    border = { thin = 1, default = 1, button = 1, inputtext = 1 },
    radius = { window = 6, button = 6 },
    span = { vertical_default = 2 },
  }

  local paths = {
    ["ui/font"] = { getFace = function(_self, name, size)
      return { name = name, size = size or 24 }
    end },
    ["ui/geometry"] = Geom,
    ["ui/gesturerange"] = GestureRange,
    ["ui/widget/textwidget"] = TextWidget,
    ["ui/widget/textboxwidget"] = TextBoxWidget,
    ["ui/widget/iconwidget"] = IconWidget,
    ["ui/widget/linewidget"] = LineWidget,
    ["ui/widget/verticalspan"] = VerticalSpan,
    ["ui/widget/horizontalspan"] = HorizontalSpan,
    ["ui/widget/verticalgroup"] = VerticalGroup,
    ["ui/widget/horizontalgroup"] = HorizontalGroup,
    ["ui/widget/container/centercontainer"] = CenterContainer,
    ["ui/widget/container/leftcontainer"] = LeftContainer,
    ["ui/widget/container/rightcontainer"] = RightContainer,
    ["ui/widget/container/scrollablecontainer"] = ScrollableContainer,
    ["ui/widget/container/framecontainer"] = FrameContainer,
    ["ui/widget/container/inputcontainer"] = InputContainer,
    ["ui/widget/button"] = Button,
    ["ui/widget/inputtext"] = InputText,
    ["ui/widget/iconbutton"] = IconButton,
    ["ffi/blitbuffer"] = Blitbuffer,
    ["ui/size"] = Size,
  }
  for path, value in pairs(paths) do
    package.preload[path] = function() return value end
    package.loaded[path] = nil
  end
  return paths
end

return M
