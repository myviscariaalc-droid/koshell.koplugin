--[[--
Showing text to the reader: answers, transcripts, command output, logs.

One function, because they all want the same thing: a scrollable page with a few
buttons at the bottom. The text is selectable and searchable (TextViewer's own
"Find"), which matters when a command printed 200 lines you want to copy from.
]]

local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local Viewer = {}

Viewer.MAX_CHARS = 200000

-- Bounds are bytes; keep the edge on a complete UTF-8 character.
function Viewer.preview(text, limit, pin_end)
  text = tostring(text or "")
  limit = math.max(1, math.floor(tonumber(limit) or Viewer.MAX_CHARS))
  if #text <= limit then return text end
  if pin_end then
    local start = #text - limit + 1
    while start <= #text do
      local byte = text:byte(start)
      if byte < 128 or byte >= 192 then break end
      start = start + 1
    end
    return "[showing the newest part of a longer text]\n\n" .. text:sub(start)
  end
  local cut, start = limit, limit
  while start > 1 do
    local byte = text:byte(start)
    if byte < 128 or byte >= 192 then break end
    start = start - 1
  end
  local lead = text:byte(start)
  local size = lead < 128 and 1 or lead < 224 and 2 or lead < 240 and 3 or 4
  if start + size - 1 > cut then cut = start - 1 end
  return text:sub(1, cut) .. "\n\n[showing the first part of a longer text]"
end

function Viewer.normalize_buttons(buttons)
  local out = {}
  for _, button in ipairs(buttons or {}) do
    if button.text then out[#out + 1] = button
    else
      for _, child in ipairs(Viewer.normalize_buttons(button)) do out[#out + 1] = child end
    end
  end
  return out
end

--- Turn { {text=, callback=}, ... } into the rows TextViewer expects, two to a
--- row, so the buttons stay big enough to hit on a small screen.
local function rows_of(buttons)
  local rows, row = {}, {}
  for _, button in ipairs(buttons or {}) do
    row[#row + 1] = { text = button.text, callback = button.callback }
    if #row == 2 then
      rows[#rows + 1] = row
      row = {}
    end
  end
  if #row > 0 then rows[#rows + 1] = row end
  return rows
end

--- opts: title, text, buttons = { {text, callback, is_close}, ... },
--- monospace (command output), on_close
function Viewer.show(opts)
  opts = opts or {}
  local Panels = require("koshell.ui.panels")
  local plugin = Panels.owner(opts.plugin)
  if plugin then
    local options = require("koshell.core.util").shallow_copy(opts)
    options.text = Viewer.preview(opts.text, Viewer.MAX_CHARS, opts.pin_end)
    return Panels.view(plugin, options)
  end
  local text = Viewer.preview(tostring(opts.text or ""), Viewer.MAX_CHARS, opts.pin_end)

  local buttons = {}
  for _, button in ipairs(Viewer.normalize_buttons(opts.buttons)) do
    buttons[#buttons + 1] = button
  end
  local has_close = false
  for index, button in ipairs(buttons) do
    if button.is_close or button.text == _("Close") then has_close = true end
  end
  if not has_close then
    buttons[#buttons + 1] = { text = _("Close"), is_close = true }
  end

  local dialog, close_reason
  local rows = {}
  for _, row in ipairs(rows_of(buttons)) do
    local built = {}
    for _, button in ipairs(row) do
      built[#built + 1] = {
        text = button.text,
        callback = function()
          close_reason = button.callback and "action" or "close"
          UIManager:close(dialog)
          if button.callback then button.callback() end
        end,
      }
    end
    rows[#rows + 1] = built
  end

  dialog = TextViewer:new{
    title = opts.title or "",
    text = text,
    text_type = opts.monospace and "code" or "general",
    alignment = "left",
    justified = false,
    buttons_table = rows,
    show_menu = true,
  }
  if opts.on_close then
    -- Fired once, whether the widget is closed through onClose or torn down
    -- through onCloseWidget: KOShell re-opens screens from here (the approval
    -- dialog, the live progress page), and firing twice would double them up.
    local original_on_close = dialog.onClose
    local original_on_close_widget = dialog.onCloseWidget
    local fired = false
    local function fire()
      if fired then return end
      fired = true
      opts.on_close(close_reason or "close")
    end
    dialog.onClose = function(self)
      if original_on_close then original_on_close(self) end
      fire()
    end
    dialog.onCloseWidget = function(self)
      if original_on_close_widget then original_on_close_widget(self) end
      fire()
    end
  end
  UIManager:show(dialog)
  -- Transcripts and logs may request the newest end. Individual answers open
  -- at their beginning so the reader can follow the whole response.
  if opts.pin_end and dialog.scroll_widget then
    pcall(function() dialog.scroll_widget:scrollToBottom() end)
  end
  return dialog
end

--- A one-liner: a short message with a single Close button.
function Viewer.message(title, text)
  return Viewer.show{ title = title, text = text }
end

return Viewer
