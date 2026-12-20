--[[--
A cheap connection preflight for AI providers.

The AI request itself is the expensive part: a reasoning model may think for
minutes, and a free tier may count every call. When the reader's Wi-Fi is
asleep, the endpoint is misspelled or the key is missing, waiting for that
request to fail is the worst possible way to find out.

This module checks the parts that can be checked cheaply, before the first
request of a session:

  * the settings themselves (endpoint, model, key, account id, sign-in)
  * DNS and a TCP connection to the provider's host, with the short
    CONNECT_TIMEOUT (a dead network fails in seconds, not in minutes)

`Connection.check` is that quick preflight; it is cached for a short time so a
session that makes several rounds does not re-probe on every one.
`Connection.diagnose` is the full check behind AI settings > Diagnose the
connection: it also asks the provider for its model list and says whether the
chosen model is still there, which is what catches a retired model id or a key
that the service will not accept.

Nothing here sends a chat request or spends tokens.
]]

local Http = require("koshell.api.http")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local Connection = {}

-- A connect is allowed to take this long before the reader is told the
-- network is not there. Receiving is handled by http.lua with the full request
-- timeout, because a reasoning model is allowed to think for minutes.
Connection.PROBE_TIMEOUT = 8
-- The model-list request is a diagnostic, never part of a task: keep it short.
Connection.MODELS_TIMEOUT = 20
-- A successful preflight is trusted for this long. Rounds in one session are
-- seconds apart, so this is one probe per session in practice, while a network
-- that comes back is noticed quickly by the next session or retry.
Connection.CACHE_SECONDS = 60
-- A failure is remembered only briefly: a retry two seconds later should get a
-- real answer from the network, not a cached "no".
Connection.FAILURE_SECONDS = 5

local cache = {}

--- Forget every cached answer. Used by the diagnostic screen (which must see
--- the network as it is now) and by the tests.
function Connection.reset()
  cache = {}
end

--- Split an endpoint into the pieces a TCP probe needs. Returns nil plus a
--- readable sentence for anything that is not an http(s) URL.
function Connection.parse_url(url)
  local text = Util.trim(tostring(url or ""))
  local scheme, rest = text:match("^(https?)://(.+)$")
  if not scheme then
    return nil, "only http and https URLs are supported (" .. text .. ")"
  end
  local authority, path = rest:match("^([^/]+)(/.*)$")
  if not authority then authority, path = rest, "/" end
  local host, port
  if authority:sub(1, 1) == "[" then
    host, port = authority:match("^%[([^%]]+)%]:(%d+)$")
    if not host then host = authority:match("^%[([^%]]+)%]$") end
  else
    host, port = authority:match("^([^:]+):(%d+)$")
    if not host then host = authority:match("^([^:]+)$") end
  end
  if Util.is_empty(host) then
    return nil, "the URL has no host in it (" .. text .. ")"
  end
  return {
    scheme = scheme,
    host = host,
    port = tonumber(port) or (scheme == "https" and 443 or 80),
    path = path or "/",
  }
end

--- The provider's model-list URL, on the same base as the chat endpoint. This
--- is the same rule Llm.list_models uses, kept here too so a diagnostic can
--- run without going through the chat code.
function Connection.models_url(values)
  local base = Settings.base_url(values)
  if Util.is_empty(base) then return "" end
  base = base:gsub("/chat/completions$", ""):gsub("/responses$", "")
  return Util.join_url(base, "models")
end

