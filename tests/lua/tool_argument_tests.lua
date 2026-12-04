-- Exercise the whole request/call/result cycle, including recovery and Retry.
local Runner = require("runner")
local stubs = require("stubs")
local Loop = require("koshell.agent.loop")
local Llm = require("koshell.api.llm")
local Tools = require("koshell.agent.tools")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Http = require("koshell.api.http")
local Policy = require("koshell.agent.policy")
local json = require("json")

local function conversation(responses)
  stubs.clear_pending()
  local requests, commands = {}, {}
  local values = Util.merge(Settings.defaults, {
    provider = "custom", model = "test", base_url = "http://127.0.0.1:1/v1/chat/completions",
    api_key = "test-key", run_target = "bridge", preflight_connection = false,
    confirm_commands = false, max_rounds = 20, save_sessions = false,
    save_sessions_remote = false,
  })
  local session = Loop.new({}, {
    values = values,
    schedule = function(delay, callback) stubs.UIManager:scheduleIn(delay, callback) end,
    client = {
      health = function(_, done) done(true, { host = "test", user = "test" }) end,
      policy = function(_, done) done(true, {}) end,
      exec = function(_, opts, done)
        commands[#commands + 1] = opts.command
        done(true, { job_id = "job-" .. #commands, status = "running" })
      end,
      job = function(_, id, offsets, done)
        done(true, { stdout = "Storage: 40% used", stderr = "", running = false, exit_code = 0 })
      end,
      kill = function() end,
    },
    llm = { chat = function(settings, messages, tools, done)
      requests[#requests + 1] = Llm.build_body(settings, messages, tools)
      local wire = assert(responses[#requests], "unexpected extra provider request")
      done(true, { content = wire.content or "", tool_calls = Llm.tool_calls_of(wire), raw = {} })
      return function() end
    end },
  })
  session:start("Check storage and explain the result.")
  stubs.drain(session, { horizon = stubs.clock + 120, max_steps = 400 })
  return session, requests, commands
end

local function call(id, args)
  return { id = id, type = "function", ["function"] = { name = "run_shell", arguments = args } }
end

local function valid_history(t, body)
  local pending = {}
  for _, message in ipairs(body.messages) do
    if message.role == "assistant" and message.tool_calls then
      for _, entry in ipairs(message.tool_calls) do pending[entry.id] = true end
    elseif message.role == "tool" then
      t:check(pending[message.tool_call_id], "each result answers a preceding call")
      pending[message.tool_call_id] = nil
    elseif message.role == "user" then
      t:eq(next(pending), nil, "a new user turn follows all tool results")
    end
  end
  t:eq(next(pending), nil, "the recovery request has no open tool calls")
end

Runner.group("Incomplete provider commands: recover without executing a guess")

Runner.test("executed commands and their results survive every later request and a saved chat", function(t)
  local s, requests, commands = conversation({
    { tool_calls = { call("disk", '{"command":"df -h","cwd":"/tmp","purpose":"check storage"}') } },
    { tool_calls = { call("details", '{"command":"printf details","target":"bridge"}') } },
    { content = "Storage is 40% used." },
  })
  t:eq(s.state, "done")
  t:eq(#commands, 2)
  for _, request in ipairs({ requests[2], requests[3], Llm.build_body(s.values, s:snapshot().messages, nil) }) do
    local wire = json.decode(assert(Http.encode(request)))
    local calls, results = {}, {}
    for _, message in ipairs(wire.messages) do
      for _, entry in ipairs(message.tool_calls or {}) do
        calls[entry.id] = json.decode(entry["function"].arguments)
      end
      if message.role == "tool" then results[message.tool_call_id] = json.decode(message.content) end
    end
    t:eq(calls.disk.command, "df -h", "a successful command is never replayed as an empty object")
    t:eq(calls.disk.cwd, "/tmp")
    t:eq(calls.disk.purpose, "check storage")
    t:eq(results.disk.stdout, "Storage: 40% used", "the output stays paired with the command that produced it")
  end
  stubs.clear_pending()
end)

Runner.test("file content, empty replacement text and metadata survive both stored call shapes", function(t)
  local cases = {
    { name = "write_file", args = { path = "notes.txt", content = "first line\nsecond line\n", mode = "create" } },
    { name = "edit_file", args = { path = "notes.txt", find = "second line", replace = "", replace_all = false } },
    { name = "read_file", args = { path = "notes.txt", offset = 8, limit = 16 } },
    { name = "name_chat", args = { title = "Storage on the reader" } },
  }
  local s = Loop.new({}, { schedule = function() end })
  for index, example in ipairs(cases) do
    local calls = Llm.tool_calls_of({ tool_calls = { { id = "roundtrip-" .. index,
      ["function"] = { name = example.name, arguments = json.encode(example.args) } } } })
    for _, stored in ipairs({ s:_assistant_turn({}, calls), Llm.record_message("", "", calls) }) do
      local rows = Llm.wire_tool_calls(stored.tool_calls)
      t:eq(rows[1]["function"].name, example.name)
      local args = json.decode(rows[1]["function"].arguments)
      for key, value in pairs(example.args) do t:eq(args[key], value, example.name .. "." .. key) end
    end
  end
  t:eq(Llm.args_string({}), "{}", "no-argument tools always send a JSON object")
  local raw = '{"path":"notes.txt"}'
  t:eq(Llm.wire_tool_calls({ { id = "legacy", ["function"] = { name = "read_file", arguments = raw } } })[1]["function"].arguments, raw)
end)

Runner.test("compatible provider wrappers decode for shell and file tools without inventing arguments", function(t)
  local cases = {
    { name = "run_shell", raw = '{"parameters":{"cmd":"df -h"},"target":"device"}', field = "command", value = "df -h", target = "device" },
    { name = "run_shell", raw = json.encode('{"command":"printf test"}'), field = "command", value = "printf test" },
    { name = "write_file", raw = { input = { path = "notes.txt", content = "" } }, field = "path", value = "notes.txt" },
    { name = "read_file", raw = { arguments = '{"path":"notes.txt"}' }, field = "path", value = "notes.txt" },
  }
  for _, example in ipairs(cases) do
    local result = Llm.tool_calls_of({ tool_calls = { { id = "wrapped",
      ["function"] = { name = example.name, arguments = example.raw } } } })[1]
    t:eq(result.error, nil)
    t:eq(result.args[example.field], example.value)
    if example.target then t:eq(result.args.target, example.target, "the outer explicit destination is preserved") end
  end
  local missing = Llm.tool_calls_of({ content = "Run df -h now", tool_calls = { call("missing", "{}") } })[1]
  t:eq(missing.args.command, nil, "narration never becomes an executable command")
  for _, raw in ipairs({ "[]", "[1,2]", "null", "17", "true", '"df -h"', "{broken" }) do
    local result = Llm.tool_calls_of({ tool_calls = { call("invalid", raw) } })[1]
    t:check(result.error ~= nil, "non-object arguments are rejected: " .. raw)
  end
  local ok, result = pcall(Llm.tool_calls_of, { tool_calls = { { id = "invalid-function", ["function"] = "run_shell" } } })
  t:eq(ok, true, "a malformed function field cannot crash the reader")
  t:check(ok and result[1].error ~= nil)
end)

Runner.test("incomplete file changes are rejected locally while explicit empty content remains valid", function(t)
  local values = Util.merge(Settings.defaults, { confirm_writes = false })
  for _, example in ipairs({
    { name = "write_file", args = { path = "notes.txt" } },
    { name = "edit_file", args = { path = "notes.txt", find = "keep me" } },
    { name = "read_file", args = {} },
    { name = "check_job", args = {} },
    { name = "web_search", args = { query = 17 } },
  }) do
    local decision = Policy.evaluate(example, values, {})
    t:eq(decision.allowed, false, example.name .. " must not execute with missing or invalid arguments")
    t:contains(decision.reason, example.name)
  end
  t:eq(Policy.evaluate({ name = "write_file", args = { path = "notes.txt", content = "" } }, values, {}).allowed, true)
  t:eq(Policy.evaluate({ name = "edit_file", args = { path = "notes.txt", find = "old", replace = "" } }, values, {}).allowed, true)
  local done
  Tools.run(values, { name = "write_file", args = { path = "notes.txt" } }, function(ok, data, err)
    done = true
    t:eq(ok, false)
    t:contains(err, "content")
  end, function() error("missing arguments must not start an HTTP request") end)
  t:eq(done, true)
end)

Runner.test("successful corrections reset the budget for a later incomplete command", function(t)
  local s, requests, commands = conversation({
    { tool_calls = { call("empty-1", "{}") } },
    { tool_calls = { call("fixed-1", '{"command":"df -h"}') } },
    { tool_calls = { call("empty-2", "{}") } },
    { tool_calls = { call("fixed-2", '{"command":"printf more"}') } },
    { tool_calls = { call("empty-3", "{}") } },
    { tool_calls = { call("fixed-3", '{"command":"printf done"}') } },
    { content = "Storage is 40% used." },
  })
  t:eq(s.state, "done")
  t:eq(#commands, 3)
  t:eq(#requests, 7)
  t:check(requests[6].tools ~= nil, "a later correction still receives the tool schema")
  stubs.clear_pending()
end)

Runner.test("Responses API retains actual commands and outputs in their original order", function(t)
  local body = Llm.build_responses_body({ provider = "openai", model = "test" }, {
    { role = "system", content = "Work only on the selected machine." },
    { role = "user", content = "Check storage" },
    { role = "assistant", content = "Checking now.", tool_calls = { call("disk", '{"command":"df -h"}') } },
    { role = "tool", tool_call_id = "disk", content = '{"stdout":"40% used","exit_code":0}' },
    { role = "user", content = "And explain it" },
  }, Tools.for_api(Settings.defaults))
  t:eq(type(body.input), "table", "a conversation uses the structured Responses protocol")
  if type(body.input) ~= "table" then return end
  t:contains(body.instructions, "Work only on the selected machine.")
  t:eq(body.input[1].role, "user")
  t:eq(body.input[2].role, "assistant")
  t:eq(body.input[3].type, "function_call")
  t:eq(body.input[3].call_id, "disk")
  t:eq(json.decode(body.input[3].arguments).command, "df -h")
  t:eq(body.input[4].type, "function_call_output")
  t:eq(body.input[4].call_id, "disk")
  t:eq(json.decode(body.input[4].output).stdout, "40% used")
  t:eq(body.input[5].content, "And explain it")
  local message = Llm.responses_message_of({ output = {
    { type = "function_call", call_id = "wrapped", name = "run_shell", arguments = '{"cmd":"df -h"}' },
    { type = "message", content = { { type = "output_text", text = "done" } } },
  }, output_text = "done" })
  t:eq(message.tool_calls[1].args.command, "df -h", "both API formats share argument decoding")
  t:eq(message.content, "done", "output_text does not duplicate message text")
end)

Runner.test("Responses streams keep completed function arguments omitted from the terminal event", function(t)
  local function event(value) return "data: " .. json.encode(value) .. "\n\n" end
  local body = event({ type = "response.output_item.done", output_index = 0, item = {
    id = "fc-1", type = "function_call", call_id = "stream-command", name = "run_shell",
    arguments = '{"command":"printf stream-ok"}',
  } }) .. event({ type = "response.output_item.done", output_index = 1, item = {
    id = "msg-1", type = "message", content = { { type = "output_text", text = "done" } },
  } }) .. event({ type = "response.completed", response = { status = "completed", output = {} } })
    .. "data: [DONE]\n\n"
  local encoded = assert(Llm.collect_responses_sse(body))
  local decoded = json.decode(encoded)
  local message = Llm.responses_message_of(decoded)
  t:eq(message.tool_calls[1].id, "stream-command")
  t:eq(message.tool_calls[1].args.command, "printf stream-ok")
  t:eq(message.content, "done")
  local truncated, err = Llm.collect_responses_sse(event({ type = "response.output_item.done", item = {
    type = "function_call", call_id = "partial", name = "run_shell", arguments = '{"command":"printf partial"}',
  } }))
  t:eq(truncated, nil, "a disconnected stream never executes a partially delivered command")
  t:contains(err, "terminal")
  local raw = '{"output_text":"JSON fallback"}'
  t:eq(Llm.collect_responses_sse(raw), raw)
  local failed, failed_err = Llm.collect_responses_sse(event({ type = "error", error = { message = "provider unavailable" } }))
  t:eq(failed, nil)
  t:contains(failed_err, "provider unavailable")
end)

Runner.test("Stop owns the active Responses request after sign-in and after refresh", function(t)
  local Codex = require("koshell.api.codex")
  local saved_access, saved_refresh, saved_request = Codex.access, Codex.refresh, Http.json_request
  local ok, err = pcall(function()
    local accesses, refreshes, requests, cancellations, answers = {}, {}, {}, 0, 0
    Codex.access = function(done)
      accesses[#accesses + 1] = done
      return function() cancellations = cancellations + 1 end
    end
    Codex.refresh = function(done)
      refreshes[#refreshes + 1] = done
      return function() cancellations = cancellations + 1 end
    end
    Http.json_request = function(opts, done)
      requests[#requests + 1] = { opts = opts, done = done }
      return function() cancellations = cancellations + 1 end
    end
    local function start()
      return Llm.chat_responses({ provider = "codex", model = "test" }, {}, nil,
        function() answers = answers + 1 end, function(_, fn) fn() end)
    end
    local stop = start()
    stop()
    accesses[1](true, { access = "test", account_id = "test" })
    t:eq(#requests, 0, "cancelled sign-in cannot begin an AI request")
    stop = start()
    accesses[2](true, { access = "test", account_id = "test" })
    t:eq(#requests, 1)
    t:eq(json.decode(requests[1].opts.body).stream, true, "ChatGPT's backend requires streaming")
    t:eq(json.decode(requests[1].opts.body).store, false)
    t:eq(requests[1].opts.headers.Accept, "text/event-stream")
    stop()
    t:eq(cancellations, 2, "Stop cancels the HTTP request after sign-in has completed")
    requests[1].done(true, { output_text = "obsolete" }, nil, { status = 200 })
    t:eq(answers, 0)
    stop = start()
    accesses[3](true, { access = "expired", account_id = "test" })
    requests[2].done(true, {}, nil, { status = 401 })
    t:eq(#refreshes, 1)
    stop()
    refreshes[1](true, { access = "refreshed", account_id = "test" })
    t:eq(#requests, 2, "a cancelled refresh cannot start another provider request")
    t:eq(cancellations, 3)
    t:eq(answers, 0)
  end)
  Codex.access, Codex.refresh, Http.json_request = saved_access, saved_refresh, saved_request
  if not ok then error(err) end
end)

Runner.test("OVH omits the false option its endpoint rejects and preserves its command schema", function(t)
  local values = Util.merge(Settings.defaults, { provider = "ovh", model = "Qwen3.5-397B-A17B",
    run_target = "device", allow_device_commands = true, parallel_tool_calls = false })
  local tools = Tools.for_api(values)
  local body = Llm.build_body(values, { { role = "user", content = "Check storage" } }, tools)
  t:eq(body.parallel_tool_calls, nil)
  t:eq(body.tool_choice, "auto")
  for _, tool in ipairs(body.tools) do
    if tool["function"].name == "run_shell" then
      t:eq(tool["function"].parameters.properties.command.minLength, 1)
      t:eq(tool["function"].parameters.required[1], "command")
    end
  end
  values.parallel_tool_calls = true
  t:eq(Llm.build_body(values, {}, tools).parallel_tool_calls, true)
  values.provider, values.parallel_tool_calls = "openai", false
  t:eq(Llm.build_body(values, {}, tools).parallel_tool_calls, false)
end)

Runner.test("images survive startup discovery and remain attached to follow-up requests", function(t)
  stubs.clear_pending()
  local requests = {}
  local v = Util.merge(Settings.defaults, { run_target = "bridge", bridge_url = "",
    preflight_connection = false, save_sessions = false, save_sessions_remote = false })
  local s = Loop.new({}, { values = v,
    schedule = function(delay, fn) stubs.UIManager:scheduleIn(delay, fn) end,
    client = { health = function() error("an empty bridge address must not be contacted") end },
    llm = { chat = function(settings, messages, tools, done)
      requests[#requests + 1] = Llm.build_body(settings, messages, tools)
      done(true, { content = "Image described.", tool_calls = {} })
      return function() end
    end },
  })
  s.pending_images = { { url = "data:image/png;base64,aGVsbG8=" } }
  s:start("Describe this", { wait_for_network = true })
  t:eq(s.messages[2].images[1].url, "data:image/png;base64,aGVsbG8=", "startup checkpoint includes the image")
  local snapshot = s:snapshot()
  t:eq(snapshot.messages[2].images[1].url, s.pending_images[1].url)
  stubs.drain(s, { horizon = stubs.clock + 120, max_steps = 400 })
  t:eq(s.state, "done")
  t:eq(requests[1].messages[2].content[2].type, "image_url")
  s.pending_images = { { url = "data:image/png;base64,YWJj" } }
  t:eq(s:follow_up("And this one?"), true)
  stubs.drain(s, { horizon = stubs.clock + 120, max_steps = 400 })
  local latest = requests[2].messages[#requests[2].messages]
  t:eq(latest.content[2].image_url.url, "data:image/png;base64,YWJj")
  local restored = assert(Loop.from_snapshot({}, { values = v, schedule = function() end, client = {},
    llm = { chat = function(_, messages, _, done)
      t:eq(messages[2].images[1].url, "data:image/png;base64,aGVsbG8=")
      done(true, { content = "Restored.", tool_calls = {} })
    end } }, snapshot))
  t:eq(restored:resume(), true)
  t:eq(restored.messages[2].images[1].url, "data:image/png;base64,aGVsbG8=")
  stubs.clear_pending()
end)

Runner.test("completed results survive three empty calls and produce a normal answer", function(t)
  local s, requests, commands = conversation({
    { tool_calls = { call("disk", '{"command":"df -h"}') } },
    { tool_calls = { call("empty-1", '{}') } },
    { tool_calls = { call("empty-2", '{}') } },
    { tool_calls = { call("empty-3", '{}'), call("queued", '{"command":"touch should-not-exist"}') } },
    { content = "Storage is 40% used. There is space available." },
  })
  t:eq(s.state, "done")
  t:contains(s.answer, "40%")
  t:eq(#commands, 1, "only the command actually supplied and approved is run")
  t:eq(commands[1], "df -h")
  t:eq(#requests, 5, "only one answer request follows the refusal limit")
  for _, index in ipairs({ 3, 4 }) do
    t:eq(requests[index].tool_choice["function"].name, "run_shell")
  end
  for index = 1, 4 do t:eq(requests[index].parallel_tool_calls, false) end
  t:eq(requests[5].tools, nil)
  t:eq(requests[5].tool_choice, nil)
  valid_history(t, requests[5])
  local found = false
  for _, message in ipairs(requests[5].messages) do
    if message.role == "tool" and message.content:find("40%%") then found = true end
  end
  t:eq(found, true, "the provider receives the successful command's output")
  stubs.clear_pending()
end)

Runner.test("a model that ignores the recovery request fails once and can be retried", function(t)
  local s, requests, commands = conversation({
    { tool_calls = { call("empty-1", '{}') } },
    { tool_calls = { call("empty-2", '{}') } },
    { tool_calls = { call("empty-3", '{}') } },
    { tool_calls = { call("ignored", '{"command":"touch should-not-exist"}') } },
    { content = "The retry returned a readable answer." },
  })
  t:eq(s.state, "failed")
  t:contains(s.error, "incomplete command")
  t:eq(#commands, 0)
  t:eq(#requests, 4)
  t:eq(s:retry(), true)
  stubs.drain(s, { horizon = stubs.clock + 120, max_steps = 400 })
  t:eq(s.state, "done")
  t:contains(s.answer, "retry")
  t:eq(#requests, 5)
  t:check(requests[5].tools ~= nil, "Retry restores the available tools")
  stubs.clear_pending()
end)

Runner.test("a corrected command runs normally after an empty call", function(t)
  local s, requests, commands = conversation({
    { tool_calls = { call("empty", '{}') } },
    { tool_calls = { call("corrected", '{"command":"df -h"}') } },
    { content = "Storage is 40% used." },
  })
  t:eq(s.state, "done")
  t:eq(#commands, 1)
  t:eq(requests[2].tool_choice["function"].name, "run_shell")
  t:eq(s._tool_argument_recovery, nil)
  t:check(requests[3].tools ~= nil, "corrected arguments retain normal tool use")
  stubs.clear_pending()
end)

Runner.test("the second argument correction can succeed and the AI can name its chat", function(t)
  local s, requests, commands = conversation({
    { tool_calls = { call("empty-1", '{}') } },
    { tool_calls = { call("empty-2", '{}') } },
    { tool_calls = { call("corrected", '{"command":"df -h"}') } },
    { tool_calls = { { id = "title", ["function"] = { name = "name_chat", arguments = '{"title":"Storage on the Raspberry Pi"}' } } } },
    { content = "Storage is 40% used." },
  })
  t:eq(s.state, "done")
  t:eq(#commands, 1)
  t:eq(commands[1], "df -h")
  t:eq(s.title, "Storage on the Raspberry Pi")
  t:eq(s:snapshot().title, s.title)
  valid_history(t, requests[5])
  stubs.clear_pending()
end)
