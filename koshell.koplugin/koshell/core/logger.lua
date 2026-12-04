--[[--
Logging for KOShell.

Everything goes to KOReader's own logger when debug is on, and to a ring buffer
that the Settings screen can show, so a reader on a device with no terminal can
still see what happened.
]]

local logger = require("logger")

local Log = {
  DEBUG = false,
  LIMIT = 200,
  lines = {},
}

local function record(level, text)
  local stamp = os.date("%H:%M:%S")
  Log.lines[#Log.lines + 1] = stamp .. " " .. level .. " " .. text
  if #Log.lines > Log.LIMIT then
    table.remove(Log.lines, 1)
  end
end

local function render(parts)
  local out = {}
  for index = 1, #parts do
    local value = parts[index]
    if type(value) == "table" then
      local ok, encoded = pcall(function() return require("json").encode(value) end)
      out[index] = ok and encoded or "(table)"
    else
      out[index] = tostring(value)
    end
  end
  return table.concat(out, " ")
end

function Log.set_debug(enabled)
  Log.DEBUG = enabled and true or false
end

function Log.dbg(...)
  local text = render({ ... })
  record("dbg", text)
  if Log.DEBUG then
    logger.dbg("[koshell] " .. text)
  end
end

function Log.info(...)
  local text = render({ ... })
  record("info", text)
  logger.info("[koshell] " .. text)
end

function Log.warn(...)
  local text = render({ ... })
  record("warn", text)
  logger.warn("[koshell] " .. text)
end

function Log.err(...)
  local text = render({ ... })
  record("err", text)
  logger.err("[koshell] " .. text)
end

function Log.recent(count)
  count = math.min(count or 40, #Log.lines)
  local out = {}
  for index = #Log.lines - count + 1, #Log.lines do
    if Log.lines[index] then out[#out + 1] = Log.lines[index] end
  end
  if #out == 0 then out[1] = "Nothing logged yet." end
  return table.concat(out, "\n")
end

function Log.clear()
  Log.lines = {}
end

return Log
