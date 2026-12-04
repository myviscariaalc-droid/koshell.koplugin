-- A small reading renderer using native text widgets: headings, paragraphs,
-- lists, quotes and fenced code. Each message has one bounded preview budget.
local Markdown = {}
local _ = require("gettext")

local function inline(text)
  return (text:gsub("!%[([^%]]*)%]%([^%)]*%)", "[Image: %1]")
    :gsub("%[([^%]]+)%]%([^%)]*%)", "%1")
    :gsub("%*%*(.-)%*%*", "%1"):gsub("__(.-)__", "%1")
    :gsub("`([^`]+)`", "%1"):gsub("%*([^*]+)%*", "%1"))
end

function Markdown.blocks(text)
  local blocks, lines, kind, fence = {}, {}, nil, nil
  local function flush()
    if #lines > 0 then
      local body = table.concat(lines, "\n")
      blocks[#blocks + 1] = { kind = kind or "paragraph", text = kind == "code" and body or inline(body) }
    end
    lines, kind = {}, nil
  end
  for line in (tostring(text or ""):gsub("\r\n", "\n") .. "\n"):gmatch("(.-)\n") do
    local marker = line:match("^%s*(```)") or line:match("^%s*(~~~)")
    if fence then
      if marker == fence then flush() fence = nil else lines[#lines + 1] = line end
    elseif marker then
      flush()
      kind, fence = "code", marker
    elseif line:match("^%s*$") then
      flush()
    else
      local hashes, heading = line:match("^(#+)%s+(.+)$")
      local bullet = line:match("^%s*[%-%*%+]%s+(.+)$")
      local number, item = line:match("^%s*(%d+[.)])%s+(.+)$")
      local quote = line:match("^%s*>%s?(.*)$")
      if line:match("^%s*%-%-%-+%s*$") or line:match("^%s*___+%s*$") then
        flush()
        blocks[#blocks + 1] = { kind = "rule", text = "" }
      elseif hashes and #hashes <= 6 then
        flush()
        blocks[#blocks + 1] = { kind = "heading", level = #hashes, text = inline(heading) }
      else
        local next_kind = bullet and "list" or number and "list" or quote and "quote" or "paragraph"
        if kind and kind ~= next_kind then flush() end
        kind = next_kind
        lines[#lines + 1] = bullet and "• " .. bullet or number and number .. " " .. item or quote or line
      end
    end
  end
  flush()
  return blocks
end

function Markdown.widget(ui, text, width)
  local rows = { align = "left", source_text = text }
  local remaining = ui.text_height_limit
  local truncated = false
  for _, block in ipairs(Markdown.blocks(text)) do
    local spacing = #rows == 0 and 0 or ui.scale(block.kind == "heading" and 14 or 10)
    local padding = block.kind == "code" and ui.scale(8) or block.kind == "quote" and ui.scale(6) or 0
    local size = block.kind == "heading" and (block.level == 1 and 25 or block.level == 2 and 22 or 20)
      or block.kind == "code" and 16 or 18
    if remaining < spacing + 2 * padding + ui.scale(size * 1.3) then truncated = true break end
    if spacing > 0 then rows[#rows + 1] = ui.VerticalSpan:new{ width = spacing } end
    remaining = remaining - spacing
    local widget
    if block.kind == "rule" then
      widget = ui.FrameContainer:new{
        padding = 0, bordersize = 0, background = ui.outline,
        ui.CenterContainer:new{
          dimen = ui.Geom:new{ w = width, h = ui.border_thin },
          ui.VerticalSpan:new{ width = 0 },
        },
      }
    else
      local body = ui.block(block.text, width - 2 * padding, {
        size = size, font = block.kind == "code" and "scfont"
          or block.kind == "heading" and (ui.serif_bold or "NotoSerif-Bold.ttf")
          or (ui.serif or "NotoSerif-Regular.ttf"),
        bold = block.kind == "heading" and not ui.serif_bold, quiet = block.kind == "quote",
        background = block.kind == "code" and ui.surface or ui.white,
        max_height = math.max(1, remaining - 2 * padding),
      })
      if padding > 0 then
        widget = ui.FrameContainer:new{
          padding = padding, bordersize = 0, radius = ui.scale(4),
          background = block.kind == "code" and ui.surface or ui.white, body,
        }
      else
        widget = body
      end
      if body.line_with_ellipsis then truncated = true end
    end
    rows[#rows + 1] = widget
    remaining = remaining - widget:getSize().h
    if truncated then break end
  end
  if truncated then
    rows[#rows + 1] = ui.text(_("Tap to read the full message"), { size = 13, quiet = true, width = width })
  end
  rows.truncated = truncated
  return ui.VerticalGroup:new(rows)
end

return Markdown
