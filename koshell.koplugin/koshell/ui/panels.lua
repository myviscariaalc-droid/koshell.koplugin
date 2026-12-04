-- Editors, text, choices and confirmations share the app's one page slot.
-- Navigation stores reopening functions, never hidden widgets or keyboards.
local App = require("koshell.ui.app")
local Navigation = require("koshell.ui.navigation")
local Controls = require("koshell.ui.controls")
local Composer = require("koshell.ui.composer")
local Refresh = require("koshell.ui.refresh")
local Util = require("koshell.core.util")
local _ = require("gettext")
local Panels = {}

function Panels.owner(plugin)
  plugin = plugin or App.context()
  return plugin and plugin._shell_enabled and plugin or nil
end

local function fallback(plugin)
  return function() App.show(plugin, Navigation.session(plugin), {}) end
end

local function free(widget)
  if widget and widget.free then widget:free() end
end

function Panels.clipboard()
  local input = require("device").input
  if not input or not input.getClipboardText then return "" end
  local ok, text = pcall(input.getClipboardText)
  return ok and tostring(text or "") or ""
end

function Panels.copy(text)
  local input = require("device").input
  if not input or not input.setClipboardText then return false end
  return pcall(input.setClipboardText, text)
end

-- The editor also implements the few InputDialog methods used by the terminal
-- and file picker. Their controllers need no separate native dialog layer.
local function page_for(plugin, opts, editing)
  if plugin._shell_closed then return nil end
  local ui = App.ui(plugin)
  if not ui then return nil end
  local parent = opts.back or plugin._ui_route or fallback(plugin)
  App.close(plugin, { transition = true })
  App.bind(plugin)
  plugin._shell_closed = false
  local page = ui.page({}, nil)
  local layout = page[1][1]
  local closed, composer, rebuild, body, notice_widget
  local previous_actions, previous_keyboard
  local ephemeral = {}
  local current_text = tostring(opts.text or "")
  local current_buttons = opts.buttons
  page.title, page.text = opts.title, current_text
  page.stop_events_propagation = true
  page._panel_kind = editing and "editor" or "viewer"
  page._parent_route = parent
  page.key_events.GoBack = { { "Back" } }
  page.key_events.Exit = { { "Esc" }, { "Ctrl", "W" } }

  local function live() return not closed and plugin._chat_page == page end
  local function depart(reason, callback)
    if not live() then return end
    page._close_reason = reason
    App.close(plugin, { transition = reason ~= "close" })
    if callback then callback() end
    if reason ~= "close" and not plugin._chat_page and not plugin._shell_closed then parent() end
  end
  local function dispatch(callback)
    local pending
    return function()
      if not live() or pending then return true end
      pending = true
      ui.UIManager:nextTick(function()
        pending = false
        if live() then callback() end
      end)
      return true
    end
  end
  page.onGoBack = dispatch(function() depart("back", opts.on_back) end)
  page.onExit = function() depart("close") return true end
  page.onClose = page.onExit

  local function submit()
    if not live() or not opts.on_submit then return end
    local text = composer:text()
    if opts.trim ~= false then text = Util.trim(text) end
    if text == "" and opts.allow_empty == false then
      page:set_notice(_("Enter a value first."))
      return
    end
    if opts.validate then
      local ok, message = opts.validate(text)
      if not ok then page:set_notice(message or _("Check this value.")) return end
    end
    local ok, accepted, message = pcall(opts.on_submit, text)
    if not ok or accepted == false then
      -- Never put a secret or an exception containing it in a notice or log.
      if live() then page:set_notice(message or _("Could not save. Your input is still here.")) end
      return
    end
    if live() then depart("action", function() if opts.on_saved then opts.on_saved(text) end end)
    elseif not plugin._chat_page and not plugin._shell_closed then parent() end
  end
  page.onSendMessage = dispatch(function()
    if opts.on_submit then return submit() end
    for _, entry in ipairs(require("koshell.ui.viewer").normalize_buttons(current_buttons)) do
      if entry.is_enter_default and entry.callback then
        page._close_reason = "action"
        entry.callback()
        if live() then page._close_reason = nil end
        return
      end
    end
  end)
  page.key_events.SendMessage = { { "Ctrl", "Enter" } }
  if editing then
    composer = Composer.new(ui, page, {
      text = opts.input or "", hint = opts.hint or opts.input_hint or "",
      secret = opts.secret, input_type = opts.input_type,
      inline_clipboard = true,
      on_enter = not opts.multiline and page.onSendMessage or nil,
      on_edit = opts.on_edit,
      on_close = function()
        if composer:is_keyboard_visible() then composer:hide_keyboard() else page:onGoBack() end
      end,
      on_layout = function() if live() and rebuild then rebuild() end end,
    })
    page._composer = composer
    page.getInputText = function() return composer:text() end
    page.setInputText = function(_, text) composer:set_text(tostring(text or "")) end
    page.onShowKeyboard = function() return composer:show_keyboard() end
    page.activate = page.onShowKeyboard
  end

  local function keep(widget) ephemeral[#ephemeral + 1] = widget return widget end
  local function group(rows) rows.align = "left" return ui.VerticalGroup:new(rows) end
  local function gap() return ui.VerticalSpan:new{ width = ui.pad_small } end
  local function button_row(specs, columns)
    local rows, line = {}, {}
    columns = math.min(columns or 2, #specs)
    if columns < 1 then return group(rows) end
    local width = math.floor((ui.width - ui.pad_small * (columns - 1)) / columns)
    for index, spec in ipairs(specs) do
      line[#line + 1] = Controls.button(ui, spec.text, spec.callback,
        { width = width, primary = spec.primary, size = 15 })
      if #line == columns * 2 - 1 or index == #specs then
        rows[#rows + 1] = ui.HorizontalGroup:new(line)
        if index < #specs then rows[#rows + 1] = gap() end
        line = {}
      else line[#line + 1] = ui.HorizontalSpan:new{ width = ui.pad_small } end
    end
    return group(rows)
  end

  rebuild = function()
    if closed then return end
    local old, old_body = ephemeral, body
    local body_region = Refresh.copy_region(old_body and old_body.dimen)
    local previous_top = old_body and old_body.text_widget and old_body.text_widget.virtual_line_num
    local previous_lines = old_body and old_body.text_widget and old_body.text_widget.vertical_string_list
    local previous_visible = old_body and old_body.text_widget and old_body.text_widget.getVisLineCount
      and old_body.text_widget:getVisLineCount() or 0
    local following = not previous_top or not previous_lines or previous_top + previous_visible >= #previous_lines
    ephemeral = {}
    local keyboard_height = composer and composer:keyboard_height() or 0
    local available = ui.Screen:getHeight() - 2 * ui.margin_page - keyboard_height
    local compact = available < ui.scale(360)
    local head = keep(Navigation.header(plugin, ui, {
      title = opts.title or "KOShell", back = page.onGoBack, close = page.onExit,
    }))
    local tools, actions = {}, {}
    if editing then
      composer:resize(compact)
      tools = {
        { text = _("Paste"), callback = dispatch(function()
          local text = Panels.clipboard()
          if text == "" then page:set_notice(_("Clipboard is empty. Copy text in KOReader first.")) return end
          if opts.secret then text = Util.trim(text) end
          if opts.secret or opts.paste_replace then composer:set_text(text)
          elseif composer.input.addChars then composer.input:addChars(text)
          else composer:set_text(composer:text() .. text) end
          page:set_notice(_("Pasted."))
        end) },
        { text = composer:is_keyboard_visible() and _("Hide keys") or _("Keyboard"),
          callback = dispatch(function() page:toggleKeyboard() end) },
        { text = _("Clear"), callback = dispatch(function() composer:set_text("") page:set_notice("") end) },
      }
      if opts.secret then
        tools[#tools + 1] = { text = page._show_secret and _("Hide") or _("Show"), callback = dispatch(function()
          page._show_secret = not page._show_secret
          composer.input.text_type = page._show_secret and "text" or "password"
          composer.input:initTextBox()
          rebuild()
        end) }
      end
      if opts.on_submit then
        actions[#actions + 1] = { text = opts.submit_text or _("Save"), primary = true, callback = page.onSendMessage }
      end
    elseif opts.copy ~= false then
      actions[#actions + 1] = { text = _("Copy"), callback = dispatch(function()
        page:set_notice(Panels.copy(current_text) and _("Copied to the KOReader clipboard.") or _("Clipboard unavailable."))
      end) }
    end
    for index, item in ipairs(require("koshell.ui.viewer").normalize_buttons(current_buttons)) do
      local entry = item
      if entry.keep_button or (not entry.is_close and entry.id ~= "close" and entry.text ~= _("Close") and entry.text ~= _("Cancel")) then
        actions[#actions + 1] = { text = entry.text,
          primary = entry.is_enter_default or entry.primary,
          callback = dispatch(function()
            if editing then
              -- Compatibility controllers own close/validation themselves.
              page._close_reason = "action"
              if entry.callback then entry.callback() end
              if live() then page._close_reason = nil end
            else depart("action", entry.callback) end
          end) }
      end
    end
    local tool_row = keep(button_row(tools, 4))
    local action_row = keep(button_row(actions, #actions == 1 and 1 or 2))
    local action_labels = {}
    for index, entry in ipairs(actions) do action_labels[index] = entry.text .. tostring(entry.primary) end
    local action_stamp = table.concat(action_labels, "\0")
    local notice = keep(ui.FrameContainer:new{
      width = ui.width, height = ui.scale(compact and 24 or 42), bordersize = 0, padding = 0,
      ui.block(page._notice or "", ui.width, { size = 13, max_height = ui.scale(compact and 24 or 42) }),
    })
    notice_widget = notice
    local editor_height = composer and composer.field:getSize().h + tool_row:getSize().h + 2 * ui.pad_small or 0
    local body_height = math.max(ui.scale(30), available - head:getSize().h - action_row:getSize().h
      - notice:getSize().h - editor_height - 2 * ui.pad_small)
    local ScrollTextWidget = require("ui/widget/scrolltextwidget")
    body = keep(ScrollTextWidget:new{
      text = editing and tostring(opts.description or "") or current_text,
      width = ui.width, height = body_height,
      face = ui.Font:getFace(opts.monospace and "scfont" or "cfont", editing and 16 or 18),
      dialog = page, alignment = "left", justified = false,
      scroll_by_pan = true,
    })
    page.scroll_widget, page.cropping_widget = body, body
    local rows = { head, body, gap() }
    if composer then
      rows[#rows + 1] = composer.field
      rows[#rows + 1] = gap()
      rows[#rows + 1] = tool_row
    end
    rows[#rows + 1], rows[#rows + 2], rows[#rows + 3] = notice, gap(), action_row
    for index = #layout, 1, -1 do layout[index] = nil end
    for index, row in ipairs(rows) do layout[index] = row end
    if layout.resetLayout then layout:resetLayout() end
    if not editing then
      if opts.pin_end and following then body:scrollToBottom()
      elseif previous_top and previous_lines and #previous_lines > 0 then
        body:scrollToRatio((previous_top - 1) / #previous_lines, false)
      end
    end
    for _, widget in ipairs(old) do free(widget) end
    local body_only = not editing and body_region and previous_actions == action_stamp
    local clean_keyboard = previous_keyboard and previous_keyboard > 0 and keyboard_height == 0
    previous_actions, previous_keyboard = action_stamp, keyboard_height
    if live() then Refresh.request(page, body_only and body_region or nil, clean_keyboard) end
  end
  page.set_notice = function(_, text)
    text = tostring(text or "")
    if page._notice == text then return end
    page._notice = text
    if notice_widget and live() then
      local old = notice_widget[1]
      notice_widget[1] = ui.block(text, ui.width, { size = 13, max_height = notice_widget.height })
      free(old)
      Refresh.request(page, notice_widget.dimen)
    end
  end
  page.set_content = function(_, text, buttons)
    text = require("koshell.ui.viewer").preview(text, nil, opts.pin_end)
    if current_text == text and current_buttons == buttons then return end
    current_text, page.text = text, text
    current_buttons = buttons or current_buttons
    rebuild()
  end
  page._before_close = function()
    if closed then return end
    closed = true
    if composer then composer:close() end
  end
  local fired
  page.onCloseWidget = function(widget)
    widget:_before_close()
    if plugin._chat_page == widget then
      plugin._chat_page, plugin._chat_scroll, plugin._chat_composer, plugin._chat_mode = nil, nil, nil, nil
    end
    for _, item in ipairs(ephemeral) do free(item) end
    ephemeral = {}
    if not fired then
      fired = true
      if opts.on_close then opts.on_close(widget._close_reason or "close") end
    end
  end
  -- A child page can return to this editor with its draft, but secrets are
  -- never saved into general chat drafts or persistent settings until Save.
  plugin._ui_route = function()
    local next_opts = Util.shallow_copy(opts)
    next_opts.back = parent
    page_for(plugin, next_opts, editing)
  end
  rebuild()
  plugin._chat_page, plugin._chat_composer = page, composer
  plugin._chat_mode = editing and "editor" or "viewer"
  ui.UIManager:show(page)
  Refresh.page(plugin, page)
  if composer and opts.keyboard ~= false then composer:show_keyboard() end
  return page
end

function Panels.editor(plugin, opts) return page_for(plugin, opts or {}, true) end
function Panels.view(plugin, opts) return page_for(plugin, opts or {}, false) end

function Panels.number(plugin, opts)
  local options = Util.shallow_copy(opts)
  local factor = tonumber(opts.scale) or 1
  options.input = tostring((tonumber(opts.value) or opts.default or 0) / factor)
  options.input_type = "number"
  options.allow_empty = false
  options.paste_replace = true
  options.validate = function(text)
    local value = tonumber(text)
    local minimum, maximum = (opts.min or 0) / factor, (opts.max or 100) / factor
    if not value or value ~= value or value < minimum or value > maximum
        or math.abs(value * factor - math.floor(value * factor + 0.5)) > 0.000001 then
      return false, string.format(_("Enter a number from %s to %s."), minimum, maximum)
    end
    return true
  end
  options.on_submit = function(text) return opts.on_submit(tonumber(text) * factor) end
  options.on_saved = opts.on_saved and function(text) opts.on_saved(tonumber(text) * factor) end
  return Panels.editor(plugin, options)
end

function Panels.menu(plugin, title, items, opts)
  opts = opts or {}
  if plugin._shell_closed then return nil end
  local ui = App.ui(plugin)
  if not ui then return nil end
  local parent = opts.back or plugin._ui_route or fallback(plugin)
  local rows, content_ui, page = {}, Navigation.content_ui(ui), nil
  local function reopen()
    local options = Util.shallow_copy(opts)
    options.back = parent
    return Panels.menu(plugin, title, items, options)
  end
  if opts.description then
    rows[#rows + 1] = ui.block(opts.description, content_ui.width, { size = 19, max_height = ui.scale(160) })
  end
  for index, item in ipairs(items or {}) do
    local entry = item
    local enabled = not entry.enabled_func or entry.enabled_func()
    local checked = entry.checked_func and entry.checked_func()
    local label = entry.text_func and entry.text_func() or entry.text or ""
    local value = checked and _("Selected") or entry.mandatory
    rows[#rows + 1] = Navigation.row(content_ui, {
      label = label, help = entry.help_text, value = value,
      enabled = enabled, bold = checked,
      action = Navigation.dispatch(plugin, ui, function()
        if not enabled then return end
        local children = entry.sub_item_table_func and entry.sub_item_table_func() or entry.sub_item_table
        if children then Panels.menu(plugin, label, children, { back = reopen }) return end
        if entry.callback then entry.callback(entry) end
        if (plugin._chat_page == page or not plugin._chat_page) and not plugin._shell_closed then
          if entry.keep_menu_open then reopen() else parent() end
        end
      end),
    })
  end
  Navigation.page(plugin, ui, {
    title = title, key = "list:" .. tostring(title), rows = rows,
    back = parent, route = reopen, on_close = opts.on_close,
  })
  page = plugin._chat_page
  page.item_table = items
  return page
end

return Panels
