--[[--
HTTP for KOShell.

`request` is a plain blocking call (LuaSocket + ltn12), the same shape the
KOReader print plugin uses.

`requestAsync` is what the agent uses. On a device it forks a child that does
the blocking call and hands the answer back through a pipe, while the parent
stays on KOReader's UI loop and can keep updating a status line. If forking is
not available (a desktop build without the helper, or a test harness), it runs
the same call from a scheduled callback instead and says so, so a slow request
freezing the screen is never a surprise.

Both paths return the same thing: ok, result, err, where
result = { status = <number>, body = <string>, headers = <table|nil> }
]]

local http = require("socket.http")
local ltn12 = require("ltn12")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local ok_https, https = pcall(require, "ssl.https")
if not ok_https then https = nil end

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then ffi = nil end

local ok_ffiutil, ffiutil = pcall(require, "ffi/util")
if not ok_ffiutil then ffiutil = nil end

local Http = {}

Http.DEFAULT_TIMEOUT = 120
-- A connect gets its own, much shorter budget: a dead or sleeping network
-- should fail in seconds so the retry and the backup provider can take over
-- while the reader is still watching, instead of holding the line for the
-- full request timeout. Only *receiving* an answer is allowed to be slow.
Http.CONNECT_TIMEOUT = 15
-- A successful probe is trusted this long: rounds of one session are seconds
-- apart, so this is one probe per session in practice. A failure is remembered
-- only briefly, so the next retry gets a real answer from the network.
Http.PROBE_CACHE_SECONDS = 15
Http.PROBE_FAILURE_SECONDS = 2
Http.USER_AGENT = "KOShell/1.0 (KOReader)"
-- A response body is never kept past this. The bridge already caps tool
-- outputs (64k/stream) and file reads (512k), but fetch_page allows 2MB and
-- an AI provider can stream back a huge reasoning dump; without a cap the
-- concat + JSON encode/decode + pipe payload is 3-4x transient memory.
-- Over the cap the request fails with a readable sentence instead of OOMing.
Http.MAX_BODY_BYTES = 3 * 1024 * 1024
-- How many redirects one request may follow.
--
-- LuaSocket follows a redirect only when the request has no body, so an API
-- endpoint that answers a POST with "moved here" (a missing trailing slash, a
-- moved v1 path, a regional redirect) reached the plugin as a page of HTML —
-- and a page of HTML is exactly what the reader saw as "the provider returned
-- something that isn't JSON". Follow them here, and keep credentials and the
-- request body within the original origin.
Http.MAX_REDIRECTS = 3
local REDIRECT_STATUSES = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }
local CREDENTIAL_HEADERS = {
  authorization = true, ["proxy-authorization"] = true, cookie = true,
  ["x-koshell-token"] = true, ["chatgpt-account-id"] = true, ["api-key"] = true,
  ["x-key"] = true, ["x-api-key"] = true, ["x-goog-api-key"] = true,
}

--- Those helpers exist only in KOReader's own ffi/util, so this is how the
--- plugin knows which path it can take.
function Http.can_fork()
  return ffi ~= nil and ffiutil ~= nil
    and type(ffiutil.runInSubProcess) == "function"
    and type(ffiutil.getNonBlockingReadSize) == "function"
    and type(ffiutil.isSubProcessDone) == "function"
end

--- Write a whole buffer to a pipe fd: write(2) on a pipe can return short.
local function write_all(fd, data)
  local pointer = ffi.cast("const char*", data)
  local total = #data
  local written = 0
  while written < total do
    local count = tonumber(ffi.C.write(fd, pointer + written, total - written))
    if not count or count < 0 then
      if ffi.errno() == 4 then -- EINTR
        count = 0
      else
        return false
      end
    end
    written = written + count
  end
  return true
end

--- Split an endpoint into the pieces a TCP connect needs. Kept here rather
--- than in a URL library because KOReader's LuaSocket build may not ship
--- socket.url, and the shapes this plugin uses are simple.
function Http.parse_url(url)
  local text = tostring(url or ""):match("^%s*(.-)%s*$")
  local scheme, rest = text:match("^(https?)://(.+)$")
  if not scheme then
    return nil, "only http and https URLs are supported"
  end
  if text:find("%c") then return nil, "the URL contains a control character" end
  local authority, path = rest:match("^([^/?#]+)(.*)$")
  if not authority then return nil, "the URL has no host in it" end
  if authority:find("[%s%c@]") or authority:find("\\", 1, true) then
    return nil, "the URL has an invalid host"
  end
  if path == "" then path = "/" elseif path:sub(1, 1) ~= "/" then path = "/" .. path end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^%[([^%]]+)%]:(%d+)$")
    if not host then host = authority:match("^%[([^%]]+)%]$") end
  else
    host, port = authority:match("^([^:]+):(%d+)$")
    if not host then host = authority:match("^([^:]+)$") end
  end
  if not host or host == "" then
    return nil, "the URL has no host in it"
  end
  local port_number = tonumber(port) or (scheme == "https" and 443 or 80)
  if port_number < 1 or port_number > 65535 then return nil, "the URL has an invalid port" end
  return {
    scheme = scheme,
    host = host,
    port = port_number,
    path = path or "/",
  }
