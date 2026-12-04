--[[--
The switch: an Apple-style toggle, painted for e-ink.

KOReader has no switch widget, so this one is drawn here: a rounded pill with
a round knob. E-ink has no colour to mean "on", so the whole pill turns black
and the knob turns white — the same inversion every e-reader control already
uses — with a thin ring so the "off" pill is still a shape. Painting is row by
row (one `paintRect` per row, a few dozen calls per switch), and the result
shows through an ImageWidget inside a native touch container with a large
hitbox.

The pure parts — where the knob sits, how much of a row a corner takes — are
plain functions at the top: the tests check them, and the painter, with a
borrowed paint target.
]]

local Toggle = {}

Toggle.WIDTH = 46
Toggle.HEIGHT = 28
Toggle.RING = 2

--- Where the knob sits horizontally: right when on, left when off, with the
--- same margin all round.
function Toggle.knob_x(track_width, knob_width, on)
  local margin = math.max(1, math.floor((Toggle.HEIGHT - knob_width) / 2))
  if on then return track_width - knob_width - margin end
  return margin
end

--- How much of one row a rounded corner takes away. `y` is the row (0-based),
--- `h` the height, `radius` the corner radius. 0 in the straight middle; the
--- circle's own equation in the corners, rounded to the flatter side — an
--- e-ink pixel is a pixel.
function Toggle.row_inset(y, h, radius)
  local center = y + 0.5
  local distance = math.min(center, h - center)
  if distance >= radius then return 0 end
  local depth = radius - distance
  return radius - math.sqrt(math.max(0, radius * radius - depth * depth))
end

--- Fill a rounded rectangle into `bb` with `color`. Returns the number of
--- paint calls — the tests use that to prove it is bounded row-painting.
function Toggle.paint_rounded(bb, x, y, w, h, radius, color)
  local calls = 0
  for row = 0, h - 1 do
    local inset = math.floor(Toggle.row_inset(row, h, radius) + 0.5)
    local width = w - 2 * inset
    if width > 0 then
      bb:paintRect(x + inset, y + row, width, 1, color)
      calls = calls + 1
    end
  end
  return calls
end

--- Fill a circle into `bb`, one row at a time.
function Toggle.paint_circle(bb, cx, cy, radius, color)
  local calls = 0
  for row = 0, radius * 2 - 1 do
    local dy = radius - (row + 0.5)
    local half = math.sqrt(math.max(0, radius * radius - dy * dy))
    local width = math.floor(half * 2 + 0.5)
    if width > 0 then
      bb:paintRect(math.floor(cx - width / 2), cy - radius + row, width, 1, color)
      calls = calls + 1
    end
  end
  return calls
end

--- Paint the whole switch (track and knob) into a paint target.
function Toggle.paint_into(bb, on, width, height, black, white)
  width = width or Toggle.WIDTH
  height = height or Toggle.HEIGHT
  black = black or 0
  white = white or 15
  local radius = math.floor(height / 2)
  if on then
    Toggle.paint_rounded(bb, 0, 0, width, height, radius, black)
  else
    Toggle.paint_rounded(bb, 0, 0, width, height, radius, black)
    Toggle.paint_rounded(bb, Toggle.RING, Toggle.RING,
      width - 2 * Toggle.RING, height - 2 * Toggle.RING,
      math.max(1, radius - Toggle.RING), white)
  end
  local knob_radius = math.max(2, math.floor((height - 6) / 2))
  local knob = knob_radius * 2
  local knob_x = Toggle.knob_x(width, knob, on)
  local knob_y = math.floor((height - knob) / 2)
  Toggle.paint_circle(bb, knob_x + knob_radius, knob_y + knob_radius,
    knob_radius, on and white or black)
  return bb
end

--- The switch as a BlitBuffer, or nil where there is no framebuffer (a test
--- harness, a desktop): callers fall back to a words button, so a switch is
--- never a crash.
function Toggle.image(on, width, height)
  local ok, Blitbuffer = pcall(require, "ffi/blitbuffer")
  if not ok or not Blitbuffer then return nil end
  width = width or Toggle.WIDTH
  height = height or Toggle.HEIGHT
  local bb = Blitbuffer.new(width, height, Blitbuffer.TYPE_BB8)
  if bb.fill then pcall(function() bb:fill(Blitbuffer.COLOR_WHITE) end) end
  Toggle.paint_into(bb, on, width, height,
    Blitbuffer.COLOR_BLACK or 0, Blitbuffer.COLOR_WHITE or 15)
  return bb
end

--- The switch as a tappable image, or nil when painting is unavailable so the
--- settings sheet can use a words button. `on_tap` flips and rebuilds the sheet.
function Toggle.widget(on, on_tap, width, height)
  local ok, ImageWidget = pcall(require, "ui/widget/imagewidget")
  if not ok then return nil end
  local InputContainer = require("ui/widget/container/inputcontainer")
  local CenterContainer = require("ui/widget/container/centercontainer")
  local Geom = require("ui/geometry")
  local GestureRange = require("ui/gesturerange")
  local Screen = require("device").screen
  local function scale(value) return Screen.scaleBySize and Screen:scaleBySize(value) or value end
  width, height = width or scale(Toggle.WIDTH), height or scale(Toggle.HEIGHT)
  local bb = Toggle.image(on, width, height)
  if not bb then return nil end
  local target = Geom:new{ w = width + scale(12), h = math.max(height, scale(44)) }
  -- Button.icon expects an icon NAME. Passing an ImageWidget there reaches
  -- IconWidget's string concatenation and crashes the native settings page.
  -- Embed the image directly, with its own large native gesture hitbox.
  local widget = InputContainer:new{
    dimen = target, callback = on_tap,
    CenterContainer:new{
      dimen = target,
      ImageWidget:new{ image = bb, width = width, height = height },
    },
  }
  widget.ges_events = {
    Flip = { GestureRange:new{ ges = "tap", range = function() return widget.dimen end } },
  }
  widget.onFlip = function()
    if on_tap then on_tap() end
    return true
  end
  return widget
end

return Toggle
