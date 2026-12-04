--[[--
Everything KOShell asks the bridge to do.

One request function handles the token header, the JSON in and out, and the
status codes, so every tool below behaves the same way: on failure the bridge's
own sentence reaches the model and the reader unchanged, instead of a bare
"HTTP 400".
]]

local Http = require("koshell.api.http")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local Client = {}

Client.TIMEOUT = 90
-- A reader on a sofa is the normal case for this plugin, and weak Wi-Fi is
-- normal with it: one blip must not turn into a sentence about the bridge being
-- unreachable. So a bridge call that fails at the transport level is tried
-- again, twice, with a short pause, before the reader is told anything.
--
-- Only *reads* are retried. Anything that could change something on the machine
-- — a command, a write, an edit, a delete, moving the workspace — is never
-- repeated, because a lost reply and a command that ran are indistinguishable
-- from here: `run_shell` twice is a different machine state, and no retry is
-- worth that. Those calls say what went wrong and let the session decide (the
-- model can call the tool again; it knows what it already did).
Client.MAX_ATTEMPTS = 3
Client.RETRY_DELAYS = { 1, 3 }

function Client.headers(values)
  local headers = { ["Accept"] = "application/json" }
  local token = Util.trim(values.bridge_token or "")
  if token ~= "" then
    headers["Authorization"] = "Bearer " .. token
    headers["X-KOShell-Token"] = token
  end
  return headers
end

--- The bridge's address as typed by the user (without a trailing slash).
function Client.base_url(values)
  return (Util.trim(values.bridge_url or ""):gsub("/+$", ""))
end

function Client.valid_base_url(url)
  return url == "" or (Http.parse_url(url) ~= nil and not url:find("[?#]"))
end

--- Does this failure look like a blip rather than a decision? Only a transport
--- failure reaches this: a refusal from the bridge (a bad token, a command its
--- policy forbids, a path outside allowed_dirs) is a sentence in a JSON body
--- with a status code beside it, and asking again would get the same sentence.
--- So the markers are about the network, never about what the bridge decided —
--- "refused" deliberately is not one of them, only "connection refused" is, by
--- way of "connection".
function Client.is_transient(err)
  local text = tostring(err or ""):lower()
  local markers = {
    "could not reach", "timeout", "timed out", "connection", "unreachable",
    "reset", "closed", "no route", "network", "broken pipe",
    "temporarily", "try again", "could not start",
  }
  for _, marker in ipairs(markers) do
    if text:find(marker, 1, true) then return true end
  end
  return false
end

local function request(values, opts, on_done, schedule)
  local base = Client.base_url(values)
  if base == "" then
    on_done(false, nil, "no bridge address is set: open Bridge settings and enter the URL "
      .. "of the machine KOShell should work on")
    return function() end
  end
  local headers = Client.headers(values)
  local body = nil
  if opts.payload ~= nil then
    body = Http.encode(opts.payload)
    if not body then
      on_done(false, nil, "that request could not be encoded")
      return function() end
    end
  end
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end

  local attempts = 0
  local stopped = false
  local cancel_current = nil

  local function send()
    -- A cancelled read must never fire another request: without this, the
    -- scheduled retry fires after cancel anyway and starts a fresh request
    -- nobody is waiting for.
    if stopped then return end
    attempts = attempts + 1
    cancel_current = Http.requestAsync({
      url = Util.join_url(base, opts.path),
      method = opts.method or "GET",
      headers = headers,
      body = body,
      insecure = true, -- a bridge on a home network usually has its own certificate
      timeout = tonumber(opts.timeout) or Client.TIMEOUT,
    }, function(ok, result, err)
    if stopped then return end
    cancel_current = nil
    if not ok then
      -- A read gets its second and third chance; a command or a write does not
      -- (see the note on MAX_ATTEMPTS above).
      local delay = opts.retry and Client.RETRY_DELAYS[attempts] or nil
      if delay and Client.is_transient(err) then
        Log.dbg("bridge request blipped (", Util.one_line(err, 80), "), trying again in",
          delay .. "s")
        schedule(delay, send)
        return
      end
      if attempts > 1 then
        err = tostring(err) .. " (tried " .. attempts .. " times)"
      end
      if Client.is_transient(err) then
        -- "Could not reach the bridge" on its own leaves the reader guessing.
        -- The bridge is the small KOShell server on the machine they chose, so
        -- say what to look at: the service, the address, the network.
        err = tostring(err) .. " The bridge is the small KOShell server on the "
          .. "machine you chose: check that it is running there, that the "
          .. "address and port in Bridge settings are right, and that this "
          .. "reader is on the same network."
      end
      on_done(false, nil, err)
      return
    end
    local status = result.status or 0
    local decoded
    local json_ok, value = pcall(function() return require("json").decode(result.body or "") end)
    if json_ok and type(value) == "table" then decoded = value end

    if status == 401 then
      on_done(false, nil, "the bridge refused the token: check Bridge settings (the token "
        .. "the bridge uses is in /etc/default/koshell-bridge)")
      return
    end
    if status < 200 or status >= 300 then
      local message = decoded and decoded.error or nil
      if Util.is_empty(message) then
        message = "the bridge answered HTTP " .. tostring(status)
          .. ": " .. Util.one_line(result.body or "", 200)
      end
      on_done(false, nil, message)
      return
    end
    if not decoded then
      on_done(false, nil, "the bridge answered with something that is not JSON: "
        .. Util.one_line(result.body or "", 200))
      return
    end
    on_done(true, decoded, nil, result)
    end, schedule)
  end

  send()

  -- Cancelling stops the attempt that is in flight and any that was queued:
  -- on_done is then not called at all, which is what the callers expect from
  -- Http.requestAsync.
  return function()
    if stopped then return end
    stopped = true
    if cancel_current then pcall(cancel_current) end
  end