--- Ask the provider for its catalogue. Only used by the full diagnostic: the
--- quick preflight deliberately does not, so it never spends a free-tier
--- request or waits for a long model list.
function Connection._check_models(values, parsed, http, schedule, on_done)
  local provider = Settings.provider(values)
  if provider.device_login then
    -- The ChatGPT plan's backend has no public /models; its curated shortlist
    -- is the answer, and Llm.list_models already handles it that way.
    on_done(true, {
      kind = "reachable",
      warning = "the ChatGPT plan has no public model list; its shortlist is what KOShell offers",
    })
    return function() end
  end

  local url = Connection.models_url(values)
  if Util.is_empty(url) then
    on_done(true, {
      kind = "reachable",
      warning = "there is no model-list URL for this endpoint; the chat request itself will answer",
    })
    return function() end
  end

  local headers = { ["Accept"] = "application/json" }
  local key = Settings.api_key(values)
  if not Util.is_empty(key) then
    headers["Authorization"] = "Bearer " .. key
  end

  return http.requestAsync({
    url = url,
    method = "GET",
    headers = headers,
    timeout = Connection.MODELS_TIMEOUT,
    -- The transport was proved a moment ago; do not probe the same host twice.
    probe_connection = false,
  }, function(ok, result, err)
    if not ok then
      on_done(false, {
        kind = "network",
        host = parsed.host,
        port = parsed.port,
      }, tostring(err))
      return
    end

    local status = tonumber(result and result.status) or 0
    local body = (result and result.body) or ""
    if status == 401 or status == 403 then
      on_done(false, { kind = "auth", status = status },
        "the service refused the API key (HTTP " .. status
        .. "): open AI settings > API key and paste a current key for "
        .. Settings.describe(values))
      return
    elseif status == 404 then
      on_done(false, { kind = "endpoint", status = status },
        "the model-list path was not found (HTTP 404): check AI settings > "
        .. "Endpoint, or choose the provider again so its own endpoint is restored")
      return
    elseif status == 429 then
      on_done(false, { kind = "busy", status = status },
        "the free tier is rate-limited or out of quota (HTTP 429): wait a "
        .. "moment, or set a backup provider in AI settings")
      return
    elseif status >= 500 then
      on_done(false, { kind = "busy", status = status },
        "the service is having trouble (HTTP " .. status
        .. "): this is usually brief; the session retries")
      return
    elseif status < 200 or status >= 300 then
      -- 400/405/422 and odd redirects: the route answered, so the network and
      -- the key reached it; the catalogue is simply not available. That is a
      -- warning, not a reason to refuse the chat endpoint.
      on_done(true, {
        kind = "reachable",
        status = status,
        warning = "the provider answered HTTP " .. status
          .. " for its model list, so the catalogue could not be checked; "
          .. "the chat endpoint may still work",
      })
      return
    end

    local names, seen = {}, {}
    local decoded_ok, decoded = pcall(function()
      return require("json").decode(body)
    end)
    if decoded_ok and type(decoded) == "table" then
      local list = decoded.data or decoded.models or {}
      if type(list) == "table" then
        for _, model in ipairs(list) do
          local name = type(model) == "table" and (model.id or model.name) or nil
          if type(name) == "string" then
            name = name:gsub("^models/", "")
            if not seen[name] then
              seen[name] = true
              names[#names + 1] = name
            end
          end
        end
      end
    end

    local chosen = Settings.model(values)
    local listed = seen[chosen] or seen[chosen:gsub("^models/", "")] or false
    local info = {
      kind = "reachable",
      status = status,
      model_count = #names,
      model_listed = listed,
    }
    if #names > 0 and not listed then
      -- Some providers leave aliases out of /models, so this is a warning, not
      -- a failure. It is still the sentence that prevents the most common
      -- first-message error: a model id the provider has retired.
      info.warning = "the provider's current catalogue does not list " .. chosen
        .. "; if the first answer is a \"model not found\" error, use Fetch the "
        .. "current list and pick one it does list"
    end
    -- And the chat endpoint itself: the model list can be served by a
    -- different path, so this is what catches a wrong Endpoint.
    return Connection._check_endpoint(values, parsed, http, schedule,
      function(endpoint_ok, endpoint_info, endpoint_err)
        if endpoint_ok then
          local merged = Util.merge(info, endpoint_info or {})
          if info.warning and endpoint_info and endpoint_info.warning then
            merged.warning = info.warning .. " " .. endpoint_info.warning
          end
          on_done(true, merged)
        else
          on_done(false, Util.merge(info, endpoint_info or {}), endpoint_err)
        end
      end)
  end, schedule)
end

--- The chat endpoint itself, asked with the wrong method on purpose. A real API
--- answers "405, use POST" (or "400, bad request"), which proves the path is
--- there and that the transport works — without spending a token. A 404 means
--- the path is wrong, which is the mistake this check exists to catch, but it
--- is a warning rather than a failure: some services answer a GET on a chat
--- path with a 404 of their own.
---
--- Only a refused key is a failure here: that answer is unambiguous.
function Connection._check_endpoint(values, parsed, http, schedule, on_done)
  local url = Settings.base_url(values)
  if Util.is_empty(url) then
    on_done(true, { warning = "there is no chat endpoint to check" })
    return function() end
  end
  local headers = { ["Accept"] = "application/json" }
  local key = Settings.api_key(values)
  if not Util.is_empty(key) then
    headers["Authorization"] = "Bearer " .. key
  end

  return http.requestAsync({
    url = url,
    method = "GET",
    headers = headers,
    timeout = Connection.MODELS_TIMEOUT,
    probe_connection = false,
  }, function(ok, result, err)
    if not ok then
      on_done(false, { kind = "network", host = parsed.host, port = parsed.port },
        tostring(err))
      return
    end
    local status = tonumber(result and result.status) or 0
    if status == 401 or status == 403 then
      on_done(false, { kind = "auth", status = status },
        "the service refused the API key (HTTP " .. status
        .. "): open AI settings > API key and paste a current key for "
        .. Settings.describe(values))
      return
    elseif status == 404 then
      on_done(true, {
        kind = "reachable",
        status = status,
        warning = "the chat endpoint answered HTTP 404 to a GET. If the first "
          .. "message fails with \"not found\", the Endpoint in AI settings is "
          .. "wrong: it should end in /chat/completions (or /responses for "
          .. "OpenAI, the ChatGPT plan and Perplexity)",
      })
      return
    elseif status >= 500 then
      on_done(false, { kind = "busy", status = status },
        "the service is having trouble (HTTP " .. status
        .. "): this is usually brief; the session retries")
      return
    end
    -- 200, 400, 405: the path answered, which is all this check asks.
    on_done(true, { kind = "reachable", status = status })
  end, schedule)
end

--- The quick preflight. `opts` may carry `deep` (also ask for the model list),
--- `force` (ignore the cache), and `http` (a fake transport for tests).
--- Calls `on_done(ok, info, err)` exactly once; returns a cancel function.
function Connection.check(values, opts, on_done, schedule)
  opts = opts or {}
  if type(opts) == "function" then
    schedule = on_done
    on_done = opts
    opts = {}
  end
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  local http = opts.http or Http
  local cancelled = false
  local active_cancel = nil

  local function finish(ok, info, err)
    if cancelled then return end
    cancelled = true
    on_done(ok, info, err)
  end

  -- Configuration answers and cache hits come back on the UI loop rather than
  -- inside the caller: the loop's state machine expects the callback to be a
  -- separate turn, exactly like a network answer.
  local function later(ok, info, err)
    schedule(0, function() finish(ok, info, err) end)
    return function() cancelled = true end
  end

  if values.preflight_connection == false and not opts.force then
    return later(true, { skipped = true, reason = "the preflight is switched off" })
  end

  local provider = Settings.provider(values)
  local url = Settings.base_url(values)
  if Util.is_empty(url) then
    return later(false, { kind = "config" },
      "no AI endpoint is set: open AI settings and choose a provider, or type an Endpoint")
  end
  if Util.is_empty(Settings.model(values)) then
    return later(false, { kind = "config" },
      "no model is set: open AI settings and pick one — \"Fetch the current list\" "
      .. "shows the provider's own models")
  end
  if provider.requires_account_id then
    local account = Util.trim(tostring(values[provider.requires_account_id] or ""))
    if account == "" then
      return later(false, { kind = "config" },
        Settings.describe(values) .. " needs its Account ID as well as its API key: "
        .. "open AI settings > Account ID and paste the one from its dashboard")
    end
  end
  if provider.device_login then
    local auth = values.codex_auth
    if type(auth) ~= "table" or Util.is_empty(auth.access or "") then
      return later(false, { kind = "config" },
        "the ChatGPT plan is not signed in yet: open AI settings > Sign in with ChatGPT")
    end
  elseif not provider.keyless and Util.is_empty(Settings.api_key(values)) then
    return later(false, { kind = "auth" },
      "no API key is set for " .. Settings.describe(values)
      .. ": open AI settings > API key and paste one, or pick a keyless provider")
  end

  local key = table.concat({
    tostring(values.provider or ""),
    url,
    Settings.model(values),
    opts.deep and "deep" or "quick",
  }, "|")
  local cached = cache[key]
  local now = os.time()
  local lifetime = cached and cached.ok and Connection.CACHE_SECONDS
    or Connection.FAILURE_SECONDS
  if cached and not opts.force and now - cached.at < lifetime then
    Log.dbg("connection preflight: using the cached answer for", url)
    return later(cached.ok, cached.info, cached.err)
  end

  local parsed, parse_err = Connection.parse_url(url)
  if not parsed then
    return later(false, { kind = "config" }, parse_err)
  end

  active_cancel = http.probeAsync(url, {
    connect_timeout = Connection.PROBE_TIMEOUT,
    -- A diagnosis must see the network as it is now, not the cached answer
    -- from a request a moment ago.
    force = opts.force,
  }, function(ok, info, err)
      if cancelled then return end
      if not ok then
        local message = tostring(err or "the provider could not be reached")
        local failure = { kind = "network", host = parsed.host, port = parsed.port }
        cache[key] = { ok = false, info = failure, err = message, at = os.time() }
        finish(false, failure, message)
        return
      end

      local reachable = {
        kind = "reachable",
        host = parsed.host,
        port = parsed.port,
        scheme = parsed.scheme,
        elapsed = info and info.elapsed or 0,
        skipped = info and info.skipped or nil,
      }
      if not opts.deep then
        cache[key] = { ok = true, info = reachable, at = os.time() }
        finish(true, reachable)
        return
      end

      local models_cancel = Connection._check_models(values, parsed, http, schedule,
        function(models_ok, models_info, models_err)
          if cancelled then return end
          local combined = Util.merge(reachable, models_info or {})
          cache[key] = { ok = models_ok, info = combined, err = models_err,
            at = os.time() }
          finish(models_ok, combined, models_err)
        end)
      if models_cancel and not cancelled then active_cancel = models_cancel end
    end, schedule)
  if not active_cancel then active_cancel = function() end end

  return function()
    if cancelled then return end
    cancelled = true
    if active_cancel then pcall(active_cancel) end
  end
end

--- The full check behind AI settings > Diagnose the connection. Always fresh,
--- and it asks for the model list so a retired id or a refused key is named
--- before the reader starts a task. Calls `on_done(ok, lines, err)`.
function Connection.diagnose(values, on_done, schedule, opts)
  opts = Util.shallow_copy(opts or {})
  opts.deep = true
  opts.force = true
  Connection.check(values, opts, function(ok, info, err)
    local provider = Settings.provider(values)
    local lines = {
      "Provider: " .. Settings.describe(values) .. " (" .. tostring(values.provider) .. ")",
      "Endpoint: " .. (Util.is_empty(Settings.base_url(values))
        and "(none)" or Settings.base_url(values)),
      "Model: " .. (Util.is_empty(Settings.model(values))
        and "(none)" or Settings.model(values)),
    }
    if provider.keyless then
      lines[#lines + 1] = "API key: not needed"
    elseif provider.device_login then
      local auth = values.codex_auth
      lines[#lines + 1] = "Sign-in: "
        .. ((type(auth) == "table" and not Util.is_empty(auth.access or ""))
          and "present" or "missing")
    else
      lines[#lines + 1] = "API key: "
        .. (Util.is_empty(Settings.api_key(values)) and "missing" or "set")
    end
    if provider.requires_account_id then
      local account = Util.trim(tostring(values[provider.requires_account_id] or ""))
      lines[#lines + 1] = "Account ID: " .. (account == "" and "missing" or "set")
    end
    if info then
      if info.host then
        lines[#lines + 1] = "Network: reached " .. info.host .. ":"
          .. tostring(info.port) .. " in " .. tostring(info.elapsed or 0) .. "s"
      end
      if info.status then
        lines[#lines + 1] = "HTTP: " .. tostring(info.status)
          .. " from the model list"
      end
      if info.model_count then
        lines[#lines + 1] = "Models listed: " .. tostring(info.model_count)
      end
      if info.model_listed ~= nil then
        lines[#lines + 1] = "Your model in that list: "
          .. (info.model_listed and "yes" or "no")
      end
      if info.warning then
        lines[#lines + 1] = ""
        lines[#lines + 1] = info.warning
      end
    end
    lines[#lines + 1] = ""
    if ok then
      lines[#lines + 1] = "Result: ready to ask."
    else
      lines[#lines + 1] = "Result: " .. tostring(err)
    end
    on_done(ok, lines, err)
  end, schedule)
end

return Connection
