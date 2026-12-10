--[[--
Saved sessions: the readable record of what a session did.

A session is saved as the transcript (what you asked, what the AI said, which
commands ran and what they printed) plus its final answer. The raw conversation
is stored separately in a bounded snapshot for continuing on an e-reader.
Each new chat also keeps a bounded continuation snapshot. Older records can
be continued using the saved conversation as context.
]]

local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")
local Settings = require("koshell.core.settings")
local Client = require("koshell.bridge.client")
local Titles = require("koshell.core.chat_titles")

local Sessions = {}

Sessions.dir = DataStorage:getSettingsDir() .. "/koshell_sessions"
Sessions.LIMIT = 0 -- Chats are kept until explicitly deleted.
-- How much display text one saved chat may hand to the viewer, whether it was
-- rendered here or on the machine: bounded on both sides, so opening a chat
-- in the history is always one small page — never a memory event.
Sessions.REMOTE_TEXT_CHARS = 100000
-- Two bounds that exist for the same reason: a long-run session checkpoints
-- every 20 rounds, so save() and list() run over and over inside one chat.
-- Without them the save path JSON-encoded a whole transcript (up to ~1.2 MB)
-- and list() decoded every session file in the folder (40 files, tens of MB)
-- each time -- repeated multi-megabyte allocation is what ran a long session
-- out of memory on the reader. A record is a record, not a data dump: the
-- viewer only ever shows the newest ~100 KB of one anyway.
Sessions.MAX_STORED_CHARS = 400000
-- How much of a session file the list reader is allowed to look at. Enough
-- for the metadata that precedes the transcript, never enough to reach into
-- it.
Sessions.HEAD_BYTES = 12 * 1024

function Sessions.ensure_dir()
  if not lfs.attributes(Sessions.dir, "mode") then
    lfs.mkdir(Sessions.dir)
  end
end

local function path_for(id)
  return Sessions.dir .. "/" .. tostring(id) .. ".json"
end

--- The pre-rendered display text of a record, written beside its JSON. Opening
--- a saved chat reads this bounded text file — no transcript JSON is decoded
--- on the e-reader at all, which is what makes entering a chat in the history
--- crash-proof.
local function text_path(id)
  return Sessions.dir .. "/" .. tostring(id) .. ".txt"
end
Sessions.text_path = text_path

--- Is the machine-side session store switched on and configured? The bridge
--- keeps the full records, renders them on request and answers them as one
--- bounded text; the local copies remain as the fallback when it cannot be
--- reached, so nothing is ever lost either way.
function Sessions.remote_enabled(values)
  values = values or Settings.values()
  if values == nil or type(values) ~= "table" then return false end
  if values.save_sessions_remote == false or Settings.run_target(values) == "chat" then return false end
  return Util.trim(values.bridge_url or "") ~= ""
end

--- Best-effort copy of one record to the machine, fired after the local
--- write: the machine now holds the durable copy and does the rendering when
--- the reader wants to re-read the chat. Failures are a log line, not an
--- error — the local record is already safe.
function Sessions.mirror_remote(record)
  if not Sessions.remote_enabled() then return end
  local ok, err = pcall(function()
    Client.sessions_save(Settings.values(), {
      id = record.id,
      title = record.title,
      started = record.started,
      machine = record.machine,
      answer = record.answer,
      state = record.state,
      usage = record.usage,
      transcript = record.transcript,
    }, function(sent, data, send_err)
      if not sent then
        Log.dbg("the machine would not keep this session:", tostring(send_err))
      end
    end)
  end)
  if not ok then Log.dbg("the session mirror could not start:", tostring(err)) end
end

--- The two files that are *working state* rather than sessions: the long-run
--- checkpoint and the resumable snapshot (both defined further down). They live
--- in the same folder — one place for everything a run leaves behind — so every
--- reader of that folder has to know they are not records: the Saved sessions
--- list would otherwise show them as sessions, and pruning would spend its
--- budget of 40 on them while deleting real ones.
local function is_working_file(name)
  return name == Sessions.LIVE_ID .. ".json" or name == Sessions.RESUME_ID .. ".json"
end

local function first_line(text, limit)
  return Util.one_line(Util.trim(tostring(text or "")), limit or 60)
end

-- Replace only after a successful write and close, preserving the old record
-- if storage fills up or a rename fails.
local function write_atomically(path, content)
  local temp = path .. ".tmp"
  local handle = io.open(temp, "w")
  if not handle then return nil, "the sessions folder could not be written" end
  local wrote = handle:write(content)
  local closed = handle:close()
  if not wrote or not closed then
    os.remove(temp)
    return nil, "the sessions folder is full or could not be written"
  end
  if not os.rename(temp, path) then
    os.remove(temp)
    return nil, "the session could not be put in place"
  end
  return true
end

