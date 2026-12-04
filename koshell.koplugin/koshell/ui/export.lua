--[[--
Export a KOShell conversation to a plain-text file on this reader.

The on-screen transcript (Loop:transcript_text) is bounded for display: a long
run's tail is what the reader wants, and it is meant to be read on the page.
An export writes the kept conversation — every turn, every command, its own
thinking — out of the same bounded store: what the reader was able to hold.
A conversation longer than the reader's cap already carries its own "older
lines were dropped" marker in the page, and an export reflects that rather
than pretending to be unbounded.

Where the file lands: KOReader's download folder (the same destination the
transfer browser writes to), so the reader already knows how to find it. The
file is written straight to disk in plain ASCII markers, the same way the
display transcript renders, so any font or editor can show it.

Nothing here spends a token and nothing touches the machine behind the bridge.
]]

local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

-- Default extension. Plain text is the one thing every reader and every editor
-- can show; a future export could offer Markdown alongside it.
local Export = {} --[[ see Export.FILE_EXT below ]]
Export.FILE_EXT = ".txt"

--- The whole conversation *as the reader kept it*, as one plain-text page,
--- oldest to newest. The transcript store is itself bounded, so an
--- export is the kept conversation, with whatever trimming the reader applied
--- already reflected in it. This is deliberately not capped again here.
function Export.as_text(session)
  local lines = {}
  local transcript = (session and session.transcript) or {}
  for _, entry in ipairs(transcript) do
    local text = tostring(entry.text or "")
    if entry.kind == "user" then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "YOU"
      lines[#lines + 1] = text
    elseif entry.kind == "assistant" then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "KOSHELL"
      lines[#lines + 1] = text
    elseif entry.kind == "thinking" then
      lines[#lines + 1] = "KOSHELL — its own thinking"
      lines[#lines + 1] = text
    elseif entry.kind == "tool" then
      lines[#lines + 1] = "  > " .. text
    elseif entry.kind == "error" then
      lines[#lines + 1] = "  ! " .. text
    else
      lines[#lines + 1] = "  " .. text
    end
  end
  return table.concat(lines, "\n")
end

--- A safe file name for an export, from the moment it was made. The timestamp
--- identifies the export; to_file adds a suffix when a name already exists.
function Export.file_name(session)
  local stamp = os.date("%Y%m%d-%H%M%S")
  local words, n = {}, 0
  if session and session.prompt then
    for word in tostring(session.prompt):gmatch("%S+") do
      -- Keep it short and punctuation-free: a prompt is not a file name.
      local clean = word:gsub("[^%w%.%-]", ""):gsub("^%.+", ""):gsub("%.+$", "")
      if clean ~= "" then
        words[#words + 1] = clean
        n = n + 1
        if n >= 3 then break end
      end
    end
  end
  local base = table.concat(words, "-")
  if base == "" then base = "koshell-chat" end
  if #base > 40 then base = base:sub(1, 40) end
  return "koshell-" .. stamp .. "-" .. base .. Export.FILE_EXT
end

--- Write the conversation to `dir`. Returns (path, err): path when it landed,
--- or nil plus a readable sentence when it could not be written.
function Export.to_file(session, dir)
  local text = Export.as_text(session)
  if text == "" then return nil, "there is no conversation to export yet" end
  dir = tostring(dir or "")
  local filename = Export.file_name(session)
  local base = (dir == "" or dir == ".") and filename
    or (dir:sub(-1) == "/" and dir .. filename or dir .. "/" .. filename)
  local path, suffix = base, 1
  while true do
    local existing = io.open(path, "rb")
    if not existing then break end
    existing:close()
    suffix = suffix + 1
    path = base:sub(1, -#Export.FILE_EXT - 1) .. "-" .. suffix .. Export.FILE_EXT
  end
  local handle, open_err = io.open(path, "wb")
  if not handle then
    return nil, "the file could not be created (" .. tostring(open_err or "open failed")
      .. "); is there space on this reader?"
  end
  local ok, write_err = handle:write(text, "\n")
  local closed, close_err = handle:close()
  if not ok or not closed then
    pcall(function() os.remove(path) end)
    return nil, "the export could not be written to storage (" .. tostring(write_err or close_err or "write failed") .. ")"
  end
  -- Make the moment visible: the file's name carries it already.
  Log.dbg("conversation exported to", path)
  return path, nil
end

--- Re-export the folder-lookup the transfer uses, so both land in the same
--- place the reader expects. Kept here rather than pulling in the whole
--- transfer module (which needs dialogs and a browser); the destination rule
--- is the same one.
function Export.dest_dir()
  local ok, reader_settings = pcall(function() return rawget(_G, "G_reader_settings") end)
  if ok and reader_settings and reader_settings.readSetting then
    local downloaded = reader_settings:readSetting("download_dir")
    if type(downloaded) == "string" and Util.trim(downloaded) ~= "" then
      return downloaded
    end
  end
  local ok_util, filemanagerutil = pcall(require, "apps/filemanager/filemanagerutil")
  if ok_util and filemanagerutil and filemanagerutil.getHomeFolder then
    local home = filemanagerutil.getHomeFolder()
    if type(home) == "string" and Util.trim(home) ~= "" then return home end
  end
  return "."
end

return Export
