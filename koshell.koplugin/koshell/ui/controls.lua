-- Small, fixed-size touch controls made from KOReader's drawing primitives.
-- Their measured size includes all padding, so a label cannot move its hitbox.
local Controls = {}

function Controls.button(ui, text, callback, opts)
  opts = opts or {}
  local width = math.max(1, opts.width or ui.touch_height * 2)
  local height = opts.height or ui.touch_height
  local border = opts.outline and ui.border_thin or 0
  local label_padding = opts.label_padding or ui.pad_default
  local function display(value)
    return tostring(opts.label_text or value) .. (opts.dropdown and " ▾" or "")
  end
  local visual
  if opts.icon then
    visual = require("ui/widget/iconwidget"):new{
      icon = opts.icon,
      width = ui.scale(opts.icon_size or 20), height = ui.scale(opts.icon_size or 20),
      rotation_angle = opts.rotation or 0,
    }
  else
    visual = ui.TextWidget:new{
      text = display(text),
      face = ui.Font:getFace("cfont", opts.size or 16),
      bold = opts.primary or opts.bold or false,
      fgcolor = opts.primary and ui.white or opts.quiet and (ui.ink_muted or ui.outline) or ui.black,
      max_width = math.max(1, width - 2 * (label_padding + border)),
    }
  end
  local center = ui.CenterContainer:new{
    dimen = ui.Geom:new{ w = width - 2 * border, h = height - 2 * border },
    visual,
  }
  local frame = ui.FrameContainer:new{
    padding = 0, bordersize = border, color = ui.border_color or ui.outline,
    background = opts.primary and ui.black or opts.background or opts.subtle and ui.surface or ui.white,
    radius = opts.square and 0 or opts.circle and math.floor(height / 2) or opts.radius or ui.radius_card,
    center,
  }
  local control = ui.InputContainer:new{
    dimen = ui.Geom:new{ w = width, h = height },
    text = text, callback = callback, enabled = opts.enabled ~= false,
    frame,
  }
  control.ges_events = {
    Activate = { ui.GestureRange:new{
      ges = "tap", range = function() return control.dimen end,
    } },
  }
  function control:onActivate()
    if self.enabled and self.callback then self.callback() end
    return true
  end
  function control:setText(value)
    self.text = value
    if not opts.icon then visual:setText(display(value)) end
  end
  return control
end

return Controls
