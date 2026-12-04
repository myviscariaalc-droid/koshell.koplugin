-- Web lookups run through KOReader's asynchronous HTTP helper, so a reader
-- task needs neither a Pi nor a blocking shell command for internet research.
local Http = require("koshell.api.http")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local json = require("json")
local Web = { MAX_BYTES = 512 * 1024, MAX_CHARS = 24000 }

local function bounded(value, default, maximum)
  local number = tonumber(value)
  if not number or number ~= number then number = default end
  return math.max(1, math.min(maximum, math.floor(number)))
end

local function entities(text)
  local ok, util = pcall(require, "util")
  if ok and type(util.htmlEntitiesToUtf8) == "function" then
    text = util.htmlEntitiesToUtf8(text)
  end
  local replacements = { amp = "&", quot = '"', apos = "'", lt = "<", gt = ">", nbsp = " " }
  return (text:gsub("&(#?[%w]+);", function(name)
    if replacements[name] then return replacements[name] end
    local number = name:match("^#(%d+)$") or name:match("^#x(%x+)$")
    if number then
      number = tonumber(number, name:sub(1, 2) == "#x" and 16 or 10)
      if number and number > 0 and number < 128 then return string.char(number) end
    end
    return "&" .. name .. ";"
  end))
end

local function clean(text, limit)
  text = tostring(text or ""):gsub("<[^>]*>", " ")
  text = Util.trim(entities(text):gsub("%s+", " "))
  return limit and text:sub(1, limit) or text
end

local function attribute(attrs, name)
  local pattern = "%f[%w]" .. name .. "%s*=%s*"
  return entities(attrs:match(pattern .. '"([^"]*)"')
    or attrs:match(pattern .. "'([^']*)'")
    or attrs:match(pattern .. "([^%s>]+)") or "")
end

local function result(title, url, snippet)
  return { title = clean(title, 300), url = Util.trim(tostring(url or "")), snippet = clean(snippet, 600) }
end

