-- The empty conversation uses the same type and controls as the chat itself.
local Controls = require("koshell.ui.controls")
local _ = require("gettext")
local Atelier = {}

local function gap(ui, height)
  return ui.VerticalSpan:new{ width = math.max(0, height) }
end

local function centered(ui, widget, width)
  return ui.CenterContainer:new{
    dimen = ui.Geom:new{ w = width, h = widget:getSize().h }, widget,
  }
end

function Atelier.heading(ui, opts)
  opts = opts or {}
  return centered(ui, ui.text(_("New chat"), {
    font = ui.serif or "NotoSerif-Regular.ttf", size = opts.compact and 27 or 34, width = ui.width,
  }), ui.width)
end

function Atelier.shortcuts(ui, opts)
  opts = opts or {}
  local width = math.max(1, ui.width)
  local suggestions = opts.suggestions or {}
  local count = math.min(4, #suggestions)
  local gutter = ui.scale(6)
  local columns = width >= ui.scale(480) and 4 or 2
  local button_width = math.max(1, math.floor((width - (columns - 1) * gutter) / columns))
  local shortcut_rows = { align = "left" }
  for first = 1, count, columns do
    local buttons = {}
    for index = first, math.min(first + columns - 1, count) do
      local item = suggestions[index]
      if #buttons > 0 then buttons[#buttons + 1] = ui.HorizontalSpan:new{ width = gutter } end
      buttons[#buttons + 1] = Controls.button(ui, item.label or "", function()
        if opts.on_select then opts.on_select(item) end
      end, {
        width = button_width, height = ui.scale(34), size = 12,
        outline = true, radius = ui.scale(17), label_padding = ui.scale(4),
      })
    end
    shortcut_rows[#shortcut_rows + 1] = ui.HorizontalGroup:new(buttons)
    if first + columns <= count then shortcut_rows[#shortcut_rows + 1] = gap(ui, gutter) end
  end
  return ui.VerticalGroup:new(shortcut_rows)
end

function Atelier.welcome(ui, opts)
  local built = centered(ui, Atelier.heading(ui, opts), ui.width)
  built.atelier_welcome = true
  return built
end

return Atelier
