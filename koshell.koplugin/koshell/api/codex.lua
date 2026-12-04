--[[--
Signing in to ChatGPT (Plus/Pro) with the same device-code flow the official
Codex CLI uses — no API key, no per-token billing.

The flow, three calls to auth.openai.com:

  1. POST /api/accounts/deviceauth/usercode  {client_id}
     -> {device_auth_id, user_code, interval}
  2. The reader shows auth.openai.com/codex/device and the code. The person
     opens that link on any device (a phone is fine) and types the code.
  3. POST /api/accounts/deviceauth/token  {device_auth_id, user_code}
     polled until 200 -> {authorization_code, code_challenge, code_verifier}
     (403/404 means "not approved yet": keep polling.)

The approved code is exchanged at POST /oauth/token for an access + refresh
token pair. The access token authorizes the Responses API on
chatgpt.com/backend-api/codex/responses, with the account id (read from the
token's own JWT claims, no extra request) sent as ChatGPT-Account-Id.

Tokens are stored on the reader (Settings key "codex_auth"), refreshed when
they near expiry, and rotated on refresh — the new refresh token is saved.

This is why a device flow rather than a browser redirect: an e-reader has no
useful browser, but it can display a URL and a code just fine, and the phone
in your pocket does the signing in.
]]

local Http = require("koshell.api.http")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local Codex = {}

Codex.ISSUER = "https://auth.openai.com"
Codex.CLIENT_ID = "app_EMoamEEZ73f0CkXaXp7hrann" -- OpenAI's registration for the Codex CLI
Codex.DEVICE_URL = Codex.ISSUER .. "/codex/device"
Codex.USERCODE_URL = Codex.ISSUER .. "/api/accounts/deviceauth/usercode"
Codex.POLL_URL = Codex.ISSUER .. "/api/accounts/deviceauth/token"
Codex.TOKEN_URL = Codex.ISSUER .. "/oauth/token"
Codex.REDIRECT_URI = Codex.ISSUER .. "/deviceauth/callback"
Codex.ENDPOINT = "https://chatgpt.com/backend-api/codex/responses"
Codex.TIMEOUT_SECONDS = 15 * 60
-- Refresh this early so a turn cannot start with a token that dies mid-request.
Codex.REFRESH_WITHIN_SECONDS = 120

-- Injectable for the tests, same idea as the rest of the plugin.
Codex.http = Http

--- ------------------------------------------------------------- token storage

function Codex.settings()
  local auth = Settings.values().codex_auth
  if type(auth) ~= "table" then return {} end
  return auth
end

function Codex.save(auth)
  Settings.set("codex_auth", auth or {})
  return auth
end

function Codex.signed_in()
  return not Util.is_empty(Codex.settings().access or "")
end

function Codex.sign_out()
  Codex.save({})
  Log.dbg("chatgpt sign-out: tokens dropped")
end

--- ---------------------------------------------------------- token internals

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_REVERSE = {}
for index = 1, #B64_ALPHABET do
  B64_REVERSE[B64_ALPHABET:sub(index, index)] = index - 1
end

--- Base64url decode, standard library only. Returns nil for anything malformed
--- rather than throwing: claims are a nice-to-have, never a reason to fail.
function Codex.base64url_decode(text)
  if type(text) ~= "string" or text == "" then return nil end
  local data = text:gsub("-", "+"):gsub("_", "/"):gsub("%s", "")
  local remainder = #data % 4
  if remainder == 1 then return nil end
  if remainder == 2 then data = data .. "==" elseif remainder == 3 then data = data .. "=" end
  local out, buffer, bits = {}, 0, 0
  for index = 1, #data do
    local char = data:sub(index, index)
    if char == "=" then break end
    local value = B64_REVERSE[char]
    if value == nil then return nil end
    buffer = buffer * 64 + value
    bits = bits + 6
    if bits >= 8 then
      bits = bits - 8
      out[#out + 1] = string.char(math.floor(buffer / 2 ^ bits) % 256)
      buffer = buffer % 2 ^ bits
    end
  end
  return table.concat(out)
end

--- The identity claims OpenAI puts in its own tokens: account id (needed for
--- the ChatGPT-Account-Id header), plan and email for the settings screen.
--- Tokens are "header.payload.signature"; the middle part is the claims.
function Codex.claims_of(token)
  local empty = { account_id = "", plan = "", email = "" }
  local middle = tostring(token or ""):match("^[^%.]+%.([^%.]+)")
  if not middle then return empty end
  local decoded = Codex.base64url_decode(middle)
  if not decoded then return empty end
  local ok, claims = pcall(function() return require("json").decode(decoded) end)
  if not ok or type(claims) ~= "table" then return empty end
  local auth_claim = type(claims["https://api.openai.com/auth"]) == "table"
    and claims["https://api.openai.com/auth"] or {}
  local profile = type(claims["https://api.openai.com/profile"]) == "table"
    and claims["https://api.openai.com/profile"] or {}
  return {
    account_id = claims.chatgpt_account_id or auth_claim.chatgpt_account_id
      or (type(claims.organizations) == "table" and claims.organizations[1]
          and claims.organizations[1].id) or "",
    plan = claims.chatgpt_plan_type or auth_claim.chatgpt_plan_type or "",
    email = profile.email or claims.email or "",
  }
end

local function with_identity(tokens)
  local identity = Codex.claims_of(tokens.id_token or "")
  if identity.account_id == "" then identity = Codex.claims_of(tokens.access_token or "") end
  return {
    access = tokens.access_token or "",
    refresh = tokens.refresh_token or "",
    expires = (tonumber(tokens.expires_in) or 3600) + os.time(),
    account_id = identity.account_id or "",
    plan = identity.plan or "",
    email = identity.email or "",
  }
end

--- ------------------------------------------------------------------ requests

local function decode_body(result)
  -- The real HTTP layer hands back a JSON string; a test double may hand back
  -- the decoded table directly. Both are "the body".
  if type(result.body) == "table" then return result.body end
  local ok, value = pcall(function() return require("json").decode(result.body or "") end)
  if ok and type(value) == "table" then return value end
  return nil
end

local function post_json(url, body, on_done, schedule)
  local encoded = Http.encode(body)
  if not encoded then
    schedule(0, function() on_done(false, nil, "that request could not be encoded") end)
    return function() end
  end
  return Codex.http.requestAsync({
    url = url,
    method = "POST",
    headers = { ["Content-Type"] = "application/json", ["Accept"] = "application/json" },
    body = encoded,
    timeout = 30,
  }, function(ok, result, err)
    if not ok then return on_done(false, nil, err) end
    on_done(true, { status = (result and result.status) or 0, body = decode_body(result) }, nil)
  end, schedule)
end

--- The token endpoint takes form encoding for the code exchange. (The CLI
--- refreshes with JSON; both are accepted, and refresh tries JSON first.)
local function post_form(url, fields, on_done, schedule, use_json)
  local body, headers = nil, { ["Accept"] = "application/json" }
  if use_json then
    body = Http.encode(fields) or "{}"
    headers["Content-Type"] = "application/json"
  else
    local parts = {}
    for key, value in pairs(fields) do
      parts[#parts + 1] = tostring(key) .. "=" .. tostring(value):gsub("([^%w%-%._~])",
        function(c) return string.format("%%%02X", string.byte(c)) end)
    end
    body = table.concat(parts, "&")
    headers["Content-Type"] = "application/x-www-form-urlencoded"
  end
  return Codex.http.requestAsync({
    url = url,
    method = "POST",
    headers = headers,
    body = body,
    timeout = 30,
  }, function(ok, result, err)
    if not ok then return on_done(false, nil, err) end
    on_done(true, { status = (result and result.status) or 0, body = decode_body(result) }, nil)
  end, schedule)
end

local function error_sentence(status, decoded, fallback)
  if type(decoded) == "table" and decoded.error then
    local reported = decoded.error
    if type(reported) == "table" then reported = reported.message end
    if not Util.is_empty(tostring(reported or "")) then
      return "OpenAI said: " .. Util.one_line(tostring(reported), 200)
    end
  end
  return fallback or ("HTTP " .. tostring(status))
end

--- ----------------------------------------------------------------- the flow

--- Step 1: ask for a code. on_done(ok, {url, code, device_auth_id, interval}, err)
function Codex.begin(on_done, schedule)
  schedule = schedule or function(_, fn) fn() end
  return post_json(Codex.USERCODE_URL, { client_id = Codex.CLIENT_ID },
    function(ok, answer, err)
      if not ok then return on_done(false, nil, err) end
      if answer.status ~= 200 or type(answer.body) ~= "table" then
        return on_done(false, nil, error_sentence(answer.status, answer.body,
          "OpenAI did not hand out a sign-in code"))
      end
      local body = answer.body
      if Util.is_empty(body.user_code or "") then
        return on_done(false, nil, "OpenAI's answer carried no code")
      end
      on_done(true, {
        url = Codex.DEVICE_URL,
        code = body.user_code,
        device_auth_id = body.device_auth_id or "",
        interval = math.max(2, tonumber(body.interval) or 5),
      }, nil)
    end, schedule)
end

--- Step 2: one poll. status is "done", "pending" (not approved yet) or "error".
function Codex.poll(state, on_done, schedule)
  schedule = schedule or function(_, fn) fn() end
  return post_json(Codex.POLL_URL, {
    device_auth_id = state.device_auth_id,
    user_code = state.code,
  }, function(ok, answer, err)
    if not ok then return on_done("error", nil, err) end
    if answer.status == 200 and type(answer.body) == "table"
        and not Util.is_empty(answer.body.authorization_code or "") then
      return on_done("done", answer.body, nil)
    end
    -- The CLI treats 403 and 404 as "still waiting for the person".
    if answer.status == 403 or answer.status == 404 then
      return on_done("pending", nil, nil)
    end
    on_done("error", nil, error_sentence(answer.status, answer.body,
      "the sign-in poll failed"))
  end, schedule)
end

--- Step 3: trade the approved code for tokens, and store them.
function Codex.exchange(state, code_response, on_done, schedule)
  schedule = schedule or function(_, fn) fn() end
  return post_form(Codex.TOKEN_URL, {
    grant_type = "authorization_code",
    client_id = Codex.CLIENT_ID,
    code = code_response.authorization_code,
    code_verifier = code_response.code_verifier or "",
    redirect_uri = Codex.REDIRECT_URI,
  }, function(ok, answer, err)
    if not ok then return on_done(false, nil, err) end
    local body = answer.body or {}
    if answer.status ~= 200 or Util.is_empty(body.access_token or "") then
      return on_done(false, nil, error_sentence(answer.status, body,
        "the sign-in code could not be exchanged for tokens"))
    end
    local auth = with_identity(body)
    Codex.save(auth)
    Log.dbg("chatgpt sign-in complete, plan:", tostring(auth.plan))
    on_done(true, auth, nil)
  end, schedule)
end

--- The whole flow, driven for the UI: begin, report the code, poll until the
--- person approves (or 15 minutes pass), exchange. on_status(url, code) fires
--- once, as soon as there is something to show; on_done(ok, auth, err) ends it.
function Codex.login(on_status, on_done, schedule)
  -- The default must yield, never run inline: Http.requestAsync's poll loop
  -- calls schedule to come back later, and a schedule that runs its function
  -- immediately would recurse until the stack is gone (a crash on the device,
  -- where no schedule is passed and UIManager:scheduleIn is the right answer).
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  local state, started_at

  return Codex.begin(function(ok, code_state, err)
    if not ok then return on_done(false, nil, err) end
    state = code_state
    started_at = os.time()
    if on_status then on_status(state.url, state.code) end

    local function tick()
      Codex.poll(state, function(status, code_response, poll_err)
        if status == "done" then
          return Codex.exchange(state, code_response, on_done, schedule)
        end
        if status == "error" then return on_done(false, nil, poll_err) end
        if os.time() - started_at >= Codex.TIMEOUT_SECONDS then
          return on_done(false, nil, "the sign-in code expired before it was used; "
            .. "start again and type the new code within 15 minutes")
        end
        schedule(state.interval, tick)
      end, schedule)
    end
    tick()
  end, schedule)
end

--- A usable access token, refreshing when it is close to expiry. What a chat
--- request asks for before every turn.
function Codex.access(on_done, schedule)
  -- Same rule as login: the default must yield, not run inline (see there).
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  local auth = Codex.settings()
  if Util.is_empty(auth.access or "") then
    schedule(0, function()
      on_done(false, nil, "not signed in with ChatGPT: open AI settings and tap "
        .. "'Sign in with ChatGPT' (device code)")
    end)
    return function() end
  end
  local remaining = (tonumber(auth.expires) or 0) - os.time()
  if remaining > Codex.REFRESH_WITHIN_SECONDS then
    schedule(0, function() on_done(true, auth, nil) end)
    return function() end
  end
  return Codex.refresh(on_done, schedule)
end

function Codex._refresh_request(auth, use_json, on_done, schedule)
  return post_form(Codex.TOKEN_URL, {
    grant_type = "refresh_token",
    client_id = Codex.CLIENT_ID,
    refresh_token = auth.refresh,
  }, function(ok, answer, err)
    on_done(answer ~= nil, answer, err)
  end, schedule, use_json)
end

--- Exchange the refresh token for a fresh access token. OpenAI rotates the
--- refresh token, so the new pair is always saved. JSON first (what the CLI
--- sends), form second (what other tools send): either is accepted, and trying
--- both costs one extra request only when the first is rejected.
function Codex.refresh(on_done, schedule)
  -- Same rule as login: the default must yield, not run inline (see there).
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  local auth = Codex.settings()
  if Util.is_empty(auth.refresh or "") then
    schedule(0, function()
      on_done(false, nil, "the ChatGPT sign-in has expired and there is no refresh "
        .. "token: sign in again from AI settings")
    end)
    return function() end
  end

  local function finish(answer, err, tried_form)
    local body = (answer and answer.body) or {}
    if answer and answer.status == 200 and not Util.is_empty(body.access_token or "") then
      local rotated = with_identity(body)
      if Util.is_empty(rotated.refresh) then rotated.refresh = auth.refresh end
      Codex.save(rotated)
      return on_done(true, rotated, nil)
    end
    -- A rejected refresh usually means the token was already used or revoked:
    -- the only thing left to try is the other encoding, once.
    if not tried_form then
      return Codex._refresh_request(auth, false, function(_, answer2)
        finish(answer2, nil, true)
      end, schedule)
    end
    local message = answer and error_sentence(answer.status, body, nil) or err
    on_done(false, nil, "the ChatGPT sign-in could not be refreshed ("
      .. tostring(message) .. "): sign in again from AI settings")
  end

  return Codex._refresh_request(auth, true, function(_, answer, err)
    finish(answer, err, false)
  end, schedule)
end

return Codex
