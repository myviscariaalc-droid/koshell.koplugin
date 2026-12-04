-- Run KOReader's real input, keyboard, layout and window-stack code without
-- its framebuffer or font libraries. Text drawing is recorded into a memory
-- display list. This catches routing bugs that simple widget stubs cannot.
-- Run from KOREADER_SOURCE so the native keyboard can load its layout data.
local H = {}
local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)")
local source = os.getenv("KOREADER_SOURCE") or "/home/pi/projects/koreader-src"
local plugin = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
package.path = here .. "?.lua;" .. plugin .. "/?.lua;" .. source .. "/frontend/?.lua;" .. package.path
table.pack = table.pack or function(...) return { n = select("#", ...), ... } end
local stubs = require("stubs")
local primitive = require("ui_stubs").install()
H.stubs = stubs
function G_reader_settings:isTrue(key) return self:readSetting(key) == true end
function G_reader_settings:isFalse(key) return self:readSetting(key) == false end
function G_reader_settings:nilOrTrue(key) return self:readSetting(key) ~= false end
function G_reader_settings:nilOrFalse(key) return self:readSetting(key) ~= true end
function G_reader_settings:child(key)
  local values = self:readSetting(key) or {}
  return { readSetting = function(_, name, default)
    if values[name] == nil then return default end
    return values[name]
  end }
end
G_defaults = { readSetting = function(_, _, default) return default or 22 end }

local function noop() end
package.loaded["logger"] = { dbg = noop, info = noop, warn = noop, err = noop }
package.loaded["dbg"] = { guard = noop }
package.loaded["ui/time"] = { now = function() return stubs.clock end,
  s = function(n) return n end, ms = function(n) return n / 1000 end }
package.loaded["ui/bidi"] = { mirroredUILayout = function() return false end }

local Device = require("device")
H.Device, H.Screen = Device, Device.screen
H.width, H.height, H.scale = 600, 800, 1
Device.screen.getWidth = function() return H.width end
Device.screen.getHeight = function() return H.height end
Device.screen.scaleBySize = function(_, n) return math.max(1, math.floor(n * H.scale + 0.5)) end
Device.screen.getDPI = function() return 160 * H.scale end
Device.screen.getSize = function() return require("ui/geometry"):new{ w = H.width, h = H.height } end
for _, name in ipairs({ "hasDPad", "hasFewKeys", "hasClipboard", "hasSymKey", "hasScreenKB", "hasKeyboard", "hasKeyboardTextInput" }) do
  Device[name] = function() return false end
end
Device.isTouchDevice = function() return true end
Device.hasKeys = function() return true end
Device.startTextInput = function() H.text_input_active = true end
Device.stopTextInput = function() H.text_input_active = false end
Device.performHapticFeedback = noop
Device._UIManagerReady = noop
Device.input = { group = { Back = { "Back", "Esc" }, PgBack = { "PageUp" }, PgFwd = { "PageDown" } } }

local util = require("util")
function util.splitToChars(text)
  local chars = {}
  for char in tostring(text or ""):gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars + 1] = char end
  return chars
end
function util.tableDeepCopy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for key, item in pairs(value) do out[key] = util.tableDeepCopy(item) end
  return out
