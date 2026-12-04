--[[--
Small helpers shared by the rest of KOShell. Nothing here knows about KOReader,
so it is also the easiest part to test on its own.
]]

local Util = {}

function Util.trim(value)
  if type(value) ~= "string" then return value end
  return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

function Util.is_empty(value)
  return type(value) ~= "string" or Util.trim(value) == ""
end

function Util.starts_with(text, prefix)
  return type(text) == "string" and type(prefix) == "string"
    and text:sub(1, #prefix) == prefix
end

function Util.ends_with(text, suffix)
  return type(text) == "string" and type(suffix) == "string"
    and #suffix <= #text and text:sub(-#suffix) == suffix
end

--- Split on a plain separator. Returns a table (never empty: an empty input
--- gives one empty field, which is what callers expect when parsing).
function Util.split(text, separator)
  local fields = {}
  local pattern = "([^" .. separator .. "]+)"
  for field in tostring(text or ""):gmatch(pattern) do
    fields[#fields + 1] = field
  end
  return fields
end

function Util.count(t)
  local total = 0
  if type(t) == "table" then
    for _ in pairs(t) do total = total + 1 end
  end
  return total
end

function Util.shallow_copy(t)
  local copy = {}
  for key, value in pairs(t or {}) do copy[key] = value end
  return copy
end

--- Merge: later tables win. Used for defaults < configuration.lua < settings.
function Util.merge(...)
  local merged = {}
  for _, layer in ipairs({ ... }) do
    if type(layer) == "table" then
      for key, value in pairs(layer) do
        if type(value) == "table" and type(merged[key]) == "table" then
          merged[key] = Util.merge(merged[key], value)
        else
          merged[key] = value
        end
      end
    end
  end
  return merged
end

function Util.clamp(value, low, high)
  value = tonumber(value) or low
  if value < low then return low end
  if value > high then return high end
  return value
end

function Util.join_url(base, path)
  base = tostring(base or ""):gsub("/+$", "")
  if path == nil or path == "" then return base end
  if path:sub(1, 1) ~= "/" then path = "/" .. path end
  return base .. path
end

--- Percent-encode one query value (a file path with spaces, a `#` or `?`
--- must not change what the bridge reads as the path). Every byte outside
--- the unreserved set is written `%XX`; a space is `%20`, never `+`.
function Util.url_encode(value)
  return tostring(value or ""):gsub("([^%w%-%._~])", function(char)
    return string.format("%%%02X", char:byte())
  end)
end

--- "12s", "1m 20s", "1.4s": durations as a person would say them.
function Util.format_seconds(seconds)
  seconds = tonumber(seconds) or 0
  if seconds < 1 then
    return string.format("%.1fs", seconds)
  end
  if seconds < 60 then
    return string.format("%ds", math.floor(seconds + 0.5))
  end
  local minutes = math.floor(seconds / 60)
  local rest = math.floor(seconds % 60)
  return string.format("%dm %ds", minutes, rest)
end

function Util.format_bytes(bytes)
  bytes = tonumber(bytes) or 0
  if bytes < 1024 then return bytes .. " B" end
  if bytes < 1024 * 1024 then return string.format("%.1f kB", bytes / 1024) end
  return string.format("%.1f MB", bytes / (1024 * 1024))
end

--- A whole number, grouped in thousands: 1284 -> "1,284". For meter labels
--- (tokens, lines) where "1284" is hard to read and a rounded "1.3k" is
--- too fuzzy.
function Util.format_number(value)
  value = tonumber(value) or 0
  value = math.floor(value + 0.5)
  if value < 0 then return "-" .. Util.format_number(-value) end
  local s = tostring(value)
  local out = {}
  while #s > 3 do
    out[#out + 1] = s:sub(-3)
    s = s:sub(1, -4)
  end
  out[#out + 1] = s
  local rev = {}
  for i = #out, 1, -1 do rev[#rev + 1] = out[i] end
  return table.concat(rev, ",")
end

-- Byte bounds must end at a complete UTF-8 character.
function Util.prefix(text, limit)
  text = tostring(text or "")
  limit = math.max(0, math.floor(tonumber(limit) or #text))
  if #text <= limit then return text end
  local start = limit
  while start > 0 and text:byte(start) >= 128 and text:byte(start) < 192 do start = start - 1 end
  if start == 0 then return "" end
  local lead = text:byte(start)
  local size = lead < 128 and 1 or lead < 224 and 2 or lead < 240 and 3 or 4
  if start + size - 1 > limit then limit = start - 1 end
  return text:sub(1, limit)
end

--- One line, safe to put in a status message or a dialog title.
function Util.one_line(text, limit)
  text = tostring(text or ""):gsub("%s+", " ")
  text = Util.trim(text)
  limit = limit or 90
  if #text > limit then
    text = Util.prefix(text, limit - 3) .. "..."
  end
  return text
end

--- Shorten a command for a status line while keeping both ends, which is where
--- the meaning usually is ("python3 -m pytest tests/ -k smoke").
function Util.shorten_command(command, limit)
  command = tostring(command or ""):gsub("%s+", " ")
  limit = limit or 60
  if #command <= limit then return command end
  local head = math.floor((limit - 3) * 0.6)
  local tail = limit - 3 - head
  return command:sub(1, head) .. "..." .. command:sub(-tail)
end

--- Cut text to a limit and say so, rather than silently losing the end.
function Util.truncate(text, limit, what)
  text = tostring(text or "")
  limit = limit or 8000
  if #text <= limit then return text, false end
  local note = "\n[... " .. (what or "text") .. " cut at " .. limit
    .. " characters; there were " .. #text .. " ...]"
  return text:sub(1, limit) .. note, true
end

--- A short summary of a longer line of reasoning: the first complete sentence
--- (a reasoning block, a rationale), capped so it fits one quiet line. Unlike
--- one_line it does not show "..." — it is a summary, not a cut.
function Util.summary(text, limit)
  text = Util.trim(tostring(text or ""))
  limit = limit or 120
  -- The first sentence: a . ! or ? that ends at whitespace or the end of text.
  -- A long chain-of-thought reads as its first, usually most decisive, claim.
  local s = text:match("^(.-[.?!])%s")
  if not s then
    -- No sentence end mid-text (one long claim, or no punctuation): take it up
    -- to the limit if it overruns, and never show a "..." — this is a summary.
    if #text > limit then text = text:sub(1, limit) end
  else
    text = s
  end
  text = text:gsub("%s+", " ")
  return Util.trim(text)
end

function Util.mask(secret)
  secret = tostring(secret or "")
  if secret == "" then return "(none)" end
  if #secret <= 8 then return "(" .. #secret .. " characters)" end
  return secret:sub(1, 4) .. "..." .. secret:sub(-4)
end

--- Cline-style @mentions: "@path" pulls that file or folder into the message.
--- Returns the expanded text plus the list of paths found. Only @-words that
--- look like paths (they contain a slash or a dot) are treated as mentions, so
--- "hey @friend" is left alone.
function Util.mentions(text)
  local found = {}
  local seen = {}
  local expanded = tostring(text or ""):gsub("@(%S+)", function(word)
    local clean = word:gsub("[%p%s]+$", "")
    if clean == "" or not clean:find("[/.]") then return "@" .. word end
    if not seen[clean] then
      seen[clean] = true
      found[#found + 1] = clean
    end
    return "@" .. word
  end)
  return expanded, found
end

--- Quote a string for POSIX shells (single quotes, with the shell's own escape
--- for a quote inside). Used for paths and commands that end up in an
--- `sh -c` line, so a space or a quote cannot change what runs.
function Util.shell_quote(value)
  return "'" .. tostring(value or ""):gsub("'", "'\\''") .. "'"
end

function Util.now()
  return os.time()
end

return Util