function Web.parse_duckduckgo(html, limit)
  local lower = html:lower()
  if lower:find("anomaly.js", 1, true) or lower:find("anomaly-modal", 1, true)
      or lower:find("anomaly-form", 1, true) or lower:find("challenge%-form")
      or lower:find("bots use duckduckgo", 1, true) then
    return nil, "DuckDuckGo asked for a bot check. Try again or choose another backend in Web search settings."
  end
  local results, current = {}, nil
  for attrs, body in html:gmatch("<[aA]%s+([^>]-)>(.-)</[aA]%s*>") do
    local class = attribute(attrs, "class")
    if class:find("result__a", 1, true) or class:find("result-link", 1, true) then
      if #results >= limit then break end
      local url = attribute(attrs, "href")
      if url:sub(1, 2) == "//" then url = "https:" .. url end
      local redirect = url:match("[?&]uddg=([^&]+)")
      if redirect then url = redirect:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end) end
      if url:match("^https?://") then
        current = result(body, url, "")
        results[#results + 1] = current
      end
    elseif current and class:find("result__snippet", 1, true) then
      current.snippet = clean(body, 600)
    end
  end
  -- DuckDuckGo's lite page uses table cells for snippets.
  if #results > 0 and results[1].snippet == "" then
    local index = 1
    for attrs, body in html:gmatch("<[tT][dD]%s+([^>]-)>(.-)</[tT][dD]%s*>") do
      if attribute(attrs, "class"):find("result-snippet", 1, true) and results[index] then
        results[index].snippet = clean(body, 600)
        index = index + 1
      end
    end
  end
  if #results == 0 and not lower:find("no%-results") and not lower:find("no results found", 1, true) then
    return nil, "DuckDuckGo returned a page with no readable search results. Choose another backend in Web search settings."
  end
  return { results = results, answer = "" }
end

local function request(opts, on_done, schedule)
  opts.timeout = 30
  opts.max_body_bytes = Web.MAX_BYTES
  opts.insecure = true -- Match KOReader's HTTPS settings on readers without a CA store.
  return Http.requestAsync(opts, function(ok, response, err)
    if not ok then return on_done(false, nil, err) end
    local status = tonumber(response and response.status) or 0
    if status < 200 or status >= 300 then
      return on_done(false, nil, "the web service answered HTTP " .. tostring(status)
        .. ((status == 401 or status == 403) and "; check its API key in Web search settings" or ""))
    end
    if #(response.body or "") > Web.MAX_BYTES then
      return on_done(false, nil, "the web service returned too much data for this reader")
    end
    on_done(true, response, nil)
  end, schedule)
end

local function parse_json(provider, body, limit)
  local ok, data = pcall(json.decode, body)
  if not ok or type(data) ~= "table" then return nil, "the search backend did not answer with JSON" end
  if data.error or data.success == false then
    return nil, "the search backend refused the request; check its key and quota in Web search settings"
  end
  local items, answer = data.results, data.answer or ""
  if provider == "brave" then
    if data.web ~= nil and type(data.web) ~= "table" then return nil, "the search backend returned an unexpected results format" end
    items = (data.web or {}).results
  elseif provider == "serper" then
    items = data.organic
    local box = data.answerBox or {}
    answer = box.answer or box.snippet or (data.knowledgeGraph or {}).description or ""
  elseif provider == "firecrawl" then
    items = data.data
    if type(items) == "table" and items.web then items = items.web end
  elseif provider == "searxng" then
    local answers = {}
    for _, item in ipairs(type(data.answers) == "table" and data.answers or {}) do
      answers[#answers + 1] = clean(type(item) == "table" and item.answer or item, 800)
    end
    answer = table.concat(answers, " ")
  end
  if items ~= nil and type(items) ~= "table" then return nil, "the search backend returned an unexpected results format" end
  local results = {}
  for _, item in ipairs(items or {}) do
    if #results >= limit then break end
    if type(item) == "table" then
      results[#results + 1] = result(item.title, item.url or item.link,
        item.content or item.snippet or item.description or item.text or item.markdown)
    end
  end
  return { results = results, answer = clean(answer, 1200) }
end

function Web.search(values, args, on_done, schedule)
  args = args or {}
  if not Settings.web_enabled(values) then
    on_done(false, nil, "web access is switched off in this reader's Web search or Permissions settings")
    return function() end
  end
  if type(args.query) ~= "string" or Util.trim(args.query) == "" then
    on_done(false, nil, "no search query was given")
    return function() end
  end
  local search, error_message = Settings.local_search(values, args.provider)
  if not search then on_done(false, nil, error_message) return function() end end
  local provider, key = search.provider, search.api_key
  local query = Util.trim(args.query):sub(1, 2000)
  local limit = bounded(args.max_results, search.max_results, 20)
  local opts = { headers = { Accept = "application/json" }, redirect_same_origin = true }
  local payload
  local urls = values.search_urls or {}
  if provider == "duckduckgo" then
    opts.url = (urls.duckduckgo or "https://html.duckduckgo.com/html/") .. "?q=" .. Util.url_encode(query)
    opts.headers.Accept = "text/html"
  elseif provider == "searxng" then
    opts.url = search.searxng_url:gsub("/+$", "") .. "/search?q=" .. Util.url_encode(query) .. "&format=json"
  elseif provider == "tavily" then
    opts.url = urls.tavily or "https://api.tavily.com/search"
    payload = { api_key = key, query = query, max_results = limit, include_answer = true, search_depth = "basic" }
  elseif provider == "brave" then
    opts.url = (urls.brave or "https://api.search.brave.com/res/v1/web/search") .. "?q=" .. Util.url_encode(query) .. "&count=" .. limit
    opts.headers["X-Subscription-Token"] = key
  elseif provider == "serper" then
    opts.url = urls.serper or "https://google.serper.dev/search"
    opts.headers["X-API-KEY"] = key
    payload = { q = query, num = limit }
  elseif provider == "exa" then
    opts.url = urls.exa or "https://api.exa.ai/search"
    opts.headers["x-api-key"] = key
    payload = { query = query, numResults = limit, contents = { text = { maxCharacters = 1200 } } }
  elseif provider == "firecrawl" then
    opts.url = urls.firecrawl or "https://api.firecrawl.dev/v2/search"
    opts.headers.Authorization = "Bearer " .. key
    payload = { query = query, limit = limit }
  end
  if payload then opts.method, opts.body, opts.content_type = "POST", json.encode(payload), "application/json" end
  local started, stopped, finished, cancel_current = os.time(), false, false, nil
  local function finish(ok, data, err)
    if stopped or finished then return end
    finished, cancel_current = true, nil
    on_done(ok, data, err)
  end
  local send
  send = function(lite)
    local current = Util.shallow_copy(opts)
    if lite then
      current.url = (urls.duckduckgo_lite or "https://lite.duckduckgo.com/lite/") .. "?q=" .. Util.url_encode(query)
    end
    local completed = false
    local cancel = request(current, function(ok, response, err)
      completed = true
      if stopped or finished then return end
      local data, parse_err
      if ok then
        if provider == "duckduckgo" then data, parse_err = Web.parse_duckduckgo(response.body or "", limit)
        else
          local parsed
          parsed, data, parse_err = pcall(parse_json, provider, response.body or "", limit)
          if not parsed then data, parse_err = nil, "the search backend returned an unexpected results format" end
        end
      end
      if not data then
        if provider == "duckduckgo" and not lite and (not urls.duckduckgo or urls.duckduckgo_lite) then return send(true) end
        return finish(false, nil, parse_err or err)
      end
      data.provider, data.query, data.count = provider, query, #data.results
      data.took_ms, data.target = (os.time() - started) * 1000, "device"
      data.note = search.note
      if data.count == 0 and data.answer == "" then data.note = "The search returned no results; try different words." end
      finish(true, data, nil)
    end, schedule)
    if not completed then cancel_current = cancel end
  end
  send(false)
  return function()
    stopped = true
    if cancel_current then cancel_current() cancel_current = nil end
  end
end

local function private_ip(host)
  host = host:lower()
  if host == "localhost" or host == "localhost.localdomain" or host:match("%.local$")
      then return true end
  if host:find(":", 1, true) then
    -- Only global unicast IPv6 is public. This also refuses loopback,
    -- mapped IPv4 and translation addresses in every textual spelling.
    local first_hex = host:match("^(%x+):")
    local first = first_hex and tonumber(first_hex, 16)
    return not first or first < 0x2000 or first >= 0x4000 or host:match("^2001:db8:") ~= nil
  end
  local a, b, c = host:match("^(%d+)%.(%d+)%.(%d+)%.%d+$")
  a, b, c = tonumber(a), tonumber(b), tonumber(c)
  return a and (a == 0 or a == 10 or a == 127 or a >= 224
    or a == 169 and b == 254 or a == 172 and b >= 16 and b <= 31
    or a == 192 and (b == 168 or b == 0) or a == 100 and b >= 64 and b <= 127
    or a == 198 and (b == 18 or b == 19 or b == 51 and c == 100)
    or a == 203 and b == 0 and c == 113) or false
end

function Web.public_url(url)
  local parsed, err = Http.parse_url(url)
  if not parsed then return false, err end
  if parsed.host:find("@", 1, true) or private_ip(parsed.host) then
    return false, "reading a private network address is switched off on this reader"
  end
  local ok, socket = pcall(require, "socket")
  if ok and socket.dns then
    local addresses = {}
    if type(socket.dns.getaddrinfo) == "function" then
      addresses = socket.dns.getaddrinfo(parsed.host) or {}
    elseif type(socket.dns.toip) == "function" then
      local ip, info = socket.dns.toip(parsed.host)
      if ip then addresses[1] = { addr = ip } end
      for _, other in ipairs(type(info) == "table" and info.ip or {}) do addresses[#addresses + 1] = { addr = other } end
    end
    for _, address in ipairs(addresses or {}) do
      if private_ip(address.addr or "") then return false, "reading a private network address is switched off on this reader" end
    end
  end
  return true
end

function Web.fetch(values, args, on_done, schedule)
  args = args or {}
  if not Settings.web_enabled(values) then
    on_done(false, nil, "web access is switched off in this reader's Web search or Permissions settings")
    return function() end
  end
  if type(args.url) ~= "string" or Util.trim(args.url) == "" then
    on_done(false, nil, "no URL was given")
    return function() end
  end
  local url = Util.trim(args.url)
  local limit = bounded(args.max_chars, 16000, Web.MAX_CHARS)
  return request({ url = url, validate_url = Web.public_url }, function(ok, response, err)
    if not ok then return on_done(false, nil, err) end
    local body = response.body or ""
    local content_type = Http.header_value(response.headers, "content-type") or ""
    local is_html = content_type:find("html", 1, true) or body:match("^%s*<")
    local text, title, links = body, "", {}
    if is_html then
      title = clean(body:match("<[tT][iI][tT][lL][eE][^>]*>(.-)</[tT][iI][tT][lL][eE]>"), 300)
      for _, tag in ipairs({ "script", "style", "noscript", "template", "svg", "iframe" }) do
        local case_tag = tag:gsub("%a", function(char) return "[" .. char .. char:upper() .. "]" end)
        body = body:gsub("<" .. case_tag .. "[^>]*>.-</" .. case_tag .. "%s*>", " ")
      end
      for attrs in body:gmatch("<[aA]%s+([^>]-)>") do
        if #links >= 25 then break end
        local href = attribute(attrs, "href")
        local absolute = Http.resolve_redirect(response.final_url or url, href)
        if href ~= "" and absolute then links[#links + 1] = absolute end
      end
      body = body:gsub("<!%-%-.-%-%->", " "):gsub("<[^>]*>", "\n")
      local lines = {}
      for line in entities(body):gmatch("[^\r\n]+") do
        line = Util.trim(line:gsub("%s+", " "))
        if line ~= "" then lines[#lines + 1] = line end
      end
      text = table.concat(lines, "\n")
    end
    local cut = #text > limit
    text = text:sub(1, limit)
    on_done(true, { url = url, final_url = response.final_url or url, status = response.status,
      title = title, text = text, chars = #text, links = links, truncated = cut,
      content_type = content_type, format = is_html and "text extracted from HTML" or content_type,
      bytes = #(response.body or ""), target = "device" }, nil)
  end, schedule)
end

return Web
