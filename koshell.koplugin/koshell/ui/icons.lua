-- Monochrome controls with ASCII fallbacks for readers with limited fonts.
local Icons = {}

Icons.FACE = "cfont"
Icons.PROBE_SIZE = 16
Icons.STYLES = { "symbols", "plain" }
Icons.set = {
  thinking   = { symbol = "◌", plain = "..", label = "preparing a response" },
  reasoning  = { symbol = "❂", plain = "*", label = "response details" },
  compacting = { symbol = "≡", plain = "=", label = "shortening the conversation" },
  waiting    = { symbol = "◷", plain = "...", label = "waiting" },
  approval   = { symbol = "!", plain = "!", label = "waiting for approval" },
  question   = { symbol = "?", plain = "?", label = "waiting for an answer" },
  retry      = { symbol = "↻", plain = "~", label = "retrying" },
  switched   = { symbol = "⇄", plain = "<>", label = "switching provider" },
  done       = { symbol = "✓", plain = "ok", label = "completed" },
  failed     = { symbol = "×", plain = "x", label = "failed" },
  stopped    = { symbol = "■", plain = "[]", label = "stopped" },
  parked     = { symbol = "Ⅱ", plain = "||", label = "ready to resume" },
  command    = { symbol = "▶", plain = ">", label = "a command on the computer" },
  device     = { symbol = "▢", plain = "[d]", label = "a command on this reader" },
  tool       = { symbol = "›", plain = ">", label = "a tool action" },
  read       = { symbol = "▤", plain = "r", label = "reading a file" },
  write      = { symbol = "✎", plain = "w", label = "writing a file" },
  folder     = { symbol = "/", plain = "/", label = "a folder" },
  search     = { symbol = "⌕", plain = "?", label = "searching" },
  web        = { symbol = "◎", plain = "@", label = "a web page" },
  remove     = { symbol = "×", plain = "x", label = "deleting a file" },
  memory     = { symbol = "▣", plain = "s", label = "saved" },
  session    = { symbol = "❝", plain = '"', label = "a conversation" },
  resume     = { symbol = "▶", plain = ">", label = "resuming" },
  steer      = { symbol = "→", plain = "->", label = "a follow-up" },
  sidebar    = { symbol = "☰", plain = "=", label = "saved chats" },
  settings   = { symbol = "≡", plain = "=", label = "settings" },
  safety     = { symbol = "▣", plain = "[s]", label = "permissions" },
  plan       = { symbol = "▦", plain = "[p]", label = "plan mode" },
  swarm      = { symbol = "⁂", plain = "***", label = "several runs" },
  warning    = { symbol = "!", plain = "!", label = "a warning" },
}

local chosen = {}
local probe_face, probe_tried, spin_frames

local function normalize_style(style)
  return style == "plain" and "plain" or "symbols"
end

function Icons.style()
  local ok, Settings = pcall(require, "koshell.core.settings")
  if not ok or type(Settings) ~= "table" then return "symbols" end
  local loaded, values = pcall(Settings.values)
  return normalize_style(loaded and type(values) == "table" and values.icon_style or nil)
end