end

--- Turn a LuaSocket connect failure into a sentence that says what to do. The
--- probe exists to make the reader's next action obvious, not to report errno.
function Http.describe_connect_error(parsed, err, timeout)
  local where = tostring(parsed.host) .. ":" .. tostring(parsed.port)
  local text = tostring(err or ""):lower()
  local reason
  if text:find("timeout", 1, true) or text:find("timed out", 1, true) then
    reason = "it did not answer within " .. tostring(timeout or Http.CONNECT_TIMEOUT)
      .. "s (the Wi-Fi may be asleep, or the service may be down)"
  elseif text:find("refused", 1, true) then
    reason = "the connection was refused (the service may be down, or the "
      .. "address and port may be wrong)"
  elseif text:find("name or service not known", 1, true)
      or text:find("nodename", 1, true)
      or text:find("name resolution", 1, true)
      or text:find("host not found", 1, true)
      or text:find("no address", 1, true) then
    reason = "the reader could not look up the name (the Wi-Fi may be off, "
      .. "or the address may be misspelled)"
  elseif text:find("network is unreachable", 1, true)
      or text:find("no route", 1, true) then
    reason = "there is no route to it (the Wi-Fi may be off)"
  elseif text:find("ssl", 1, true) or text:find("certificate", 1, true) then
    reason = "the secure connection failed (" .. tostring(err) .. ")"
  else
    reason = tostring(err or "the connection failed")
  end
  return "could not reach " .. where .. ": " .. reason
end

--- The real TCP connect. Separate so a test can watch the timeout without a
--- network, and so the rest of the file has one place that knows LuaSocket.
--- Returns ok, err, skipped: `skipped` is true on a build with no LuaSocket
--- (the test harness), where the probe cannot say anything and must not stop a
--- request.
function Http.connect_host(host, port, timeout)
  local socket_ok, socket = pcall(require, "socket")
  if not socket_ok or type(socket) ~= "table" or type(socket.tcp) ~= "function" then
    return true, nil, true
  end
  local sock, create_err = socket.tcp()
  if not sock then
    return false, create_err or "could not create a socket"
  end
  pcall(function() sock:settimeout(timeout) end)
  local connected, connect_err = sock:connect(host, port)
  pcall(function() sock:close() end)
  if connected then return true end
  return false, connect_err or "the connection failed"
end

local probe_cache = {}

--- Forget cached reachability. Used by tests, and by an explicit diagnostic.
function Http.reset_probe_cache()
  probe_cache = {}
end

--- Prove that the provider's host is reachable before spending a long request
--- on it. This is a TCP connect only: it checks DNS and the route, not the
--- certificate or the key (the request itself does those). Success and failure
--- are cached briefly; see PROBE_CACHE_SECONDS.
function Http.probe(url, opts)
  opts = opts or {}
  local parsed, parse_err = Http.parse_url(url)
  if not parsed then
    return false, nil, parse_err
  end
  local key = parsed.scheme .. "://" .. parsed.host .. ":" .. tostring(parsed.port)
  local now = os.time()
  local cached = probe_cache[key]
  if cached and not opts.force then
    local lifetime = cached.ok and Http.PROBE_CACHE_SECONDS
      or Http.PROBE_FAILURE_SECONDS
    if now - cached.at < lifetime then
      return cached.ok, cached.info, cached.err
    end
  end

  local timeout = tonumber(opts.connect_timeout) or Http.CONNECT_TIMEOUT
  local started = os.time()
  local ok, connect_err, skipped = Http.connect_host(parsed.host, parsed.port, timeout)
  local info = {
    host = parsed.host,
    port = parsed.port,
    scheme = parsed.scheme,
    elapsed = os.time() - started,
    skipped = skipped or nil,
  }
  if skipped then
    -- No socket library: say nothing rather than invent a failure.
    return true, info
  end
  if not ok then
    local message = Http.describe_connect_error(parsed, connect_err, timeout)
    probe_cache[key] = { ok = false, info = info, err = message, at = now }
    return false, info, message
  end
  probe_cache[key] = { ok = true, info = info, at = now }
  return true, info
end

--- The probe through the same non-blocking path as a request: a fork on a
--- device, a scheduled callback elsewhere. Calls on_done(ok, info, err).
function Http.probeAsync(url, opts, on_done, schedule)
  opts = Util.shallow_copy(opts or {})
  opts.url = url
  opts.probe_only = true
  return Http.requestAsync(opts, function(ok, result, err)
    if not ok then return on_done(false, nil, err) end
    local info = nil
    if result and type(result.body) == "string" and result.body ~= "" then
      local decoded_ok, decoded = pcall(function()
        return require("json").decode(result.body)
      end)
      if decoded_ok and type(decoded) == "table" then info = decoded end
    end
    on_done(true, info or {}, nil)
  end, schedule)
