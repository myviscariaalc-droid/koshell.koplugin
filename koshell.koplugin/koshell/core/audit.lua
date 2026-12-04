--[[--
KOShell's own record of what it asked the server to do.

The bridge keeps its own audit log (that is the authoritative one, written by the
machine that runs the commands). This is the reader's copy: what the AI asked
for, what you approved or skipped, and what came back. It is a JSON-lines file
next to KOReader's settings, so it can be read from a desktop too.
]]

local DataStorage = require("datastorage")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local Audit = {}

Audit.LIMIT = 400
-- The file itself is rotated too: otherwise reading the whole file on every
-- open gets slower forever, and a multi-year log can still OOM the reader.
Audit.MAX_FILE_LINES = 2000
Audit.path = DataStorage:getSettingsDir() .. "/koshell_audit.jsonl"
Audit.entries = {}

local function encode(entry)
  local ok, encoded = pcall(function() return require("json").encode(entry) end)
  if ok and type(encoded) == "string" then return encoded end
  return nil
end

--- Read the tail of the file into memory, so the viewer does not have to parse
--- a growing file every time it is opened. Only the last LIMIT lines are
--- kept, so this is O(LIMIT) even for a huge file.
function Audit.load()
  Audit.entries = {}
  local handle = io.open(Audit.path, "r")
  if not handle then return Audit.entries end
  local lines = {}
  for line in handle:lines() do
    lines[#lines + 1] = line
    if #lines > Audit.LIMIT then table.remove(lines, 1) end
  end
  handle:close()
  for _, line in ipairs(lines) do
    local ok, decoded = pcall(function() return require("json").decode(line) end)
    if ok and type(decoded) == "table" then
      Audit.entries[#Audit.entries + 1] = decoded
    end
  end
  return Audit.entries
end

--- Count lines without loading them, for rotation decisions.
local function count_lines(path)
  local handle = io.open(path, "r")
  if not handle then return 0 end
  local count = 0
  for _ in handle:lines() do count = count + 1 end
  handle:close()
  return count
end

--- Keep only the last keep lines of the file.
local function rotate_file(path, keep)
  local handle = io.open(path, "r")
  if not handle then return end
  local lines = {}
  for line in handle:lines() do
    lines[#lines + 1] = line
    if #lines > keep then table.remove(lines, 1) end
  end
  handle:close()
  local out = io.open(path, "w")
  if not out then return end
  for _, line in ipairs(lines) do out:write(line, "\n") end
  out:close()
end

function Audit.record(entry)
  entry = entry or {}
  entry.time = entry.time or os.date("%Y-%m-%d %H:%M:%S")
  Audit.entries[#Audit.entries + 1] = entry
  if #Audit.entries > Audit.LIMIT then table.remove(Audit.entries, 1) end

  local encoded = encode(entry)
  if not encoded then return entry end
  local handle = io.open(Audit.path, "a")
  if not handle then
    Log.warn("could not write the local audit log at " .. Audit.path)
    return entry
  end
  handle:write(encoded, "\n")
  handle:close()
  -- Lazily rotate: checking every write would re-read the file each time.
  Audit._writes_since_check = (Audit._writes_since_check or 0) + 1
  if #Audit.entries >= Audit.LIMIT and Audit._writes_since_check >= 100 then
    Audit._writes_since_check = 0
    if count_lines(Audit.path) > Audit.MAX_FILE_LINES then
      rotate_file(Audit.path, Audit.LIMIT)
    end
  end
  return entry
end

function Audit.as_text(count)
  if #Audit.entries == 0 then
    Audit.load()
  end
  if #Audit.entries == 0 then
    return "Nothing has been asked of the server yet."
  end
  local limit = math.min(count or 60, #Audit.entries)
  local lines = {}
  for index = #Audit.entries - limit + 1, #Audit.entries do
    local entry = Audit.entries[index]
    if entry then
      local what = entry.tool or entry.event or "?"
      local detail = entry.detail or entry.summary or entry.command or ""
      lines[#lines + 1] = string.format("%s  %-14s %s", tostring(entry.time or ""),
        tostring(what), Util.one_line(detail, 90))
      if entry.result and entry.result ~= "" then
        lines[#lines + 1] = "      -> " .. Util.one_line(entry.result, 90)
      end
    end
  end
  return table.concat(lines, "\n")
end

function Audit.clear()
  Audit.entries = {}
  os.remove(Audit.path)
end

return Audit