--- Save one session. Returns the id, or nil plus a reason.
--- Transcript entries are truncated for storage (same 3000-char cap as the
--- live loop): a saved 400-line session with huge reasoning dumps would
--- otherwise be megabytes of JSON to encode, write, and re-read on list.
--- opts.id fixes the record's id (used by the long-run live checkpoint so it
--- overwrites itself instead of one file per checkpoint).
function Sessions.save(session, opts)
  opts = opts or {}
  Sessions.ensure_dir()
  if not session or not session.transcript or #session.transcript == 0 then
    return nil, "there is nothing to save yet"
  end

  local title = "Session"
  local first_user = nil
  for _, entry in ipairs(session.transcript) do
    if entry.kind == "user" then
      first_user = entry.text
      break
    end
  end
  local prompt = not Util.is_empty(session.prompt) and session.prompt or first_user
  title = Titles.suggest(prompt, session.answer)
  if not Util.is_empty(session.title) then title = first_line(session.title, 80) end
  session.title = title
  session.title_source = session.title_source or "automatic"
  if not session.saved_id and not opts.id then
    -- Keep chronological sorting on old readers while making the bridge ID unique across devices.
    local random = io.open("/dev/urandom", "rb")
    local bytes = random and random:read(16)
    if random then random:close() end
    if not bytes or #bytes ~= 16 then return nil, "could not generate a unique chat ID" end
    session.saved_id = os.date("%Y%m%d-%H%M%S") .. "-" .. bytes:gsub(".", function(byte)
      return string.format("%02x", byte:byte())
    end)
  end

  -- Newest lines first, until the byte budget is spent, then back into order:
  -- the record has to be cheap enough to encode and write on *every*
  -- checkpoint, and the viewer reads it newest-first. The cost is counted as
  -- 2x the raw text plus a fixed allowance per line, so JSON escaping can
  -- never push the written file past the budget it is checked against.
  local budget = Sessions.MAX_STORED_CHARS
  local kept, used, dropped = {}, 0, false
  for index = #session.transcript, 1, -1 do
    local entry = session.transcript[index]
    local text = tostring(entry.text or "")
    if #text > 3000 then
      text = Util.prefix(text, 3000) .. "\n[... cut for storage ...]"
    end
    if used + #text * 2 + 40 > budget then
      dropped = true
      break
    end
    local undo = type(entry.meta) == "table" and entry.meta.undo
    kept[#kept + 1] = { kind = entry.kind, text = text, meta = undo and { undo = undo } or nil }
    used = used + #text * 2 + 40
  end
  local transcript = {}
  for index = #kept, 1, -1 do transcript[#transcript + 1] = kept[index] end
  if dropped then
    -- Say so rather than quietly losing the opening of the conversation: the
    -- task line itself survives as the record's title above.
    table.insert(transcript, 1, {
      kind = "note",
      text = "[... earlier lines of this session are not in this record: it was "
        .. "capped at " .. Sessions.MAX_STORED_CHARS
        .. " characters to keep saving cheap on the reader ...]",
    })
  end
  local answer = tostring(session.answer or "")
  if #answer > 8000 then
    answer = Util.prefix(answer, 8000) .. "\n[... cut for storage ...]"
  end

  local record = {
    id = opts.id or session.saved_id or os.date("%Y%m%d-%H%M%S"),
    title = title,
    title_source = session.title_source,
    prompt = Util.prefix(prompt, 4000),
    started = session.started_label or os.date("%Y-%m-%d %H:%M:%S"),
    machine = session.health and (tostring(session.health.host or "") .. " as "
      .. tostring(session.health.user or "")) or "",
    answer = answer,
    state = session.state or "",
    usage = session.usage,
    transcript = transcript,
  }

  local encoded
  local ok, value = pcall(function() return require("json").encode(record) end)
  if ok then encoded = value end
  if not encoded then return nil, "this session could not be written" end

  local wrote, write_err = write_atomically(path_for(record.id), encoded)
  if not wrote then return nil, write_err end

  Sessions.write_metadata(record)
  if opts.id ~= Sessions.LIVE_ID and type(session.messages) == "table" and #session.messages >= 2 then
    Sessions.save_resume(session, { ended = true, id = record.id })
  end

  -- The display text, pre-rendered once here, so opening this record never
  -- decodes the transcript JSON on the e-reader: it is one bounded text file,
  -- read and shown. (The machine renders its own copy too — this one is the
  -- fallback for when the machine cannot be reached.)
  pcall(function()
    local rendered = Sessions.as_text(record)
    if #rendered > Sessions.REMOTE_TEXT_CHARS then
      rendered = Util.prefix(rendered, Sessions.REMOTE_TEXT_CHARS)
    end
    write_atomically(text_path(record.id), rendered)
  end)

  -- The durable copy lives on the machine when there is one: its disk and
  -- CPU do the storing and the rendering from here on. Not for the live
  -- checkpoint — that one is the reader's own crash recovery, and it must
  -- not depend on the network.
  if opts.id ~= Sessions.LIVE_ID then
    Sessions.mirror_remote(record)
  end

  return record.id
end

--- Byte offset of a top-level key of a JSON object inside `text`, or nil when
--- it is not there. It walks the text tracking strings, escapes and brace
--- depth, so a "{" or a quoted key inside a transcript line can never be
--- mistaken for structure. This is what makes the metadata read below
--- trustworthy: the cut is taken at a real field boundary.
local function top_level_offset(text, wanted)
  local key = '"' .. wanted .. '"'
  local depth, in_string, escaped, start = 0, false, false, 0
  for index = 1, #text do
    local byte = text:byte(index)
    if in_string then
      if escaped then
        escaped = false
      elseif byte == 92 then        -- backslash: the next byte is data
        escaped = true
      elseif byte == 34 then        -- closing quote of this string
        in_string = false
        if depth == 1 and index == start + #key - 1 then
          local look = index + 1
          while look <= #text do
            local next_byte = text:byte(look)
            if next_byte == 58 then break end          -- ':'
            if next_byte ~= 32 and next_byte ~= 9
              and next_byte ~= 10 and next_byte ~= 13 then
              look = 0
              break
            end
            look = look + 1
          end
          if look > 0 and text:byte(look) == 58 then return start end
        end
      end
    elseif byte == 34 then
      in_string, start = true, index
    elseif byte == 123 or byte == 91 then
      depth = depth + 1
    elseif byte == 125 or byte == 93 then
      depth = depth - 1
    end
  end
  return nil
end

--- Read a session file's metadata without ever reading the whole file.
---
--- The record is one JSON object: id/title/started/machine/state, an answer
--- capped at 8000 chars, and the transcript. Cut the first HEAD_BYTES just
--- before the `"transcript"` key and close the object, and the metadata that
--- precedes it decodes as a small document.
---
--- Why it is written this way: the old version pattern-matched the prefix
--- (`gsub(',?"answer".*$','}')`) and, when that failed, read and decoded the
--- *entire* file as its fallback. The pattern fails routinely -- encoders
--- order object keys however they like, and a sorted encoder puts "answer"
--- first, so the cut destroyed the header -- which meant every list() decoded
--- all forty full transcripts (tens of megabytes) and every long-run
--- checkpoint paid for it. list() is called from save(), i.e. every 20 rounds.
--- Now the fallback is an id, never a whole file.
local function read_record(path, metadata_only)
  local handle = io.open(path, "r")
  if not handle then return nil end
  if metadata_only then
    local content = handle:read(Sessions.HEAD_BYTES) or ""
    handle:close()
    local header = content
    local offset = top_level_offset(content, "transcript")
    if offset and offset > 1 then
      -- Everything before the key, with any separator left dangling by the
      -- cut removed, then one closing brace: a small, valid JSON document.
      local prefix = content:sub(1, offset - 1)
      prefix = prefix:gsub(",%s*$", "")
      prefix = prefix:gsub("%s+$", "")
      header = prefix .. "}"
    end
    local ok, decoded = pcall(function() return require("json").decode(header) end)
    local id = path:match("([^/]+)%.json$")
    if ok and type(decoded) == "table" then
      decoded.id = tostring(decoded.id or id or "")
      if decoded.id ~= "" then
        if type(decoded.title) ~= "string" or decoded.title == "" then
          decoded.title = decoded.id
        end
        return decoded
      end
    end
    -- Nothing readable in the first HEAD_BYTES: this record's metadata sits
    -- behind more transcript than we are willing to read (an encoder may put
    -- the transcript first). List it under its id -- still visible in the
    -- menu, still deletable -- instead of decoding megabytes to find a title.
    if not id or path:find("/metadata/", 1, true) then return nil end
    return { id = id, title = id, machine = "", started = "", state = "" }
  end
  local content = handle:read(2 * 1024 * 1024 + 1)
  handle:close()
  if not content or #content > 2 * 1024 * 1024 then return nil end
  local ok, decoded = pcall(function() return require("json").decode(content) end)
  if not ok or type(decoded) ~= "table" then return nil end
  return decoded
end

--- Newest first. Reads only a metadata header per file (bounded by
--- HEAD_BYTES, and by the structural cut above) instead of decoding all 40
--- full transcripts: listing must stay O(files) with a tiny constant, or
--- opening Saved sessions on a used reader would allocate tens of megabytes.
function Sessions.write_metadata(record)
  lfs.mkdir(Sessions.dir .. "/metadata")
  return write_atomically(Sessions.dir .. "/metadata/" .. tostring(record.id) .. ".json", require("json").encode({
    id = record.id, title = record.title, title_source = record.title_source,
    prompt = record.prompt, started = record.started, machine = record.machine, state = record.state,
  }))
end

function Sessions.update_title(id, title, source, values, done)
  title = Titles.clean(title)
  if not title then if done then done(false, "invalid title") end; return false end
  local record = Sessions.load(id)
  if not record then if done then done(false, "chat not found") end; return false end
  if source == "ai" and record.title_source == "manual" then if done then done(false) end; return false end
  record.title, record.title_source = title, source or "ai"
  if not write_atomically(path_for(id), require("json").encode(record)) then if done then done(false) end; return false end
  Sessions.write_metadata(record)
  write_atomically(text_path(id), Util.prefix(Sessions.as_text(record), Sessions.REMOTE_TEXT_CHARS))
  if Sessions.remote_enabled(values) then
    Client.request(values, { method = "POST", path = "/sessions/rename", payload = { id = id, title = title } }, function() end)
  end
  if done then done(true) end
  return true
end

function Sessions.list()
  if not lfs.attributes(Sessions.dir, "mode") then return {} end
  local names = {}
  for name in lfs.dir(Sessions.dir) do
    if name:match("%.json$") and not is_working_file(name) then
      names[#names + 1] = name
    end
  end
  table.sort(names, function(a, b) return a > b end)
  local records = {}
  for _, name in ipairs(names) do
    local record = read_record(Sessions.dir .. "/metadata/" .. name, true)
      or read_record(Sessions.dir .. "/" .. name, true)
    if record then
      record.id = record.id or name:gsub("%.json$", "")
      records[#records + 1] = record
    end
  end
  return records
end

function Sessions.load(id)
  local record = read_record(path_for(id), false)
  local meta = record and read_record(Sessions.dir .. "/metadata/" .. tostring(id) .. ".json", true)
  if meta then record.title, record.title_source = meta.title, meta.title_source end
  return record
end

function Sessions.rename(id, title, values, on_done)
  title = first_line(title, 80)
  if title == "" then return on_done(false, "a title is required") end
  local record = Sessions.load(id)
  local local_saved = false
  if record then
    record.title, record.title_source = title, "manual"
    local_saved = write_atomically(path_for(id), require("json").encode(record)) and true or false
    if local_saved then
      Sessions.write_metadata(record)
      write_atomically(text_path(id), Util.prefix(Sessions.as_text(record), Sessions.REMOTE_TEXT_CHARS))
    end
  end
  if Sessions.remote_enabled(values) then
    return Client.request(values, { method = "POST", path = "/sessions/rename",
      payload = { id = id, title = title } }, function(ok, _, err)
        on_done(ok or local_saved, ok and nil or (local_saved
          and "Chat renamed on this reader. The computer copy could not be updated; try again when connected." or err))
      end)
  end
  on_done(local_saved, local_saved and nil or "that chat could not be renamed")
end

local deleting = {}

-- Scope each pending delete to the bridge that held the chat. The queue survives a restart.
function Sessions.pending_deletes(values)
  local all = Settings.open():readSetting("pending_chat_deletes") or {}
  return all[Client.base_url(values)] or {}
end

local function set_pending(base, id, pending)
  local store = Settings.open()
  local all = store:readSetting("pending_chat_deletes") or {}
  local queue = all[base] or {}
  queue[id] = pending or nil
  all[base] = next(queue) and queue or nil
  store:saveSetting("pending_chat_deletes", all)
  store:flush()
end

function Sessions.sync_deletes(values)
  if not Sessions.remote_enabled(values) then return end
  local base = Client.base_url(values)
  if deleting[base] then return end
  local id = next(Sessions.pending_deletes(values))
  if not id then return end
  -- Each request can fork a process on the reader. Drain the queue one at a time.
  deleting[base] = true
  Client.sessions_delete(values, id, function(ok)
    deleting[base] = nil
    if not ok then return end
    set_pending(base, id, false)
    Sessions.sync_deletes(values)
  end)
end

function Sessions.delete(id, values)
  values = values or Settings.values()
  if type(id) ~= "string" or not id:match("^[%w_.-]+$") then return nil, "Invalid chat ID." end
  local remote = Sessions.remote_enabled(values)
  if remote then set_pending(Client.base_url(values), id, true) end
  for _, path in ipairs({ path_for(id), text_path(id), Sessions.dir .. "/metadata/" .. id .. ".json",
      Sessions.dir .. "/continuations/" .. id .. ".json" }) do
    if lfs.attributes(path, "mode") and not os.remove(path) then
      return nil, "The chat could not be removed from this reader."
    end
  end
  local resume = Sessions.load_resume()
  if resume and resume.saved_id == id then Sessions.remove_resume() end
  if remote then Sessions.sync_deletes(values) end
  return true, remote and Sessions.pending_deletes(values)[id] and "Pending deletion on computer." or nil
end

--- One saved session as display text, from wherever it lives. The machine
--- renders and returns it when it can — one bounded string, no JSON decoded on
--- this reader at all — and the local pre-rendered copy answers when the
--- machine cannot be reached, with the old full-decode path as the last resort
--- for records written before the text copies existed.
function Sessions.open_text(id, values, on_done)
  values = values or Settings.values()
  local function local_text()
    local side = io.open(text_path(id), "r")
    if side then
      local content = side:read("*a") or ""
      side:close()
      if #content > 0 then return content end
    end
    local record = Sessions.load(id)
    if not record then return nil, "that session is no longer here" end
    return Sessions.as_text(record)
  end
  if not Sessions.remote_enabled(values) then
    return on_done(local_text())
  end
  Client.sessions_read(values, id, Sessions.REMOTE_TEXT_CHARS,
    function(ok, data, err)
      if ok and type(data) == "table" and type(data.text) == "string"
          and #data.text > 0 then
        return on_done(data.text)
      end
      Log.dbg("opening the saved session locally instead:", tostring(err))
      on_done(local_text())
    end)
end

-- Opening a saved chat never starts a job or sends an AI request. Older
-- records rebuild conversational context from their bounded visible history.
function Sessions.continuation(id, values, done)
  if type(id) ~= "string" or not id:match("^[%w_.-]+$") then return done(nil, "invalid chat ID") end
  local handle = io.open(Sessions.dir .. "/continuations/" .. id .. ".json", "rb")
  if handle then
    local _, cap = Sessions.resume_caps(values)
    local raw = handle:read(cap + 1) or ""; handle:close()
    local ok, data = pcall(function() return require("json").decode(raw) end)
    if #raw <= cap and ok and type(data) == "table" and type(data.messages) == "table" and #data.messages >= 2 then
      local meta = read_record(Sessions.dir .. "/metadata/" .. id .. ".json", true)
      if meta then data.title, data.title_source = meta.title, meta.title_source end
      data.state, data.saved_id, data.job, data.active_jobs, data.startup_pending = "done", id, nil, {}, false
      return done(data)
    end
  end
  local record = Sessions.load(id)
  if record then
    local messages, transcript, facts, bytes, dropped = {}, {}, {}, 0, false
    local prompt = record.prompt
    for _, entry in ipairs(record.transcript or {}) do
      if not prompt and entry.kind == "user" then prompt = entry.text end
    end
    messages[1] = { role = "system", content = "" }
    for index = #(record.transcript or {}), 1, -1 do
      local entry = record.transcript[index]
      local text = Util.prefix(entry.text, 8000)
      if bytes + #text > 120000 then dropped = true; break end
      table.insert(transcript, 1, { kind = entry.kind, text = text, meta = entry.meta })
      bytes = bytes + #text
      if entry.kind == "user" or entry.kind == "assistant" then
        table.insert(messages, 2, { role = entry.kind, content = text })
      elseif entry.kind == "tool" and #facts < 20 then table.insert(facts, 1, Util.prefix(text, 600)) end
    end
    if #messages == 1 then messages[2] = { role = "user", content = tostring(prompt or record.title) } end
    if prompt and (messages[2].role ~= "user" or messages[2].content ~= prompt) then
      table.insert(messages, 2, { role = "user", content = Util.prefix(prompt, 8000), ko_original = true })
    end
    if dropped then table.insert(transcript, 1, { kind = "note", text = "Earlier lines were omitted from continuation to keep this chat small. The original request is retained." }) end
    local title = record.title_source and record.title or Titles.suggest(prompt or record.title)
    return done({ version = 1, state = "done", saved_id = id, title = title, title_source = record.title_source,
      prompt = prompt or record.title, started_label = record.started, answer = record.answer, usage = record.usage,
      transcript = transcript, messages = messages, completed = facts,
      system_facts = "Continuing a saved conversation. Previous actions are historical context; verify current state before repeating them.",
    })
  end
  -- Bridges written before this release still return the readable record.
  if not Sessions.remote_enabled(values) then return done(nil, "chat not found") end
  Client.sessions_read(values, id, 90000, function(ok, data, err)
    if not ok or type(data) ~= "table" or type(data.text) ~= "string" then return done(nil, err or "chat not found") end
    local text = Util.prefix(data.text, 90000)
    done({ version = 1, state = "done", saved_id = id, title = data.title, started_label = data.started,
      prompt = data.title, transcript = { { kind = "note", text = text } },
      messages = { { role = "system", content = "" }, { role = "user", content = "Previous saved conversation, provided as historical context. Wait for my next question:\n" .. text } },
      system_facts = "Continuing an older saved chat from its readable record. Do not repeat old actions automatically.",
    })
  end)
end

--- ------------------------------------------------------------ picking a run up
--
-- What is written below is what the *AI* continues from, which is a different
-- thing from the record above — and the reason a session could not be continued
-- before: KOReader builds its plugin instances per screen, so switching from a
-- book to the file manager (or opening another book, or restarting) threw the
-- conversation away, and "Continue the last session" had nothing but a
-- transcript to look at.
--
-- So a running session writes a snapshot: the conversation, the machine facts,
-- the counters, and the command that is still running on the machine. It is
-- written at round boundaries (throttled), when the reader's screen goes away,
-- and when the device sleeps — and picked up by a fresh instance
-- (koshell/agent/loop.lua, Loop.from_snapshot / Loop:resume).
--
-- Bounds matter more here than anywhere, because this file is rewritten inside
-- one task: it is a working state, not an archive. The conversation keeps its
-- newest part under a budget that follows the reader's choice of mode
-- (Sessions.resume_caps) — with tidying switched off, the whole conversation,
-- up to the loop's own backstop; with tidying on, the working 150 KB — the
-- transcript keeps its newest part, and both say when they were cut. The
-- reader's original request is pinned through both modes: a picked-up run that
-- has lost what it was asked to do is the one cut no bound excuses.

Sessions.RESUME_ID = "resume"
Sessions.RESUME_VERSION = 1
Sessions.RESUME_MAX_CHARS = 150000
Sessions.RESUME_TRANSCRIPT_CHARS = 60000
Sessions.RESUME_ENTRY_CHARS = 1500
Sessions.RESUME_MAX_BYTES = 1024 * 1024
-- The same bounds with "do not tidy the conversation" switched on: the
-- snapshot may carry the whole conversation (the loop's 4 MB backstop is the
-- ceiling), so a pickup loses nothing the run still had. The file cap covers
-- what JSON escaping does to that with room to spare; reading it back is one
-- bounded decode on a device that already holds the conversation in memory,
-- which is what makes "no tidying" safe rather than lucky.
Sessions.RESUME_MAX_CHARS_UNTRIMMED = 4000000
Sessions.RESUME_MAX_BYTES_UNTRIMMED = 12 * 1024 * 1024
-- When the original request is worth its place in a snapshot, however much
-- else the bound drops. Same reasoning as the loop's copy
-- (Loop.ORIGINAL_REQUEST_CHARS): an e-reader keyboard never types anything
-- near this.
Sessions.RESUME_ORIGINAL_CHARS = 65536

--- The snapshot budgets for the mode the reader chose: the working bounds by
--- default, the whole-conversation bounds when tidying is switched off. Both
--- ends use it — what save_resume writes and what load_resume trusts — so a
--- snapshot written big is never refused by its own reader.
function Sessions.resume_caps(values)
  values = values or Settings.values()
  if values.no_context_compaction then
    return Sessions.RESUME_MAX_CHARS_UNTRIMMED, Sessions.RESUME_MAX_BYTES_UNTRIMMED
  end
  return Sessions.RESUME_MAX_CHARS, Sessions.RESUME_MAX_BYTES
end

--- Write a file so that a flat battery mid-write cannot leave a half-written
--- snapshot to be picked up: the content goes to a temporary name and is only
--- renamed over the real one once it is all on disk.
local function message_bytes(message)
  local bytes = #tostring(message.content or "")
  for _, image in ipairs(message.images or {}) do bytes = bytes + #tostring(image.url or "") end
  return bytes
end

--- The newest messages that fit, always including the system prompt (a
--- conversation means nothing to a model without it — and it counts against the
--- cap, since the cap is about the size of what is written). The reader's
--- original request is pinned in front of whatever survives, when it is small
--- enough to earn its place: a picked-up run that has lost what it was asked
--- to do is the one cut no bound excuses. Returns the list and how many
--- turns were dropped.
local function bounded_messages(messages, max_chars, prompt)
  messages = type(messages) == "table" and messages or {}
  local kept = {}
  local bytes = 0
  if type(messages[1]) == "table" then
    kept[1] = messages[1]
    bytes = message_bytes(messages[1])
  end
  -- The original request: the tagged message first (the loop pins it through
  -- its own trims), then the one matching the prompt the run started with
  -- (an older build's snapshot), then — a conversation nobody trimmed — the
  -- first user turn.
  local original = nil
  for i = 2, #messages do
    local message = messages[i]
    if type(message) == "table" and message.role == "user" then
      if message.ko_original then original = message; break end
      if original == nil then original = message end
    end
  end
  if not original and type(prompt) == "string" and prompt ~= "" then
    for i = 2, #messages do
      local message = messages[i]
      if type(message) == "table" and message.role == "user"
          and message.content == prompt then
        original = message
        break
      end
    end
  end
  if type(original) ~= "table" or type(original.content) ~= "string"
      or #original.content == 0
      or #original.content > Sessions.RESUME_ORIGINAL_CHARS
      or bytes + #original.content > max_chars then
    original = nil
  end
  -- The request counts against the budget before the tail does: it is the one
  -- message that must survive, so the bound eats turns, never the goal.
  local original_source = original
  if original and bytes + message_bytes(original) > max_chars then
    original = Util.shallow_copy(original)
    original.images = nil
    local notice = "\n[Image attachments omitted from recovery to fit the conversation budget. Reattach them if needed.]"
    if bytes + #original.content + #notice <= max_chars then original.content = original.content .. notice end
  end
  if original then bytes = bytes + message_bytes(original) end
  for index = #messages, 2, -1 do
    local message = messages[index]
    if type(message) == "table" and message ~= original_source then
      local size = message_bytes(message)
      if bytes + size > max_chars then break end
      bytes = bytes + size
      table.insert(kept, 2, message)
    end
  end
  if original then table.insert(kept, 2, original) end
  -- A budget may cut away an assistant's calls but retain their results.
  -- Drop only those leading orphan results; complete tool rounds stay intact.
  local tail = original and 3 or 2
  while kept[tail] and kept[tail].role == "tool" do table.remove(kept, tail) end
  return kept, #messages - #kept
end

--- The newest transcript lines that fit, each shortened, plus how many were left
--- out. The transcript is what the reader re-reads on resume, so a snapshot that
--- dropped lines has to say so.
local function bounded_transcript(transcript, max_chars, entry_chars)
  transcript = type(transcript) == "table" and transcript or {}
  local kept, bytes = {}, 0
  for index = #transcript, 1, -1 do
    local entry = transcript[index]
    if type(entry) == "table" then
      local text = tostring(entry.text or "")
      if #text > entry_chars then
        text = Util.prefix(text, entry_chars) .. "... [cut in the snapshot]"
      end
      if bytes + #text > max_chars then break end
      bytes = bytes + #text
      table.insert(kept, 1, { kind = entry.kind, text = text, meta = entry.meta })
    end
  end
  return kept, #transcript - #kept
end

--- A snapshot of a session that can be started again somewhere else. Returns
--- true, or nil plus a reason (a finished session has nothing to pick up).
---
--- A chat that ended — answered, failed, stopped — is still worth writing down
--- when the caller says so (`opts.ended`): not to carry a run on, but so a
--- fresh instance can continue the conversation, the way a chat works
--- everywhere else. remember_session writes those; the loop's own checkpoints
--- never do, so a running session still snapshots exactly its working state.
function Sessions.save_resume(session, opts)
  if type(session) ~= "table" then return nil, "there is no session to snapshot" end
  local state = tostring(session.state or "")
  -- A parked session is a "cancelled" one too (that is what stops the work it had
  -- scheduled), so it is the exception to the rule that a finished session has
  -- nothing to pick up. An ended chat is the caller's exception to make.
  if not session.interrupted
      and (state == "done" or state == "failed" or state == "cancelled")
      and not (opts and opts.ended) then
    return nil, "this session has finished"
  end

  local messages, dropped_messages = bounded_messages(session.messages,
    select(1, Sessions.resume_caps(session.values)), session.prompt)
  local transcript, dropped_lines = bounded_transcript(session.transcript,
    Sessions.RESUME_TRANSCRIPT_CHARS, Sessions.RESUME_ENTRY_CHARS)
  if #transcript == 0 and #messages <= 1 then
    return nil, "there is nothing to resume yet"
  end

  local job = nil
  if type(session.job) == "table" and session.job.id then
    -- A command still running on the machine keeps its place: picking the
    -- session up carries on watching *that* job (and the output it already
    -- printed) instead of running the step a second time.
    job = {
      id = tostring(session.job.id),
      started = tonumber(session.job.started) or os.time(),
      stdout_offset = tonumber(session.job.stdout_offset) or 0,
      stderr_offset = tonumber(session.job.stderr_offset) or 0,
      stdout = session.job.stdout,
      stderr = session.job.stderr,
      call = session.job.call,
      -- A job that ran on this reader must stay one after a resume, or the
      -- next poll would send the reader's native id to the bridge and die.
      device = session.job.device and true or false,
    }
  end
  local active_jobs = {}
  for _, active in pairs(type(session.active_jobs) == "table" and session.active_jobs or {}) do
    if type(active) == "table" and (type(active.id) == "string" or type(active.id) == "number") then
      active_jobs[#active_jobs + 1] = { id = tostring(active.id), device = active.device and true or false }
    end
  end

  local snapshot = {
    version = Sessions.RESUME_VERSION,
    saved = os.date("%Y-%m-%d %H:%M:%S"),
    prompt = Util.prefix(session.prompt, 4000),
    state = state,
    round = tonumber(session.round) or 0,
    answer = Util.prefix(session.answer, 8000),
    started_label = session.started_label,
    title = session.title,
    title_source = session.title_source,
    saved_id = session.saved_id,
    machine = session.health and (tostring(session.health.host or "") .. " as "
      .. tostring(session.health.user or "")) or "",
    health = session.health,
    policy_data = session.policy_data,
    context = Util.prefix(session.context, 8000),
    fell_back = session.fell_back and true or false,
    startup_pending = (session.startup_pending or session._startup_resume) and true or false,
    bridge_down = session.bridge_down and true or false,
    bridge_error = Util.prefix(session.bridge_error, 400),
    usage = session.usage,
    job = job,
    active_jobs = active_jobs,
    messages = messages,
    messages_dropped = dropped_messages,
    transcript = transcript,
    transcript_dropped = dropped_lines,
    -- The work log and the facts the system message was built from: a
    -- picked-up run must still know what it already did, even when the
    -- conversation it was holding is gone with the screen it was on.
    completed = type(session.completed) == "table" and session.completed or {},
    system_facts = Util.prefix(session.system_facts, 8000),
    -- A context budget the provider itself asked for survives the park, so a
    -- picked-up run does not re-trigger the same "too big" answer.
    context_budget = tonumber(session.context_budget) or nil,
    context_shrinks = tonumber(session.context_shrinks) or nil,
  }

  local encoded
  local ok, value = pcall(function() return require("json").encode(snapshot) end)
  if ok then encoded = value end
  if not encoded then return nil, "this snapshot could not be written" end

  Sessions.ensure_dir()
  if opts and opts.id then
    lfs.mkdir(Sessions.dir .. "/continuations")
    return write_atomically(Sessions.dir .. "/continuations/" .. tostring(opts.id) .. ".json", encoded)
  end
  return write_atomically(path_for(Sessions.RESUME_ID), encoded)
end

--- Is there a snapshot to pick up? Answered from the file system alone, so a
--- menu can ask on every redraw without decoding a conversation.
function Sessions.has_resume()
  return lfs.attributes(path_for(Sessions.RESUME_ID), "mode") == "file"
end

--- Read the snapshot back. Returns nil when there is none, when it does not
--- decode, or when it comes from a version this build does not understand — a
--- snapshot that cannot be trusted is worse than starting fresh.
function Sessions.load_resume()
  if not Sessions.has_resume() then return nil end
  local _, resume_max_bytes = Sessions.resume_caps(Settings.values())
  local handle = io.open(path_for(Sessions.RESUME_ID), "r")
  if not handle then return nil end
  local content = handle:read(resume_max_bytes + 1)
  handle:close()
  if not content or #content > resume_max_bytes then return nil end
  local ok, decoded = pcall(function() return require("json").decode(content) end)
  if not ok or type(decoded) ~= "table" then return nil end
  if tonumber(decoded.version) ~= Sessions.RESUME_VERSION then return nil end
  if type(decoded.messages) ~= "table" or #decoded.messages == 0 then
    Log.warn("a resume snapshot was there but held no conversation; ignoring it")
    return nil
  end
  return decoded
end

function Sessions.remove_resume()
  os.remove(path_for(Sessions.RESUME_ID))
  os.remove(path_for(Sessions.RESUME_ID) .. ".tmp")
end

--- One line about a snapshot, for a menu: what was asked, how it stopped, when.
function Sessions.describe_resume(snapshot)
  if not snapshot then return "nothing to pick up" end
  local parts = {}
  parts[#parts + 1] = Util.is_empty(snapshot.prompt) and "a task"
    or first_line(snapshot.prompt, 48)
  if snapshot.state == "poll" and snapshot.job then
    parts[#parts + 1] = "a command was still running"
  elseif not Util.is_empty(snapshot.state) then
    parts[#parts + 1] = tostring(snapshot.state)
  end
  if not Util.is_empty(snapshot.saved) then parts[#parts + 1] = tostring(snapshot.saved) end
  return table.concat(parts, " · ")
end

--- The id of the long-run live checkpoint (overwritten on every checkpoint,
--- removed when the session finishes and is saved as a normal record).
Sessions.LIVE_ID = "live-checkpoint"

function Sessions.remove_live()
  os.remove(path_for(Sessions.LIVE_ID))
end

function Sessions.as_text(record)
  if not record then return "That session is no longer here." end
  -- Newest kept, oldest cut: a reader who re-opens a chat wants to read how it
  -- ended. The old forward scan kept the *oldest* part while its note claimed
  -- the newest — wrong way round, and worth fixing now that this same text is
  -- what the sidecar and the machine's rendered copy are built from.
  local transcript = record.transcript or {}
  local pieces = {}
  local bytes = 0
  for index = #transcript, 1, -1 do
    local entry = transcript[index]
    local text = tostring(entry.text or "")
    if #text > 600 then text = Util.prefix(text, 600) .. "... [cut for display]" end
    local piece
    if entry.kind == "user" then
      piece = "YOU\n" .. text .. "\n"
    elseif entry.kind == "assistant" then
      piece = "KOSHELL\n" .. text .. "\n"
    elseif entry.kind == "thinking" then
      piece = "-- thinking --\n" .. text .. "\n"
    elseif entry.kind == "tool" then
      piece = "> " .. text .. "\n"
    elseif entry.kind == "error" then
      piece = "! " .. text .. "\n"
    else
      piece = text .. "\n"
    end
    if bytes + #piece > 100000 then
      pieces[#pieces + 1] =
        "[... showing the newest part; older lines cut for display ...]\n"
      break
    end
    pieces[#pieces + 1] = piece
    bytes = bytes + #piece
  end
  local parts = {}
  parts[#parts + 1] = tostring(record.title or "Session")
  parts[#parts + 1] = tostring(record.started or "")
    .. (record.machine and record.machine ~= "" and (" on " .. record.machine) or "")
  parts[#parts + 1] = ""
  for index = #pieces, 1, -1 do parts[#parts + 1] = pieces[index] end
  return table.concat(parts, "\n")
end

return Sessions