end

Client.request = request

--- ---------------------------------------------------------------- commands

--- Start a command. The reply carries job_id, which is then polled.
function Client.exec(values, options, on_done, schedule)
  return request(values, {
    method = "POST",
    path = "/exec",
    timeout = 30, -- starting a job is quick; the job itself is polled
    payload = {
      command = options.command,
      purpose = options.purpose or "",
      cwd = options.cwd,
      timeout = options.timeout,
    },
  }, on_done, schedule)
end

--- Poll one job. `offsets` = {stdout = n, stderr = n} asks only for what is new.
--- A read, so it is retried after a blip: polling the same job twice loses
--- nothing, and a dropped poll used to look like a job that vanished.
function Client.job(values, job_id, offsets, on_done, schedule)
  offsets = offsets or {}
  local query = string.format("?stdout_since=%d&stderr_since=%d",
    tonumber(offsets.stdout) or 0, tonumber(offsets.stderr) or 0)
  return request(values, {
    method = "GET",
    path = "/jobs/" .. tostring(job_id) .. query,
    timeout = 30,
    retry = true,
  }, on_done, schedule)
end

function Client.kill(values, job_id, on_done, schedule)
  return request(values, {
    method = "POST",
    path = "/jobs/" .. tostring(job_id) .. "/kill",
    payload = {},
    timeout = 30,
  }, on_done, schedule)
end

--- ------------------------------------------------------------------- files

-- Listing, reading and searching are reads: asking twice costs a little
-- traffic and changes nothing, so they are retried after a blip like the
-- status pages above. The calls that follow them are writes, and are not.

function Client.files_list(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/list", payload = args,
                           retry = true },
    on_done, schedule)
end

function Client.files_read(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/read", payload = args,
                           retry = true },
    on_done, schedule)
end

function Client.files_write(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/write", payload = args },
    on_done, schedule)
end

function Client.files_edit(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/edit", payload = args },
    on_done, schedule)
end

function Client.files_mkdir(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/mkdir", payload = args },
    on_done, schedule)
end

function Client.files_remove(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/remove", payload = args },
    on_done, schedule)
end

--- The address that streams one file from the machine to this reader
--- (GET /files/download?path=...). The path is percent-encoded, so spaces
--- and punctuation in a file name cannot change what the bridge reads.
function Client.download_url(values, path)
  local base = Client.base_url(values)
  if base == "" then return nil end
  return Util.join_url(base, "/files/download?path=" .. Util.url_encode(path or ""))
end

--- The address that streams one folder (or one file) as a zip
--- (GET /project/zip?path=...). Same encoding, same token.
function Client.project_zip_url(values, path)
  local base = Client.base_url(values)
  if base == "" then return nil end
  return Util.join_url(base, "/project/zip?path=" .. Util.url_encode(path or ""))
end

--- Send one file from the machine to this reader's storage. The bytes go
--- straight to `dest_path` (through a ".part" file the caller removes);
--- only the status and the byte count come back, which is why this is not
--- one of the JSON calls above. on_done(ok, {status, bytes}, err).
function Client.download_file(values, path, dest_path, on_done, schedule)
  local url = Client.download_url(values, path)
  if not url then
    on_done(false, nil, "no bridge address is set: open Bridge settings and enter the URL "
      .. "of the machine KOShell should work on")
    return function() end
  end
  return Http.downloadAsync(dest_path, {
    url = url,
    headers = Client.headers(values),
    insecure = true,
    timeout = 120,
  }, on_done, schedule)
