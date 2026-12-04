-- A native InputText inside the chat. The shown page owns both its repaint
-- target and its keyboard; rebuilding the transcript never replaces the field.
local Controls = require("koshell.ui.controls")
local _ = require("gettext")
local Composer = {}

function Composer.new(ui, page, opts)
  opts = opts or {}
  local self = { ui = ui, page = page, closed = false, keyboard_visible = false,
    auto_grow = opts.auto_grow, max_lines = 4, on_layout = opts.on_layout }
  setmetatable(self, { __index = Composer })
  self.inset = opts.auto_grow and ui.scale(12) or ui.pad_default
  -- InputText's tap handler consults this hook before showing its keyboard.
  -- Install it BEFORE constructing the field, then give the actual shown page
  -- to InputText as its parent (a detached helper table cannot repaint typing).
  -- Native InputText asks its parent for a focus-grid position on devices
  -- reporting DPad support, including touch devices with keyboard plugins.
  -- This page has one editor and manages its focus directly, with no grid.
  page.getFocusableWidgetXY = function() return nil end
  page.onSwitchFocus = function(_, input)
    return self:show_keyboard(input)
  end
  page.onKeyboardClosed = function()
    self.keyboard_visible = false
    page.is_always_active = false
    if opts.on_layout then opts.on_layout() end
    return true
  end
  page.onKeyboardHeightChanged = function()
    if opts.on_layout then opts.on_layout() end
    return true
  end
  page.shouldDelegateToggleKeyboard = function() return true end
  page.toggleKeyboard = function()
    if self:is_keyboard_visible() then self:hide_keyboard() else self:show_keyboard() end
    return true
  end
  -- InputText delegates a physical Back key to its parent. The field must not
  -- close only the page and leave a still-visible keyboard in the window stack.
  page.onCloseDialog = function()
    if opts.on_close then opts.on_close() end
    return true
  end
  self.input = ui.InputText:new{
    text = opts.text or "", hint = opts.hint or _("Message KOShell…"),
    input_type = opts.input_type,
    text_type = opts.secret and "password" or nil, show_password_toggle = false,
    enter_callback = opts.on_enter,
    face = ui.Font:getFace("cfont", 17),
    width = math.max(1, ui.width - 2 * (self.inset + ui.border_thin)),
    height = ui.scale(38),
    padding = self.inset, margin = 0, bordersize = 0,
    scroll = true, focused = false, parent = page,
    edit_callback = function(edited)
      if self.input and not self.resizing then
        if edited and opts.on_edit then opts.on_edit(self:text()) end
        if self.auto_grow and not self.layout_pending and not self.closed then
          self.layout_pending = true
          ui.UIManager:nextTick(function()
            self.layout_pending = nil
            if not self.closed and (self:resize(self.compact, self.tight)
                or self.last_empty ~= (self:text():match("^%s*$") ~= nil)) then
              if self.on_layout then self.on_layout() end
            end
          end)
        end
      end
    end,
  }
  self.field = ui.FrameContainer:new{
    padding = 0, bordersize = ui.border_thin, color = ui.border_color or ui.outline,
    background = ui.white, radius = opts.auto_grow and ui.scale(16) or ui.radius_card,
    self.input,
  }
  -- Clipboard actions are part of the app's editor, so holding its field must
  -- not summon a separate native clipboard dialog over this window.
  if opts.inline_clipboard then
    self.input.holdTextBox = function() self:show_keyboard() return true end
  end
  return self
end

function Composer:text()
  return self.input and self.input:getText() or ""
end

function Composer:set_text(text)
  if self.closed then return end
  -- setText handles the native UTF-8 buffer and resets the caret, unlike
  -- assigning input.text or calling initTextBox directly.
  self.input:setText(text or "")
end

function Composer:is_keyboard_visible()
  return not self.closed and self.input:isKeyboardVisible()
end

function Composer:resize(compact, tight)
  self.compact, self.tight = compact, tight
  local line_height = self.input.getLineHeight and self.input:getLineHeight() or self.ui.scale(26)
  local height = compact and line_height or self.ui.scale(38)
  local padding = compact and self.ui.scale(4) or self.inset
  if self.auto_grow then
    local text = self.input.text_widget
    local box = text and (text.text_widget or text)
    local lines = box and box.getAllLineCount and box:getAllLineCount()
      or box and box.vertical_string_list and #box.vertical_string_list or 1
    self.max_lines = tight and 1 or compact and 3 or 4
    height = line_height * math.max(1, math.min(lines, self.max_lines))
    -- Keep horizontal padding fixed: changing it used to make the field
    -- narrower than its own toolbar as soon as the keyboard appeared.
    padding = self.inset
  end
  local width = math.max(1, self.ui.width - 2 * (padding + self.ui.border_thin))
  if self.input.height == height and self.input.padding == padding and self.input.width == width then return false end
  self.input.height, self.input.padding, self.input.width = height, padding, width
  -- Rebuild only the text viewport; retain its UTF-8 buffer, caret and keyboard.
  self.resizing = true
  self.input:initTextBox()
  self.resizing = false
  return true