end

--- A header value, whatever case the server sent it in. LuaSocket lowercases
--- header names; the test transport (and some servers) do not.
function Http.header_value(headers, name)
  if type(headers) ~= "table" then return nil end
  local wanted = string.lower(tostring(name or ""))
  for key, value in pairs(headers) do
    if string.lower(tostring(key)) == wanted then return value end
  end
  return nil
end

--- The absolute URL a redirect points at. A relative location ("/v1/models",
--- "models") is resolved against the URL it came from, because a service that
--- answers "moved" often answers with a path.
function Http.resolve_redirect(base, location)
  location = Util.trim(tostring(location or ""))
  if location == "" then return nil end
  if location:match("^https?://") then return location end
  if location:match("^[%a][%w+.-]*:") then return nil end
  local parsed = Http.parse_url(base)
  if not parsed then return nil end
  if location:sub(1, 2) == "//" then return parsed.scheme .. ":" .. location end
  local authority = parsed.host
  if authority:find(":", 1, true) then authority = "[" .. authority .. "]" end
  local default_port = (parsed.scheme == "https") and 443 or 80
  if parsed.port and parsed.port ~= default_port then
    authority = authority .. ":" .. tostring(parsed.port)
  end
  if location:sub(1, 1) == "#" then return base:gsub("#.*$", "") .. location end
  local path = (parsed.path or "/"):gsub("[?#].*$", "")
  if location:sub(1, 1) == "?" then return parsed.scheme .. "://" .. authority .. path .. location end
  if location:sub(1, 1) == "/" then path = location
  else path = path:gsub("/[^/]*$", "/") .. location end
  local pathname, suffix = path:match("^([^?#]*)(.*)$")
  local segments = {}
  for segment in pathname:gmatch("[^/]+") do
    if segment == ".." then table.remove(segments)
    elseif segment ~= "." then segments[#segments + 1] = segment end
  end
  path = "/" .. table.concat(segments, "/")
  if pathname:sub(-1) == "/" and path ~= "/" then path = path .. "/" end
  return parsed.scheme .. "://" .. authority .. path .. suffix
end

-- The words a secure-connection failure comes with.
local TLS_MARKERS = {
  "ssl", "handshake", "tlsv", "certificate", "unknown protocol",
  "wrong version", "no shared cipher", "alert",
}

--- True when a failure is about the secure connection rather than about the
--- network or the service.
function Http.is_tls_error(err)
  local text = tostring(err or ""):lower()
  for _, marker in ipairs(TLS_MARKERS) do
    if text:find(marker, 1, true) then return true end
  end
  return false
end

local function redirect_error(from, to, opts)
  if not from or not to then return "the service redirected to an invalid HTTP URL" end
  if from.scheme == to.scheme and from.port == to.port and from.host:lower() == to.host:lower() then
    return nil
  end

  local method = tostring(opts.method or "GET"):upper()
  local protected = opts.redirect_same_origin or opts.body ~= nil or (method ~= "GET" and method ~= "HEAD")
  for name in pairs(opts.headers or {}) do
    if CREDENTIAL_HEADERS[tostring(name):lower()] then protected = true end
  end
  if protected then return "the service redirected to a different origin. Use the final URL in settings." end
  if from.scheme == "https" and to.scheme ~= "https" then
    return "the service redirected from HTTPS to an unencrypted connection"
  end
end

--- One blocking request. `opts`: url, method, headers, body, timeout,
--- content_type, insecure. Never throws: a failure comes back as ok=false with
--- a sentence a user can read.
---
--- Redirects are followed here rather than by LuaSocket, which follows them
--- only for a request without a body — and every chat request has one.
function Http.request(opts)
  opts = opts or {}
  local url = Util.trim(opts.url)
  if Util.is_empty(url) then
    return false, nil, "no URL to request"
  end
  local origin, url_err = Http.parse_url(url)
  if not origin then return false, nil, url_err end

  local current = Util.shallow_copy(opts)
  current.url = url
  -- LuaSocket sends no Accept-Encoding at all, and a service that reads that
  -- as "anything goes" may answer with a gzip body — which this reader cannot
  -- read, and which then arrives as "something that is not JSON". Asking for
  -- the plain thing keeps the answer readable.
  current.headers = Util.shallow_copy(current.headers or {})
  current.headers["Accept-Encoding"] = current.headers["Accept-Encoding"] or "identity"
  local hops = 0

  while true do
    if type(current.validate_url) == "function" then
      local allowed, reason = current.validate_url(current.url)
      if not allowed then return false, nil, reason end
    end
    local ok, result, err = Http.request_once(current)
    if not ok then return false, nil, err end

    local status = tonumber(result.status) or 0
    local location = Http.header_value(result.headers, "location")
    local redirecting = REDIRECT_STATUSES[status] and location and location ~= ""
    if not redirecting then
      result.final_url = current.url
      return true, result, nil
    end

    hops = hops + 1
    if hops > Http.MAX_REDIRECTS then
      return false, nil, "the service kept redirecting the request (" .. tostring(hops - 1) .. " times)"
    end
    local next_url = Http.resolve_redirect(current.url, location)
    local target = next_url and Http.parse_url(next_url)
    local err = redirect_error(origin, target, current)
    if err then return false, nil, err end

    current.url = next_url
    origin = target
    if status == 303 then
      -- 303 means "go and ask for it as a GET instead".
      current.method = "GET"
      current.body = nil
      current.headers = Util.shallow_copy(current.headers)
      for name in pairs(current.headers) do
        if tostring(name):lower() == "content-length" then current.headers[name] = nil end
      end
    end
  end
end

--- The transport itself: one request, no redirects. Split out so the redirect
--- loop above has a single place that talks to LuaSocket.
function Http.request_once(opts)
  opts = opts or {}
  local url = opts.url
  local headers = Util.shallow_copy(opts.headers or {})
  headers["User-Agent"] = headers["User-Agent"] or Http.USER_AGENT
  -- LuaSocket sends no Accept-Encoding at all, and a service that reads that
  -- as "anything goes" may answer with a gzip body — which this reader cannot
  -- read, and which then arrives as "something that is not JSON". Asking for
  -- the plain thing keeps the answer readable.
  headers["Accept-Encoding"] = headers["Accept-Encoding"] or "identity"
  if opts.body then
    headers["Content-Length"] = tostring(#opts.body)
  end
  if opts.content_type and not headers["Content-Type"] then
    headers["Content-Type"] = opts.content_type
  end

  local timeout = tonumber(opts.timeout) or Http.DEFAULT_TIMEOUT
  local transport = http
  local request_options = {
    url = url,
    method = opts.method or (opts.body and "POST" or "GET"),
    headers = headers,
    redirect = false,
  }
  if opts.body then
    request_options.source = ltn12.source.string(opts.body)
  end

  if Util.starts_with(url, "https://") then
    if not https then
      return false, nil, "this KOReader build has no HTTPS support"
    end
    transport = https
    -- A caller can opt in to an unverified connection for a self-signed bridge.
    -- Other callers use the KOReader build's LuaSec settings.
    if opts.insecure then
      request_options.protocol = "any"
      request_options.options = { "all", "no_sslv2", "no_sslv3" }
      request_options.verify = "none"
    end
  end

  -- Connect and receive are different budgets, deliberately. A dead network
  -- must fail fast (CONNECT_TIMEOUT) so the retry and the backup provider can
  -- do their work while the reader is still watching; a *slow* answer must
  -- be waited for patiently, because reasoning models routinely think for
  -- minutes before the first byte arrives. Setting both to the same value
  -- made a sleeping router cost silent minutes AND a live model time out —
  -- the two halves of the "error connecting" reports.
  --
  -- The fast-connect half is a separate TCP probe. LuaSocket's own timeout is
  -- global to the request: whatever is set for the connect also cuts off the
  -- wait for the first token, so a 15s connect timeout was what timed out a
  -- reasoning model. The probe settles the network first; the request then
  -- gets the whole budget for reading.
  local connect_timeout = tonumber(opts.connect_timeout) or Http.CONNECT_TIMEOUT
  if opts.probe_connection ~= false then
    local reachable, _, probe_err = Http.probe(url, { connect_timeout = connect_timeout })
    if not reachable then
      return false, nil, probe_err
    end
  end
  local socketutil_ok, socketutil = pcall(require, "socketutil")
  if socketutil_ok and socketutil and type(socketutil.set_timeout) == "function" then
    -- Both values are the full request budget: the block timeout is what the
    -- socket uses while waiting for the first byte, and that wait is exactly
    -- the reasoning model's thinking time.
    socketutil:set_timeout(timeout, timeout)
  elseif transport == https and https then
    https.TIMEOUT = timeout
  end

  local chunks = {}
  local kept = 0
  local over_cap = false
  local body_cap = math.max(1024, math.min(Http.MAX_BODY_BYTES,
    tonumber(opts.max_body_bytes) or Http.MAX_BODY_BYTES))
  request_options.sink = function(chunk, err)
    if chunk then
      kept = kept + #chunk
      if kept > body_cap then
        over_cap = true
        -- Returning nil (not 1) is what tells ltn12 to stop the pump: a plain
        -- "return 1" keeps the socket reading, so an oversized answer was still
        -- downloaded in full and only dropped afterwards. Aborting here closes
        -- the connection as soon as the cap is passed; the readable sentence
        -- comes from the over_cap check after the request.
        return nil, "the answer passed the body-size cap"
      end
      chunks[#chunks + 1] = chunk
      return 1
    end
    return 1
  end
  local ok, first, status, headers_in, status_line = pcall(transport.request, request_options)
  if over_cap then
    return false, nil, "the server's answer was larger than "
      .. Util.format_bytes(body_cap)
      .. " and was dropped to protect the reader's memory; ask for less"
  end
  local body = table.concat(chunks)

  if not ok or tonumber(status) == nil then
    -- LuaSocket returns nil plus a message, or can raise inside the transport.
    local reason = Util.one_line(ok and status or first, 200)
    if reason == "" then
      reason = "the connection failed with no reason given (a weak Wi-Fi moment, "
        .. "or the service dropping the phone)"
    end
    local parsed = Http.parse_url(url)
    if parsed then
      local message = Http.describe_connect_error(parsed, reason, connect_timeout)
      if Http.is_tls_error(reason) then
        message = message .. ". The secure connection was refused: this reader's "
          .. "TLS library and the service may not agree, or the service may be "
          .. "down for a moment. Try again in a minute."
      end
      return false, nil, message
    end
    return false, nil, "could not reach " .. url .. ": " .. reason
  end
  return true, {
    status = tonumber(status),
    body = body,
    headers = headers_in,
    status_line = status_line,
  }
end

--- One blocking download to a file. `opts`: url, headers, timeout, insecure.
--- Never throws: a failure comes back as ok=false with a sentence, and the
--- partial file is removed so a cut download never looks like a whole one.
--- The response is *streamed* to storage through a sink — it never lands in
--- memory, so a book is not bounded by MAX_BODY_BYTES like a JSON answer is.
function Http.download(dest_path, opts)
  opts = opts or {}
  local url = Util.trim(opts.url)
  if Util.is_empty(url) then return false, nil, "no URL to download from" end
  if Util.is_empty(dest_path) then return false, nil, "nowhere to save the file" end
  local origin, url_err = Http.parse_url(url)
  if not origin then return false, nil, url_err end

  local headers = Util.shallow_copy(opts.headers or {})
  headers["User-Agent"] = headers["User-Agent"] or Http.USER_AGENT
  headers["Accept-Encoding"] = headers["Accept-Encoding"] or "identity"

  local timeout = tonumber(opts.timeout) or Http.DEFAULT_TIMEOUT
  local transport = http
  local request_options = {
    url = url,
    method = opts.method or "GET",
    headers = headers,
    redirect = false,
  }
  if opts.body then
    request_options.source = ltn12.source.string(opts.body)
    headers["Content-Length"] = tostring(#opts.body)
    headers["Content-Type"] = headers["Content-Type"] or "application/json"
  end
  if Util.starts_with(url, "https://") then
    if not https then return false, nil, "this KOReader build has no HTTPS support" end
    transport = https
    if opts.insecure then
      request_options.protocol = "any"
      request_options.options = { "all", "no_sslv2", "no_sslv3" }
      request_options.verify = "none"
    end
  end

  local connect_timeout = tonumber(opts.connect_timeout) or Http.CONNECT_TIMEOUT
  if opts.probe_connection ~= false then
    local reachable, _, probe_err = Http.probe(url, { connect_timeout = connect_timeout })
    if not reachable then return false, nil, probe_err end
  end
  local socketutil_ok, socketutil = pcall(require, "socketutil")
  if socketutil_ok and socketutil and type(socketutil.set_timeout) == "function" then
    socketutil:set_timeout(timeout, timeout)
  elseif transport == https and https then
    https.TIMEOUT = timeout
  end

  local handle, open_err = io.open(dest_path, "wb")
  if not handle then
    return false, nil, "the file could not be saved (" .. tostring(open_err or "open failed")
      .. "); is there space on this reader?"
  end
  local kept = 0
  local write_failed = false
  local over_limit = false
  request_options.sink = function(chunk, err)
    if chunk then
      kept = kept + #chunk
      if opts.max_bytes and kept > opts.max_bytes then
        over_limit = true
        return nil, "download exceeds the size limit"
      end
      if not handle:write(chunk) then
        -- Disk full (or the reader pulled the storage): abort the pump; the
        -- caller removes the partial file so it is never mistaken for a
        -- complete download.
        write_failed = true
        return nil, "could not write to storage (is there space on this reader?)"
      end
      return 1
    end
    if err then return nil, err end
    return 1
  end

  local ok, first, status, headers_in, status_line = pcall(transport.request, request_options)
  local closed = handle:close()
  if not closed then write_failed = true end

  if over_limit then
    os.remove(dest_path)
    return false, nil, "the download exceeds the size limit; the partial file was removed"
  end

  if write_failed then
    pcall(os.remove, dest_path)
    return false, nil, "the file could not be saved: storage ran out mid-download "
      .. "(kept " .. Util.format_bytes(kept) .. "); the partial file was removed"
  end

  if not ok or tonumber(status) == nil then
    local reason = Util.one_line(ok and status or first, 200)
    if reason == "" then reason = "the connection failed" end
    pcall(os.remove, dest_path)
    local parsed = Http.parse_url(url)
    if parsed then
      return false, nil, Http.describe_connect_error(parsed, reason, connect_timeout)
    end
    return false, nil, "could not reach " .. url .. ": " .. reason
  end

  local code = tonumber(status)
  local location = Http.header_value(headers_in, "location")
  if REDIRECT_STATUSES[code] and location and location ~= "" then
    os.remove(dest_path)
    local hops = (tonumber(opts.download_redirects) or 0) + 1
    if hops > Http.MAX_REDIRECTS then return false, nil, "the download kept redirecting" end
    local next_url = Http.resolve_redirect(url, location)
    local target = next_url and Http.parse_url(next_url)
    local err = redirect_error(origin, target, opts)
    if err then return false, nil, err end
    local redirected = Util.shallow_copy(opts)
    redirected.url, redirected.download_redirects = next_url, hops
    redirected.headers = Util.shallow_copy(opts.headers or {})
    if code == 303 then
      redirected.method, redirected.body = "GET", nil
      for name in pairs(redirected.headers) do
        if tostring(name):lower() == "content-length" then redirected.headers[name] = nil end
      end
    end
    return Http.download(dest_path, redirected)
  end
  if code < 200 or code >= 300 then
    -- The file holds the error JSON, if any: read a line of it for the reader,
    -- then take the file away so it is never mistaken for the download.
    local body = ""
    local probe = io.open(dest_path, "rb")
    if probe then
      body = probe:read(800) or ""
      probe:close()
    end
    pcall(os.remove, dest_path)
    local message = ""
    local json_ok, decoded = pcall(function() return require("json").decode(body or "") end)
    if json_ok and type(decoded) == "table" and decoded.error then
      message = tostring(decoded.error)
    else
      message = Util.one_line(body or "", 200)
    end
    if Util.is_empty(message) then message = "the service answered HTTP " .. tostring(code) end
    return false, nil, message
  end
  local expected = tonumber(Http.header_value(headers_in, "content-length"))
  if expected and expected ~= kept then
    os.remove(dest_path)
    return false, nil, "the download was incomplete; the partial file was removed"
  end
  return true, { status = code, bytes = kept, headers = headers_in, status_line = status_line }
end

--- Encode/decode for a download's child -> parent pipe: only the status and
--- the byte count travel, never the file itself.
function Http.encode_download_result(result, err)
  local json = require("json")
  if result then
    return json.encode({ status = result.status or 0, bytes = result.bytes or 0 })
  end
  return json.encode({ status = 0, bytes = 0, error = tostring(err or "unknown error") })
end

function Http.decode_download_result(raw)
  local json = require("json")
  if type(raw) == "string" and #raw > Http.MAX_BODY_BYTES + 1024 then
    return false, nil, "the download process returned an oversized answer (dropped)"
  end
  local ok, decoded = pcall(json.decode, raw or "")
  if not ok or type(decoded) ~= "table" then
    return false, nil, "the download process returned something unreadable"
  end
  local status = type(decoded.status) == "number" and decoded.status or nil
  if not status or status == 0 then
    return false, nil, tostring(decoded.error or "the download failed")
  end
  return true, { status = status, bytes = type(decoded.bytes) == "number" and decoded.bytes or 0 }
end

--- Encode/decode for the child -> parent pipe. Separate functions so they can
--- be tested without forking anything.
function Http.encode_child_result(result, err)
  local json = require("json")
  if result then
    return json.encode({ status = result.status or 0, body = result.body or "",
      final_url = result.final_url,
      content_type = Http.header_value(result.headers, "content-type") })
  end
  return json.encode({ status = 0, body = "", error = tostring(err or "unknown error") })
end

function Http.decode_child_result(raw)
  local json = require("json")
  if type(raw) == "string" and #raw > Http.MAX_BODY_BYTES + 1024 then
    return false, nil, "the request process returned an oversized answer (dropped)"
  end
  local ok, decoded = pcall(json.decode, raw or "")
  if not ok or type(decoded) ~= "table" then
    return false, nil, "the request process returned something unreadable"
  end
  local status = type(decoded.status) == "number" and decoded.status or nil
  if not status or status == 0 then
    return false, nil, tostring(decoded.error or decoded.body or "the request failed")
  end
  return true, { status = status, body = type(decoded.body) == "string" and decoded.body or "",
    final_url = type(decoded.final_url) == "string" and decoded.final_url or nil,
    headers = { ["content-type"] = type(decoded.content_type) == "string" and decoded.content_type or "" } }
end

--- The blocking call as the forked child runs it: the answer goes down the
--- pipe as JSON. A probe shares the same pipe and returns its small info table
--- in the body, so there is one non-blocking path for both.
local function run_blocking(opts)
  if opts.probe_only then
    local ok, info, err = Http.probe(opts.url, opts)
    if not ok then return false, nil, err end
    return true, { status = 200, body = Http.encode(info or {}) or "{}" }
  end
  local ok, result, err = Http.request(opts)
  local status = result and tonumber(result.status) or 0
  if ok and result and status >= 200 and status < 300
      and type(opts.response_transform) == "function" then
    local transformed, body, transform_err = pcall(opts.response_transform, result.body)
    if not transformed or type(body) ~= "string" then
      return false, result, tostring(transformed and transform_err or body)
    end
    result.body = body
  end
  return ok, result, err
end

local function child_fetch(pid, write_fd, opts)
  if not pid or not write_fd then return end
  local called, ok, result, err = pcall(run_blocking, opts)
  local payload
  if called and ok and result then
    payload = Http.encode_child_result(result, nil)
  elseif called then
    payload = Http.encode_child_result(nil, err or "the request failed")
  else
    payload = Http.encode_child_result(nil, result)
  end
  write_all(write_fd, payload)
  ffi.C.close(write_fd)
  pcall(function() ffi.C._exit(0) end)
end

--- Non-blocking request. `opts` as for Http.request, plus:
---   schedule(delay, fn)  how to come back on the UI loop (defaults to
---                       UIManager:scheduleIn), injectable for tests
--- `on_done(ok, result, err)` is called exactly once, on the UI loop, unless the
--- returned cancel function is called first.
function Http.requestAsync(opts, on_done, schedule)
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end

  if not Http.can_fork() then
    -- No forking here: run it from the next tick of the UI loop. The screen is
    -- held while the request runs, which is why the README says the bridge and
    -- the API want to be quick.
    Log.dbg("no subprocess support: running the request on the UI loop")
    local cancelled = false
    schedule(0, function()
      if cancelled then return end
      local ok, result, err = run_blocking(opts)
      if not cancelled then on_done(ok, result, err) end
    end)
    return function() cancelled = true end
  end

  local pid, read_fd = ffiutil.runInSubProcess(function(child_pid, child_fd)
    child_fetch(child_pid, child_fd, opts)
  end, true)
  if not pid or not read_fd then
    schedule(0, function() on_done(false, nil, "could not start a request process") end)
    return function() end
  end

  local cancelled = false
  local chunk_size = 65536
  local buffer = ffi.new("char[?]", chunk_size)
  local pointer = ffi.cast("void*", buffer)
  local parts = {}
  local pipe_bytes = 0
  local pipe_over_cap = false

  local function finish()
    pcall(function() ffi.C.close(read_fd) end)
    if cancelled then return end
    if pipe_over_cap then
      on_done(false, nil, "the server's answer was larger than "
        .. Util.format_bytes(Http.MAX_BODY_BYTES)
        .. " and was dropped to protect the reader's memory; ask for less")
      return
    end
    local ok, result, err = Http.decode_child_result(table.concat(parts))
    on_done(ok, result, err)
  end

  local function pipe_full()
    return pipe_bytes > Http.MAX_BODY_BYTES + 65536
  end

  local function poll()
    if cancelled then return end
    while true do
      local available = ffiutil.getNonBlockingReadSize(read_fd) or 0
      if available > 0 then
        local count = tonumber(ffi.C.read(read_fd, pointer, chunk_size))
        if count and count > 0 then
          pipe_bytes = pipe_bytes + count
          if pipe_full() then
            -- Stop reading: terminate the child and fail cleanly rather than
            -- accumulating a multi-MB pipe payload on an e-reader.
            pipe_over_cap = true
            pcall(function() ffiutil.terminateSubProcess(pid) end)
            finish()
            return
          end
          parts[#parts + 1] = ffi.string(pointer, count)
        else
          finish()
          return
        end
      elseif ffiutil.isSubProcessDone(pid) then
        while true do
          local count = tonumber(ffi.C.read(read_fd, pointer, chunk_size))
          if not count or count <= 0 then break end
          pipe_bytes = pipe_bytes + count
          if pipe_full() then
            pipe_over_cap = true
            break
          end
          parts[#parts + 1] = ffi.string(pointer, count)
        end
        finish()
        return
      else
        schedule(0.15, poll)
        return
      end
    end
  end

  schedule(0.15, poll)

  return function()
    if cancelled then return end
    cancelled = true
    pcall(function() ffiutil.terminateSubProcess(pid) end)
    pcall(function() ffi.C.close(read_fd) end)
  end
end

local function child_download(pid, write_fd, dest_path, opts)
  if not pid or not write_fd then return end
  local called, ok, result, err = pcall(Http.download, dest_path, opts)
  local payload
  if called and ok and result then
    payload = Http.encode_download_result(result, nil)
  elseif called then
    payload = Http.encode_download_result(nil, err or "the download failed")
  else
    payload = Http.encode_download_result(nil, result)
  end
  write_all(write_fd, payload)
  ffi.C.close(write_fd)
  pcall(function() ffi.C._exit(0) end)
end

--- Non-blocking download to a file. Same shape as requestAsync — forked
--- child on a device, scheduled callback elsewhere — but the child writes
--- the response *straight to storage* and only its status and byte count
--- come back through the pipe. A book therefore downloads in chunks, not in
--- RAM, which is how the reader's own downloads work. `on_done(ok, result,
--- err)` with `result = {status, bytes}`, called once unless cancelled.
function Http.downloadAsync(dest_path, opts, on_done, schedule)
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  if not Http.can_fork() then
    Log.dbg("no subprocess support: downloading on the UI loop")
    local cancelled = false
    schedule(0, function()
      if cancelled then return end
      local ok, result, err = Http.download(dest_path, opts)
      if not cancelled then on_done(ok, result, err) end
    end)
    return function() cancelled = true; os.remove(dest_path) end
  end

  local pid, read_fd = ffiutil.runInSubProcess(function(child_pid, child_fd)
    child_download(child_pid, child_fd, dest_path, opts)
  end, true)
  if not pid or not read_fd then
    schedule(0, function() on_done(false, nil, "could not start a download process") end)
    return function() end
  end

  local cancelled = false
  local chunk_size = 65536
  local buffer = ffi.new("char[?]", chunk_size)
  local pointer = ffi.cast("void*", buffer)
  local parts = {}

  local function finish()
    pcall(function() ffi.C.close(read_fd) end)
    if cancelled then return end
    local ok, result, err = Http.decode_download_result(table.concat(parts))
    on_done(ok, result, err)
  end

  local function poll()
    if cancelled then return end
    while true do
      local available = ffiutil.getNonBlockingReadSize(read_fd) or 0
      if available > 0 then
        local count = tonumber(ffi.C.read(read_fd, pointer, chunk_size))
        if count and count > 0 then
          parts[#parts + 1] = ffi.string(pointer, count)
        else
          finish()
          return
        end
      elseif ffiutil.isSubProcessDone(pid) then
        while true do
          local count = tonumber(ffi.C.read(read_fd, pointer, chunk_size))
          if not count or count <= 0 then break end
          parts[#parts + 1] = ffi.string(pointer, count)
        end
        finish()
        return
      else
        schedule(0.15, poll)
        return
      end
    end
  end

  schedule(0.15, poll)
  return function()
    if cancelled then return end
    cancelled = true
    pcall(function() ffiutil.terminateSubProcess(pid) end)
    pcall(function() ffi.C.close(read_fd) end)
  end
end

--- Why an answer is not JSON, in the reader's terms. The three shapes that
--- actually happen are worth naming, because each one has a different next
--- step: an empty body is a service that gave up, a compressed body is a
--- service that ignored the request, and a page of HTML is a proxy, a
--- sign-in wall or a wrong endpoint — never the API answering.
function Http.explain_non_json(result)
  local body = tostring((result and result.body) or "")
  local status = tostring((result and result.status) or "?")
  local encoding = tostring(Http.header_value(result and result.headers, "content-encoding") or "")
  local lower = body:lower()
  if Util.is_empty(body) then
    return "the service sent an empty answer (HTTP " .. status .. "), so there was "
      .. "nothing to read. This is usually the service giving up mid-request; try again."
  end
  if encoding ~= "" and encoding ~= "identity" then
    return "the service sent a compressed answer (" .. encoding .. ", HTTP " .. status
      .. ") that this reader cannot read, so it is not JSON. The service should "
      .. "answer in plain text; try again, or use another provider."
  end
  if lower:find("<!doctype html", 1, true) or lower:find("<html", 1, true)
      or lower:find("<head", 1, true) or lower:find("<body", 1, true) then
    return "the service sent a web page instead of JSON (HTTP " .. status
      .. "). That is usually a proxy or a sign-in page in the way, or an "
      .. "endpoint that is not the API's — check the Endpoint in AI settings, "
      .. "and whether the reader's Wi-Fi asks for a sign-in first. This can be "
      .. "temporary, so trying again is worth it."
  end
  local hint = Util.one_line(body, 160)
  return "the service answered with something that is not JSON (HTTP " .. status
    .. "): " .. (hint ~= "" and hint or "an empty body")
    .. ". A service that is briefly unwell often answers like this; try again."
end

--- JSON helpers: the agent speaks JSON everywhere, so a single place that
--- turns "the body is not JSON" into a readable sentence saves a lot of
--- repetition.
function Http.json_request(opts, on_done, schedule)
  opts = opts or {}
  opts.content_type = "application/json"
  return Http.requestAsync(opts, function(ok, result, err)
    if not ok then return on_done(false, nil, err, result) end
    local decoded_ok, decoded = pcall(function()
      return require("json").decode(result.body or "")
    end)
    if not decoded_ok or type(decoded) ~= "table" then
      return on_done(false, nil, Http.explain_non_json(result), result)
    end
    on_done(true, decoded, nil, result)
  end, schedule)
end

function Http.encode(value)
  local ok, encoded = pcall(function() return require("json").encode(value) end)
  if ok then return encoded end
  return nil
end

return Http