end

function Client.files_search(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/files/search", payload = args,
                           retry = true },
    on_done, schedule)
end

--- ---------------------------------------------------------------------- web

function Client.search(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/search", payload = args, timeout = 60,
                           retry = true },
    on_done, schedule)
end

function Client.fetch(values, args, on_done, schedule)
  return request(values, { method = "POST", path = "/fetch", payload = args, timeout = 60,
                           retry = true },
    on_done, schedule)
end

--- -------------------------------------------------------------- status pages

-- The status pages are what a session starts with and what the Terminal asks
-- before it opens: a read that must not be the thing that says "the bridge
-- could not be reached" because the Wi-Fi was re-associating.
function Client.health(values, on_done, schedule)
  return request(values, { method = "GET", path = "/health", timeout = 20, retry = true },
    on_done, schedule)
end

function Client.policy(values, on_done, schedule)
  return request(values, { method = "GET", path = "/policy", timeout = 20, retry = true },
    on_done, schedule)
end

--- Change the bridge's search backend (provider, key, SearXNG address, size of
--- the result list). The key is stored on the machine and never sent back.
function Client.config_search(values, args, on_done, schedule)
  return request(values, {
    method = "POST",
    path = "/config/search",
    payload = args,
    timeout = 20,
  }, on_done, schedule)
end

--- Browse the machine's folders, for choosing the directory the AI works in.
--- POSTed like the file calls, so a path with a space in it needs no escaping.
--- Browsing is a read, so a blip is retried rather than shown as a machine that
--- cannot be listed.
function Client.dirs(values, path, hidden, on_done, schedule)
  return request(values, {
    method = "POST",
    path = "/dirs",
    payload = { path = path, hidden = hidden and true or false },
    timeout = 20,
    retry = true,
  }, on_done, schedule)
end

--- Say where the AI should work from now on. The machine checks the folder
--- against its own policy, keeps the choice, and reports what is now in force.
function Client.set_workspace(values, cwd, on_done, schedule)
  return request(values, {
    method = "POST",
    path = "/config/workspace",
    payload = { cwd = cwd },
    timeout = 20,
  }, on_done, schedule)
end

function Client.history(values, limit, on_done, schedule)
  return request(values, {
    method = "GET",
    path = "/history?limit=" .. tostring(tonumber(limit) or 40),
    timeout = 20,
    retry = true,
  }, on_done, schedule)
end

--- ------------------------------------------------------------ sessions

--- Save a finished session's record on the machine (see core/sessions.lua):
--- the heavy half of "run and store everything on the Raspberry Pi" — the
--- reader sends the already-bounded transcript once, and the machine keeps
--- it and renders it for later reading.
function Client.sessions_save(values, payload, on_done, schedule)
  return request(values, { method = "POST", path = "/sessions/save",
                           payload = payload, timeout = 30 },
    on_done, schedule)
end

function Client.sessions_list(values, on_done, schedule)
  local records, cancel, stopped = {}, nil, false
  local function page(offset)
    cancel = request(values, { method = "GET", path = "/sessions/list?limit=100&offset=" .. offset,
      timeout = 20, retry = true }, function(ok, result, err)
        if stopped then return end
        if not ok then return on_done(false, nil, err) end
        for _, entry in ipairs(result.sessions or {}) do records[#records + 1] = entry end
        if result.has_more and tonumber(result.next_offset) and result.next_offset > offset then
          return page(result.next_offset)
        end
        on_done(true, { sessions = records })
      end, schedule)
  end
  page(0)
  return function() stopped = true; if cancel then cancel() end end
end

--- Read one saved session as display text. The machine renders the record, so
--- the reader never decodes a transcript JSON at all: opening a chat in the
--- history is one bounded string over the wire, not a multi-megabyte parse on
--- an e-reader — the crash "entering a chat in the history" was.
function Client.sessions_read(values, id, max_chars, on_done, schedule)
  return request(values, {
    method = "GET",
    path = "/sessions/read?id=" .. tostring(id)
      .. "&max_chars=" .. tostring(tonumber(max_chars) or 100000),
    timeout = 30,
    retry = true,
  }, on_done, schedule)
end

function Client.sessions_delete(values, id, on_done, schedule)
  return request(values, { method = "POST", path = "/sessions/delete",
                           payload = { id = id }, timeout = 20 },
    on_done, schedule)
end

return Client