end

function Composer:keyboard_height()
  if not self:is_keyboard_visible() then return 0 end
  return self.input:getKeyboardDimen().h or 0
end

function Composer:show_keyboard(input)
  if self.closed then return true end
  input = input or self.input
  if not input.focused then input:focus() end
  -- VirtualKeyboard is modal. This page participates in event routing only
  -- while ITS keyboard is visible, so Close/Send above it are still tappable.
  self.page.is_always_active = true
  input:onShowKeyboard()
  self.keyboard_visible = input:isKeyboardVisible()
  if self.on_layout then self.on_layout() end
  return true
end

function Composer:hide_keyboard()
  if self.closed then return end
  self.input:onCloseKeyboard()
  self.keyboard_visible = false
  self.page.is_always_active = false
  if self.input.focused then self.input:unfocus() end
  if self.on_layout then self.on_layout() end
end

function Composer:toolbar(opts)
  opts = opts or {}
  local ui = self.ui
  local width = ui.width - 2 * (self.inset + ui.border_thin)
  local narrow = width < ui.scale(340)
  local gap = ui.scale(narrow and 3 or 5)
  local height = ui.scale(opts.tight and 30 or 36)
  local icon_width = height
  local mode_width = math.min(ui.scale(opts.mode == _("Long run") and 78 or 62), math.floor(width / 4))
  local destination_width = width >= ui.scale(420) and ui.scale(opts.destination == _("Both") and 55 or 85) or 0
  local keyboard_width = self:is_keyboard_visible() and icon_width or 0
  local empty = self:text():match("^%s*$") ~= nil
  self.last_empty = empty
  local primary_action = opts.action and empty
  local stop_width = opts.action and not empty and opts.action_label == _("Stop") and icon_width or 0
  local fixed = icon_width + mode_width + destination_width + keyboard_width + stop_width
  local gaps = 2 + (destination_width > 0 and 1 or 0) + (keyboard_width > 0 and 1 or 0) + (stop_width > 0 and 1 or 0)
  local model_room = math.max(1, width - fixed - gaps * gap)
  local model_text = tostring(opts.model or _("Model")):gsub("^.*/", "")
  if model_room < ui.scale(100) then model_text = _("Model") end
  local measured = ui.text(model_text .. " ▾", { size = 12, width = model_room })
  local model_width = math.min(model_room, measured:getSize().w + ui.scale(10))
  measured:free()
  local children = {}
  local function add(widget)
    if #children > 0 then children[#children + 1] = ui.HorizontalSpan:new{ width = gap } end
    children[#children + 1] = widget
  end
  add(Controls.button(ui, opts.mode or _("Agent"), opts.on_mode, {
    width = mode_width, height = height, size = 12, quiet = true, label_padding = ui.scale(3), dropdown = true,
  }))
  add(Controls.button(ui, opts.model or _("Model"), opts.on_model, {
    width = model_width, height = height, size = 12, quiet = true,
    label_text = model_text, label_padding = ui.scale(4), dropdown = true,
  }))
  children[#children + 1] = ui.HorizontalSpan:new{ width = model_room - model_width }
  if destination_width > 0 then
    add(Controls.button(ui, opts.destination, opts.on_destination, {
      width = destination_width, height = height, size = 12, quiet = true,
      label_padding = ui.scale(3), dropdown = true,
    }))
  end
  if keyboard_width > 0 then
    add(Controls.button(ui, _("Hide keys"), function() self:hide_keyboard() end, {
      width = keyboard_width, height = height, icon = "chevron.up", rotation = 180, icon_size = 16,
    }))
  end
  if stop_width > 0 then
    add(Controls.button(ui, _("Stop"), opts.action, {
      width = stop_width, height = height, label_text = "■", size = 14, label_padding = 0,
    }))
  end
  add(Controls.button(ui, primary_action and opts.action_label or _("Send"),
    primary_action and opts.action or opts.on_send, {
      width = icon_width, height = height, size = primary_action and 15 or 21, primary = true,
      label_padding = 0, label_text = primary_action
        and (opts.action_label == _("Stop") and "■" or "↻") or "↑", circle = true,
    }))
  return ui.HorizontalGroup:new(children)
end

function Composer:panel(toolbar)
  local ui = self.ui
  local actions = ui.FrameContainer:new{
    padding = 0, padding_left = self.inset, padding_right = self.inset,
    padding_bottom = self.ui.scale(8), bordersize = 0, toolbar,
  }
  self.field[1] = ui.VerticalGroup:new{ align = "left", self.input, actions }
  return self.field
end

function Composer:close()
  if self.closed then return end
  -- Hide before free: freeing InputText alone does not unregister its keyboard
  -- from UIManager. Read/preserve the draft before this method is called.
  self.closed = true
  self.input:onCloseKeyboard()
  self.page.is_always_active = false
  self.keyboard_visible = false
end

return Composer