end
function util.tableMerge(to, from) for key, value in pairs(from) do to[key] = value end end
function util.tableSize(value) local n = 0 for _ in pairs(value) do n = n + 1 end return n end
function util.arrayContains(array, value) for i, item in ipairs(array) do if item == value then return i end end end
function util.arrayReverse(array) for i = 1, math.floor(#array / 2) do array[i], array[#array - i + 1] = array[#array - i + 1], array[i] end end

local native = {
  "optmath", "depgraph", "device/key", "ui/geometry", "ui/gesturerange", "ui/event", "ui/size",
  "ui/hook_container", "ui/uimanager", "ui/widget/eventlistener", "ui/widget/widget",
  "ui/widget/container/widgetcontainer", "ui/widget/container/inputcontainer",
  "ui/widget/container/framecontainer", "ui/widget/container/centercontainer",
  "ui/widget/container/leftcontainer", "ui/widget/container/rightcontainer", "ui/widget/container/bottomcontainer",
  "ui/widget/container/scrollablecontainer", "ui/widget/horizontalgroup", "ui/widget/verticalgroup",
  "ui/widget/verticalspan", "ui/widget/horizontalspan", "ui/widget/verticalscrollbar",
  "ui/widget/horizontalscrollbar", "ui/widget/focusmanager", "ui/widget/virtualkeyboard", "ui/widget/inputtext", "ui/widget/button",
}
for _, name in ipairs(native) do
  package.loaded[name] = nil
  package.preload[name] = function()
    return assert(loadfile(source .. "/frontend/" .. name .. ".lua"))()
  end
end

local Widget = require("ui/widget/widget")
local font = require("ui/font")
function font:getFace(name, size)
  size = size or 20
  return { name = name, orig_font = name, orig_size = size, size = Device.screen:scaleBySize(size) }
end

local Text = Widget:extend{}
local function chars(text) return #util.splitToChars(text) end
function Text:getWidth() return math.ceil(chars(self.text) * self.face.size * 0.55) end
function Text:getSize()
  return { w = math.min(self.max_width or math.huge, self:getWidth()), h = math.ceil(self.face.size * 1.3) }
end
function Text:isTruncated() return self.max_width and self:getWidth() > self.max_width end
function Text:setText(text) self.text = text end
function Text:free() self._freed = true end
function Text:paintTo(bb, x, y)
  assert(not self._freed, "painting a freed text widget")
  self.dimen = require("ui/geometry"):new{ x = x, y = y, w = self:getSize().w, h = self:getSize().h }
  bb.ops[#bb.ops + 1] = { kind = "text", x = x, y = y, text = self.text,
    size = self.face.size, font = self.face.name, bold = self.bold, color = self.fgcolor or 0,
    width = self.max_width, height = self:getSize().h,
    truncate_left = self.truncate_left == true,
    truncate_with_ellipsis = self.truncate_with_ellipsis ~= false,
    text_bounds = { x = x, y = y, w = self.max_width or self:getSize().w, h = self:getSize().h } }
end
package.loaded["ui/widget/textwidget"] = Text

local Box = Text:extend{}
function Box:init()
  self.lines = {}
  local limit = math.max(1, math.floor(self.width / (self.face.size * 0.55)))
  for paragraph in (tostring(self.text or "") .. "\n"):gmatch("(.-)\n") do
    local line = ""
    for word in paragraph:gmatch("%S+") do
      if chars(line) + chars(word) + 1 > limit and line ~= "" then
        self.lines[#self.lines + 1], line = line, ""
      end
      line = line == "" and word or line .. " " .. word
    end
    self.lines[#self.lines + 1] = line
  end
  self.line_height = math.ceil(self.face.size * 1.35)
  self.text_widget = self
  self.vertical_string_list, self.virtual_line_num = self.lines, 1
  if self.height and #self.lines * self.line_height > self.height and self.height_overflow_show_ellipsis then
    self.line_with_ellipsis = math.floor(self.height / self.line_height)
  end
end
function Box:getSize()
  local natural = #self.lines * self.line_height
  local height = self.height and (self.height_adjust and math.min(self.height, natural) or self.height) or natural
  return { w = self.width, h = height }
end
function Box:getCharPos() return self.charpos or #(self.charlist or {}) + 1, self.top_line_num or 1 end
function Box:getTextHeight() return #self.lines * self.line_height end
function Box:getLineHeight() return self.line_height end
function Box:getVisLineCount() return math.max(1, math.floor(self:getSize().h / self.line_height)) end
function Box:scrollToBottom() self.virtual_line_num = math.max(1, #self.lines - self:getVisLineCount() + 1) end
function Box:scrollToTop() self.virtual_line_num = 1 end
function Box:scrollToRatio(ratio) self.virtual_line_num = math.max(1, math.floor(#self.lines * ratio) + 1) end
function Box:moveCursorToXY(x)
  self.charpos = math.max(1, math.min(#(self.charlist or {}) + 1, math.floor(x / (self.face.size * 0.55)) + 1))
end
function Box:focus() self.editable = true end
function Box:unfocus() self.editable = false end
function Box:paintTo(bb, x, y)
  assert(not self._freed, "painting a freed textbox")
  self.dimen = require("ui/geometry"):new{ x = x, y = y, w = self.width, h = self:getSize().h }
  for index, line in ipairs(self.lines) do
    if index * self.line_height <= self:getSize().h then
      local text = index == self.line_with_ellipsis and line .. "…" or line
      local line_width = math.min(self.width, math.ceil(chars(text) * self.face.size * 0.55))
      local pen_x = self.alignment == "center" and math.floor((self.width - line_width) / 2)
        or self.alignment == "right" and self.width - line_width or 0
      local line_y = y + (index - 1) * self.line_height
      bb.ops[#bb.ops + 1] = { kind = "text", x = x + pen_x, y = line_y,
        text = text, size = self.face.size, font = self.face.name, bold = self.bold,
        color = self.fgcolor or 0, width = self.width, height = self.line_height,
        alignment = self.alignment or "left",
        text_bounds = { x = x, y = line_y, w = self.width, h = self.line_height } }
    end
  end
end
package.loaded["ui/widget/textboxwidget"] = Box
package.loaded["ui/widget/scrolltextwidget"] = Box
local Dummy = Widget:extend{}
function Dummy:getSize() return { w = self.width or 20, h = self.height or 20 } end
function Dummy:paintTo(bb, x, y)
  if self.image then bb:blitFrom(self.image, x, y, 0, 0, self.width, self.height) end
end
function Dummy:free() if self.image then self.image:free() end end
local Icon = Dummy:extend{}
function Icon:init() assert(type(self.icon) == "string", "Button.icon must be an icon name") end
package.loaded["ui/widget/iconwidget"] = Icon
for _, name in ipairs({ "ui/widget/imagewidget", "ui/widget/checkbutton", "ui/widget/notification", "ui/widget/keyboardlayoutdialog" }) do
  package.loaded[name] = Dummy
end

local BB = primitive["ffi/blitbuffer"]
BB.isColor8 = function() return true end
function BB.new(width, height, kind)
  local bb = { w = width, h = height, kind = kind, ops = {} }
  function bb:getWidth() return self.w end
  function bb:getHeight() return self.h end
  function bb:getType() return self.kind end
  function bb:fill(color) self.ops = { { kind = "rect", x = 0, y = 0, w = self.w, h = self.h, color = color } } end
  function bb:paintRect(x, y, w, h, color) self.ops[#self.ops + 1] = { kind = "rect", x = x, y = y, w = w, h = h, color = color } end
  function bb:paintRoundedRect(x, y, w, h, color, radius)
    self.ops[#self.ops + 1] = { kind = "rect", x = x, y = y, w = w, h = h, color = color, radius = radius }
  end
  bb.paintRoundedRectRGB32 = bb.paintRoundedRect
  function bb:paintBorder(x, y, w, h, border, color, radius)
    self.ops[#self.ops + 1] = { kind = "border", x = x, y = y, w = w, h = h, color = color, border = border, radius = radius }
  end
  bb.paintInnerBorder = bb.paintBorder
  function bb:blitFrom(other, x, y, source_x, source_y, w, h)
    for _, op in ipairs(other.ops) do
      local copy = util.tableDeepCopy(op)
      copy.x, copy.y = copy.x + x - source_x, copy.y + y - source_y
      if copy.text_bounds then
        copy.text_bounds.x = copy.text_bounds.x + x - source_x
        copy.text_bounds.y = copy.text_bounds.y + y - source_y
      end
      copy.clip = { x = x, y = y, w = w, h = h }
      self.ops[#self.ops + 1] = copy
    end
  end
  function bb:free() self.ops = {} end
  return bb
end

H.UIManager = require("ui/uimanager")
H.Event, H.Geom = require("ui/event"), require("ui/geometry")
local UI = H.UIManager
H.dirty = {}
function UI:setDirty(widget, kind, region)
  H.dirty[#H.dirty + 1] = { widget = widget, kind = kind, region = region, shown = self:isWidgetShown(widget) }
end
UI._refresh, UI.forceRePaint, UI.yieldToEPDC = noop, noop, noop
UI.scheduleIn = function(_, delay, callback) return stubs.UIManager:scheduleIn(delay, callback) end
UI.nextTick = function(_, callback) return stubs.UIManager:nextTick(callback) end
G_reader_settings:saveSetting("keyboard_layout", "en")
G_reader_settings:saveSetting("flash_keyboard", false)
G_reader_settings:saveSetting("flash_ui", false)

function H.paint()
  local bb = BB.new(H.width, H.height, BB.TYPE_BB8)
  bb:fill(BB.COLOR_WHITE)
  for _, window in ipairs(UI._window_stack) do window.widget:paintTo(bb, window.x or 0, window.y or 0) end
  return bb.ops
end
function H.tap(widget)
  local dimen = assert(widget.dimen, "paint before tapping")
  return UI:sendEvent(H.Event:new("Gesture", {
    ges = "tap", time = stubs.clock,
    pos = H.Geom:new{ x = math.floor(dimen.x + dimen.w / 2), y = math.floor(dimen.y + dimen.h / 2) },
  }))
end
function H.key(name, modifiers)
  return UI:sendEvent(H.Event:new("KeyPress", require("device/key"):new(name, modifiers or {})))
end
function H.find(root, predicate)
  if predicate(root) then return root end
  for _, child in ipairs(root) do
    local found = H.find(child, predicate)
    if found then return found end
  end
end
function H.button(root, label)
  return assert(H.find(root, function(w) return w.text == label and w.callback ~= nil end), "no button: " .. label)
end
function H.reset()
  UI._window_stack, H.dirty = {}, {}
  stubs.reset_ui()
end
H.App = require("koshell.ui.app")
return H
