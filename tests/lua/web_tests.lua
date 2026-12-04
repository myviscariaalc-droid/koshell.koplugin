-- Web regression tests use recorded HTTP requests, without a public service.
local Runner = require("runner")
local Util = require("koshell.core.util")
local Settings = require("koshell.core.settings")
local Http = require("koshell.api.http")
local Web = require("koshell.device.web")
local Tools = require("koshell.agent.tools")
local Client = require("koshell.bridge.client")
local json = require("json")

local function values(overrides)
  return Util.merge(Settings.defaults, { save_sessions = false, save_sessions_remote = false,
    preflight_connection = false, confirm_commands = false }, overrides or {})
end

local html = [[<html><a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fdocs">Current <b>API</b> &amp; examples</a>
<a class="result__snippet">Use the <b>documented</b> method.</a></html>]]

local function with_http(response, body)
  local original, seen = Http.requestAsync, {}
  Http.requestAsync = function(opts, done)
    seen[#seen + 1] = opts
    local reply = type(response) == "function" and response(opts, #seen) or response
    done(true, { status = reply.status or 200, body = reply.body or html,
      headers = reply.headers or { ["content-type"] = "text/html" }, final_url = reply.final_url or opts.url })
    return function() end
  end
  local ok, err = pcall(body, seen)
  Http.requestAsync = original
  assert(ok, err)
end

local function run(v, name, args, opts)
  local answer
  Tools.run(v, { name = name, args = args or {} }, function(ok, data, err)
    answer = { ok = ok, data = data, err = err }
  end, function(_, fn) fn() end, opts)
  return assert(answer, "the tool did not answer")
end

Runner.group("Web search on the reader and computer")

Runner.test("default reader search needs no bridge, key or shell command", function(t)
  local original = Client.search
  Client.search = function() error("reader search contacted the bridge") end
  local ok, err = pcall(function()
    with_http({}, function(seen)
      local answer = run(values({ run_target = "device", allow_device_commands = false }), "web_search", { query = "Lua API & Pi" })
      t:eq(answer.ok, true)
      t:eq(answer.data.target, "device")
      t:eq(answer.data.provider, "duckduckgo")
      t:eq(answer.data.count, 1)
      t:eq(answer.data.results[1].url, "https://example.com/docs")
      t:eq(answer.data.results[1].title, "Current API & examples")
      t:eq(answer.data.results[1].snippet, "Use the documented method.")
      t:contains(seen[1].url, "q=Lua%20API%20%26%20Pi")
      t:eq(seen[1].max_body_bytes, Web.MAX_BYTES)
      t:eq(seen[1].redirect_same_origin, true)
      t:eq(seen[1].headers.Authorization, nil)
    end)
  end)
  Client.search = original
  assert(ok, err)
end)

Runner.test("web tools remain available in every command destination and when the bridge is down", function(t)
  for _, target in ipairs({ "device", "bridge", "both" }) do
    for _, down in ipairs({ false, true }) do
      local offered = {}
      for _, spec in ipairs(Tools.for_api(values({ run_target = target }), nil, { bridge_down = down })) do
        offered[spec["function"].name] = true
      end
      t:eq(offered.web_search, true, target .. " search")
      t:eq(offered.fetch_page, true, target .. " pages")
      if target == "device" or down then t:eq(offered.read_file, nil, "computer file access remains unavailable") end
    end
  end
end)

Runner.test("Automatic uses the configured computer backend and passes no unrelated key", function(t)
  local original, captured = Client.search, nil
  Client.search = function(v, payload, done)
    captured = payload
    done(true, { provider = "exa", count = 1, results = { { title = "Pi documentation" } } })
  end
  local ok, err = pcall(function()
    local answer = run(values({ run_target = "bridge", search_keys = { tavily = "reader-tavily-key" } }),
      "web_search", { query = "Raspberry Pi" }, { bridge_search = { provider = "exa", has_key = true } })
    t:eq(answer.ok, true)
    t:eq(answer.data.provider, "exa")
    t:eq(captured.query, "Raspberry Pi")
    t:eq(captured.provider, nil, "the stored computer provider is used")
    t:eq(captured.api_key, nil, "the reader's Tavily key is not sent to Exa")
  end)
  Client.search = original
  assert(ok, err)
end)

Runner.test("unavailable or unconfigured computer search uses the reader backend", function(t)
  with_http({}, function(seen)
    for _, options in ipairs({ { bridge_down = true, bridge_search = { provider = "exa", has_key = true } },
      { bridge_search = { provider = "tavily", has_key = false } }, { bridge_search = { provider = "none" } } }) do
      local answer = run(values({ run_target = "bridge" }), "web_search", { query = "install Lua" }, options)
      t:eq(answer.ok, true)
      t:eq(answer.data.target, "device")
    end
    t:eq(#seen, 3)
  end)
end)

Runner.test("each reader backend sends its own key and normalizes results", function(t)
  local fixtures = {
    tavily = { data = { results = { { title = "T", url = "https://example.com/", content = "snippet" } }, answer = "answer" } },
    brave = { data = { web = { results = { { title = "T", url = "https://example.com/", description = "snippet" } } } }, header = "X-Subscription-Token" },
    serper = { data = { organic = { { title = "T", link = "https://example.com/", snippet = "snippet" } }, answerBox = { answer = "answer" } }, header = "X-API-KEY" },
    exa = { data = { results = { { title = "T", url = "https://example.com/", text = "snippet" } } }, header = "x-api-key" },
    firecrawl = { data = { success = true, data = { web = { { title = "T", url = "https://example.com/", description = "snippet" } } } }, header = "Authorization" },
    searxng = { data = { results = { { title = "T", url = "https://example.com/", content = "snippet" } }, answers = { { answer = "answer" } } } },
  }
  for provider, fixture in pairs(fixtures) do
    with_http({ body = json.encode(fixture.data), headers = { ["content-type"] = "application/json" } }, function(seen)
      local answer = run(values({ run_target = "device", search_provider = provider,
        search_keys = { [provider] = "provider-test-key", tavily = provider == "tavily" and "provider-test-key" or "unrelated-test-key" },
        search_searxng_url = "http://pi.local:8888/" }), "web_search", { query = "API", max_results = 500 })
      t:eq(answer.ok, true, provider)
      t:eq(answer.data.count, 1, provider)
      t:eq(answer.data.results[1].url, "https://example.com/", provider)
      t:eq(answer.data.results[1].snippet, "snippet", provider)
      if fixture.header then
        t:eq(seen[1].headers[fixture.header], provider == "firecrawl" and "Bearer provider-test-key" or "provider-test-key", provider)
      end
      if provider == "tavily" then
        t:eq(json.decode(seen[1].body).api_key, "provider-test-key")
        t:eq(json.decode(seen[1].body).max_results, 20)
      elseif provider == "searxng" then
        t:contains(seen[1].url, "http://pi.local:8888/search?q=API&format=json")
      end
      t:eq(seen[1].redirect_same_origin, true)
    end)
  end
end)

Runner.test("legacy Tavily without a key has a visible keyless fallback", function(t)
  with_http({}, function(seen)
    local answer = run(values({ run_target = "device", search_provider = "tavily" }), "web_search", { query = "KOReader" })
    t:eq(answer.ok, true)
    t:eq(answer.data.provider, "duckduckgo")
    t:contains(answer.data.note, "no API key")
    t:eq(#seen, 1)
  end)
end)

Runner.test("disabled web access and invalid or uncredentialed overrides make no request", function(t)
  with_http({}, function(seen)
    for _, overrides in ipairs({ { allow_web = false }, { allow_network_commands = false }, { search_provider = "none" } }) do
      for _, target in ipairs({ "device", "bridge", "both" }) do
        local v = values(Util.merge(overrides, { run_target = target }))
        local offered = {}
        for _, spec in ipairs(Tools.for_api(v, { provider = "brave", has_key = true })) do offered[spec["function"].name] = true end
        t:eq(offered.web_search, nil)
        t:eq(offered.fetch_page, nil)
        for _, tool in ipairs({ "web_search", "fetch_page" }) do
          local answer = run(v, tool, { query = "q", url = "https://example.com" })
          t:eq(answer.ok, false)
          t:contains(answer.err, "switched off")
        end
      end
    end
    for _, args in ipairs({ { query = "" }, { query = "x", provider = "unknown" },
      { query = "x", provider = "exa" }, { query = "x", provider = "searxng" } }) do
      local answer = run(values({ run_target = "device", search_provider = "tavily", search_api_key = "only-tavily-key" }), "web_search", args)
      t:eq(answer.ok, false)
      t:check(answer.err and answer.err ~= "")
      t:not_contains(answer.err, "only-tavily-key")
    end
    t:eq(#seen, 0)
  end)
end)

Runner.test("DuckDuckGo parses lite results and distinguishes empty results from a broken page", function(t)
  local data = Web.parse_duckduckgo([[<a class='result-link' href='https://example.com/lite'>Lite result</a>
    <td class='result-snippet'>Lite snippet</td>]], 8)
  t:eq(data.results[1].snippet, "Lite snippet")
  t:eq(#Web.parse_duckduckgo('<div class="no-results">No results found</div>', 8).results, 0)
  t:eq(#Web.parse_duckduckgo('<a class="result__a" href="https://example.com">Anomaly detection</a>', 8).results, 1,
    "a search about anomalies is not a bot check")
  for _, body in ipairs({ '<form id="challenge-form">Bot check</form>', '<div class="anomaly-modal">Captcha</div>', '<html>Sign in</html>' }) do
    local parsed, err = Web.parse_duckduckgo(body, 8)
    t:eq(parsed, nil)
    t:contains(err, "Web search settings")
  end
end)

Runner.test("an unreadable DuckDuckGo HTML page is retried through its lite endpoint", function(t)
  with_http(function(_, index)
    return { body = index == 1 and '<form id="challenge-form">Bot check</form>'
      or '<a class="result-link" href="https://example.com/lite">Documentation</a><td class="result-snippet">API help</td>' }
  end, function(seen)
    local answer = run(values({ run_target = "device" }), "web_search", { query = "Lua help" })
    t:eq(answer.ok, true)
    t:eq(answer.data.results[1].snippet, "API help")
    t:eq(#seen, 2)
    t:contains(seen[2].url, "https://lite.duckduckgo.com/lite/")
  end)
end)

Runner.test("backend errors, malformed responses and oversized pages answer as failures", function(t)
  for _, response in ipairs({ { status = 401 }, { body = "not JSON" }, { body = '{"error":"bad key"}' },
    { body = '{"web":"wrong shape"}' }, { body = string.rep("x", Web.MAX_BYTES + 1) } }) do
    with_http(response, function()
      local answer = run(values({ run_target = "device", search_provider = "brave", search_keys = { brave = "test-key" } }),
        "web_search", { query = "API" })
      t:eq(answer.ok, false)
      t:check(answer.err ~= nil)
    end)
  end
end)

Runner.test("reader page reading strips scripts and returns bounded text, title and relative links", function(t)
  with_http({ body = [[<html><title>Docs &amp; API</title><script>secret script code</script><style>hidden CSS</style>
    <main><p>Hello <b>reader</b>.</p><a href="../next">Next page</a></main></html>]],
    final_url = "https://example.com/docs/start", headers = { ["content-type"] = "text/html" } }, function(seen)
    local answer = run(values({ run_target = "device" }), "fetch_page", { url = "https://example.com/docs", max_chars = 30 })
    t:eq(answer.ok, true)
    t:eq(answer.data.target, "device")
    t:eq(answer.data.title, "Docs & API")
    t:check(answer.data.chars <= 30)
    t:eq(answer.data.truncated, true)
    t:not_contains(answer.data.text, "secret script")
    t:not_contains(answer.data.text, "hidden CSS")
    t:eq(answer.data.links[1], "https://example.com/next")
    t:eq(answer.data.final_url, "https://example.com/docs/start")
    t:eq(seen[1].validate_url, Web.public_url)
  end)
end)

Runner.test("reader page validation rejects private addresses including resolved hosts", function(t)
  for _, url in ipairs({ "http://127.0.0.1/", "http://10.0.0.2/", "http://192.168.1.1/", "http://[::1]/", "http://[fd00::1]/", "http://localhost/",
    "http://[0:0:0:0:0:0:0:1]/", "http://[::ffff:7f00:1]/" }) do
    local ok, err = Web.public_url(url)
    t:eq(ok, false, url)
    t:contains(err, "private network")
  end
  local original = package.loaded.socket
  package.loaded.socket = { dns = { getaddrinfo = function() return { { addr = "10.0.0.1" } } end } }
  local ok, err = Web.public_url("https://example.com/")
  package.loaded.socket = original
  t:eq(ok, false)
  t:contains(err, "private network")
  package.loaded.socket = { dns = { toip = function() return "10.0.0.1" end } }
  t:eq(Web.public_url("https://example.com/"), false, "older LuaSocket DNS is checked too")
  package.loaded.socket = { dns = { getaddrinfo = function() return { { addr = "93.184.216.34" } } end } }
  t:eq(Web.public_url("https://fc.example.com/"), true, "ordinary hostnames are not IPv6 prefixes")
  package.loaded.socket = original
end)

Runner.test("HTTP preserves web metadata across the device subprocess pipe", function(t)
  local ok, decoded = Http.decode_child_result(Http.encode_child_result({ status = 200,
    body = "page", final_url = "https://example.com/final", headers = { ["Content-Type"] = "text/html" } }))
  t:eq(ok, true)
  t:eq(decoded.final_url, "https://example.com/final")
  t:eq(Http.header_value(decoded.headers, "content-type"), "text/html")
end)

Runner.test("the HTTP receiver stops at the reader web byte cap", function(t)
  local transport = require("socket.http")
  local original, accepted = transport.request, 0
  transport.request = function(opts)
    local chunk = string.rep("x", 8192)
    while accepted <= Web.MAX_BYTES + #chunk do
      local ok = opts.sink(chunk)
      if not ok then return nil, "sink stopped" end
      accepted = accepted + #chunk
    end
    error("the receiver did not stop")
  end
  local ok, _, err = Http.request({ url = "http://example.com/page", probe_connection = false, max_body_bytes = Web.MAX_BYTES })
  transport.request = original
  t:eq(ok, false)
  t:eq(accepted, Web.MAX_BYTES)
  t:contains(err, "larger than")
end)

Runner.test("search credentials cannot follow a redirect to another origin", function(t)
  local original, count = Http.request_once, 0
  Http.request_once = function()
    count = count + 1
    return true, { status = 307, body = "", headers = { location = "https://other.example/search" } }
  end
  local ok, data, err = Http.request({ url = "https://search.example/search", body = '{"api_key":"private-test-key"}',
    headers = { ["x-api-key"] = "private-test-key" }, redirect_same_origin = true })
  Http.request_once = original
  t:eq(ok, false)
  t:eq(count, 1, "the second host receives no request")
  t:contains(err, "different origin")
  t:not_contains(err, "private-test-key")
end)

Runner.test("page redirects are validated before contacting their destination", function(t)
  local original, count = Http.request_once, 0
  Http.request_once = function()
    count = count + 1
    return true, { status = 302, body = "", headers = { location = "https://127.0.0.1/admin" } }
  end
  local ok, _, err = Http.request({ url = "https://example.com/page",
    validate_url = function(url)
      if url:find("127.0.0.1", 1, true) then return false, "private network address" end
      return true
    end })
  Http.request_once = original
  t:eq(ok, false)
  t:eq(count, 1)
  t:contains(err, "private network")
end)

Runner.test("switching search providers preserves and separates their saved keys", function(t)
  local original = Settings.values()
  local ok, err = pcall(function()
    Settings.set("search_provider", "tavily")
    Settings.set("search_keys", {})
    Settings.set("search_api_key", "legacy-tavily-key")
    Settings.set_search_provider("exa")
    t:eq(Settings.search_key(Settings.values()), "", "a Tavily key is not an Exa key")
    Settings.set_search_key(Settings.values(), "new-exa-key")
    t:eq(Settings.search_key(Settings.values()), "new-exa-key")
    Settings.set_search_provider("tavily")
    t:eq(Settings.search_key(Settings.values()), "legacy-tavily-key")
    t:eq(Settings.search_key_for(Settings.values(), "exa"), "new-exa-key")
    t:eq(Settings.values().search_api_key, "")
  end)
  for _, key in ipairs({ "search_provider", "search_keys", "search_api_key" }) do Settings.set(key, original[key]) end
  assert(ok, err)
end)

Runner.test("search settings open and save on a reader with no computer connection", function(t)
  local KOShell = require("main")
  local App = require("koshell.ui.app")
  local original_policy, original_notice = Client.policy, App.notice
  local original = Settings.values()
  Client.policy = function() error("search settings needlessly contacted the computer") end
  App.notice = function() end
  local captured
  local plugin = setmetatable({ show_items_menu = function(_, title, items) captured = { title = title, items = items } end }, { __index = KOShell })
  local ok, err = pcall(function()
    Settings.set("run_target", "device")
    plugin:show_web_search_settings()
    t:eq(captured.title, "Web search")
    plugin:set_search_field({ provider = "duckduckgo", max_results = 4 })
    t:eq(Settings.values().search_provider, "duckduckgo")
    t:eq(Settings.values().search_max_results, 4)
    with_http({}, function(seen)
      plugin:test_web_search()
      t:eq(#seen, 1)
      t:contains(seen[1].url, "q=koreader")
    end)
  end)
  Client.policy, App.notice = original_policy, original_notice
  for _, key in ipairs({ "run_target", "search_provider", "search_max_results" }) do Settings.set(key, original[key]) end
  assert(ok, err)
end)

Runner.test("command sessions can run a command then research its output on either destination", function(t)
  local stubs = require("stubs")
  local Loop = require("koshell.agent.loop")
  local original_search = Client.search
  local ok, err = pcall(function()
    for _, target in ipairs({ "device", "bridge" }) do
      stubs.clear_pending()
      local stage, device_commands, computer_commands, searches = 0, 0, 0, 0
      Client.search = function(v, payload, done)
        searches = searches + 1
        done(true, { provider = "tavily", count = 1, results = { { title = "Documentation", url = "https://example.com" } } })
      end
      local function job_result()
        return { status = "completed", running = false, exit_code = 0,
          stdout = "library version 2", stdout_next = 17, stderr = "", stderr_next = 0 }
      end
      local session = Loop.new({}, {
        values = values({ run_target = target }), schedule = stubs.schedule,
        dialogs = { status = function() end, finished = function() end },
        client = {
          health = function(v, done) done(true, { host = "pi", user = "pi", cwd = "/home/pi" }) end,
          policy = function(v, done) done(true, { search = { provider = "tavily", has_key = true } }) end,
          exec = function(v, args, done) computer_commands = computer_commands + 1 done(true, { job_id = "pi-command" }) end,
          job = function(v, id, offsets, done) done(true, job_result()) end,
        },
        device_exec = {
          start = function(v, args, done) device_commands = device_commands + 1 done(true, "device:command") end,
          poll = function(v, id, offsets, done) done(true, job_result()) end,
        },
        llm = { chat = function(v, messages, specs, done)
          stage = stage + 1
          if stage == 1 then
            done(true, { content = "", tool_calls = { { id = "command", name = "run_shell", args = { command = "library --version" } } } })
          elseif stage == 2 then
            t:contains(json.encode(messages), "library version 2")
            done(true, { content = "", tool_calls = { { id = "research", name = "web_search", args = { query = "library version 2 documentation" } } } })
          else
            t:contains(json.encode(messages), "https://example.com")
            done(true, { content = "Found the documentation.", tool_calls = {} })
          end
          return function() end
        end },
      })
      with_http({}, function(seen)
        session:start("Check the installed library and find its current API")
        stubs.drain(session, { horizon = 60 })
        t:eq(session.state, "done", target)
        t:eq(stage, 3, target)
        t:eq(device_commands, target == "device" and 1 or 0)
        t:eq(computer_commands, target == "bridge" and 1 or 0)
        t:eq(searches, target == "bridge" and 1 or 0)
        t:eq(#seen, target == "device" and 1 or 0)
      end)
    end
  end)
  Client.search = original_search
  assert(ok, err)
end)

Runner.test("stopping or interrupting a session cancels its web request", function(t)
  local Loop = require("koshell.agent.loop")
  for _, action in ipairs({ "cancel", "interrupt" }) do
    local cancelled = false
    local session = Loop.new({}, { values = values({ run_target = "device" }),
      schedule = function() end, tools = { run = function() return function() cancelled = true end end },
      dialogs = { status = function() end, finished = function() end } })
    session.state = "tools"
    session.messages = { { role = "system", content = "sys" }, { role = "user", content = "research" } }
    session:_run_call({ name = "web_search", args = { query = "Lua" } }, { summary = "web_search: Lua" })
    session[action](session, "Stopped the research")
    t:eq(cancelled, true, action)
    t:eq(session.tool_cancel, nil)
  end
end)

return true