function Icons.codepoints(text)
  local codes = {}
  local index, length = 1, #text
  while index <= length do
    local byte = text:byte(index)
    local size, code = 1, byte
    if byte >= 240 then size, code = 4, byte - 240
    elseif byte >= 224 then size, code = 3, byte - 224
    elseif byte >= 192 then size, code = 2, byte - 192 end
    for offset = 1, size - 1 do
      local next_byte = text:byte(index + offset)
      if not next_byte or next_byte < 128 or next_byte >= 192 then
        size, code = 1, byte
        break
      end
      code = code * 64 + next_byte - 128
    end
    codes[#codes + 1] = code
    index = index + size
  end
  return codes
end

function Icons.font_module()
  local ok, Font = pcall(require, "ui/font")
  if ok and type(Font) == "table" and type(Font.getFace) == "function" then return Font end
end

function Icons.face()
  if probe_tried then return probe_face end
  probe_tried = true
  local Font = Icons.font_module()
  if not Font then return nil end
  local ok, face = pcall(Font.getFace, Font, Icons.FACE, Icons.PROBE_SIZE)
  if ok and type(face) == "table" then probe_face = face end
  return probe_face
end

local function face_has(face, codes)
  if type(face) ~= "table" or not face.ftsize then return false end
  -- Native FreeType faces are LuaJIT cdata; test doubles may be tables.
  local loaded, has_glyph = pcall(function() return face.ftsize.hasGlyph end)
  if not loaded or type(has_glyph) ~= "function" then return false end
  for _, code in ipairs(codes) do
    local ok, has = pcall(has_glyph, face.ftsize, code)
    if not ok or not has then return false end
  end
  return true
end

function Icons.can_draw(text)
  local base = Icons.face()
  if not base then return nil, "the fonts could not be inspected" end
  local codes = Icons.codepoints(text)
  if #codes == 0 then return false, "empty text" end
  if face_has(base, codes) then return true, "the text font" end
  local Font = Icons.font_module()
  for _, name in pairs(Font and Font.fallbacks or {}) do
    local ok, face = pcall(Font.getFace, Font, name, base.orig_size or Icons.PROBE_SIZE)
    if ok and face_has(face, codes) then return true, tostring(name) end
  end
  return false, "no suitable glyph in the fallback fonts"
end

function Icons.pick(chain, style)
  if type(chain) ~= "table" then return nil, nil end
  local order = normalize_style(style) == "plain" and { "plain" } or { "symbol", "plain" }
  local untestable = Icons.face() == nil
  for _, tier in ipairs(order) do
    local glyph = chain[tier]
    if glyph and (untestable or Icons.can_draw(glyph)) then return glyph, tier end
  end
  return nil, nil
end

function Icons.get(name, style)
  local chain = Icons.set[name]
  if not chain then return "" end
  style = normalize_style(style or Icons.style())
  local key = tostring(name) .. "|" .. style
  if chosen[key] == nil then chosen[key] = Icons.pick(chain, style) or "" end
  return chosen[key]
end

function Icons.line(name, text, style)
  local glyph = Icons.get(name, style)
  text = tostring(text or "")
  if glyph == "" then return text end
  if text == "" then return glyph end
  return glyph .. " " .. text
end

Icons.spin_sets = {
  { tier = "symbol", frames = { "◐", "◓", "◑", "◒" } },
  { tier = "symbol", frames = { "◜", "◝", "◞", "◟" } },
  { tier = "plain", frames = { "-", "\\", "|", "/" } },
}

function Icons.spinner_frames(style)
  style = normalize_style(style or Icons.style())
  spin_frames = spin_frames or {}
  if spin_frames[style] then return spin_frames[style] end
  for _, set in ipairs(Icons.spin_sets) do
    if style ~= "plain" or set.tier == "plain" then
      local usable = true
      for _, frame in ipairs(set.frames) do
        if not Icons.pick({ [set.tier] = frame }, style) then usable = false break end
      end
      if usable then spin_frames[style] = set.frames return set.frames end
    end
  end
  spin_frames[style] = { "-", "\\", "|", "/" }
  return spin_frames[style]
end

function Icons.spin(step, style)
  local frames = Icons.spinner_frames(style)
  return frames[(math.floor(tonumber(step) or 0) % #frames) + 1]
end

function Icons.report(style)
  local names, rows = {}, {}
  for name in pairs(Icons.set) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local chain = Icons.set[name]
    local glyph, tier = Icons.pick(chain, style or Icons.style())
    rows[#rows + 1] = { name = name, label = chain.label,
      glyph = glyph or "", tier = tier or "none", symbol = chain.symbol, plain = chain.plain }
  end
  return rows
end

function Icons.reset()
  chosen, spin_frames = {}, nil
  probe_face, probe_tried = nil, false
end

return Icons
