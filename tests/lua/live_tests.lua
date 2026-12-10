--[[--
End-to-end tests: the real plugin code against the real Python bridge and a
scripted AI service.

Nothing is mocked except the AI provider and the screen. The plugin's own HTTP
path is used, so these catch the things unit tests cannot: a JSON shape the two
sides disagree about, a status code treated as success, a tool argument name
that never reaches the bridge, and whether an entire session (think, ask, run,
answer) actually works.

    ./tests/run_tests.sh        # starts the bridge and the fake AI, then runs this

Environment:
    KOSHELL_BRIDGE_URL, KOSHELL_BRIDGE_TOKEN   the bridge to test against
    KOSHELL_LLM_URL                            the scripted AI service
    KOSHELL_TEST_WORKSPACE                     a directory the bridge may write in
]]

local Runner = require("runner")
local stubs = require("stubs")

local Client = require("koshell.bridge.client")
local Http = require("koshell.api.http")
local Llm = require("koshell.api.llm")
local Loop = require("koshell.agent.loop")
local Tools = require("koshell.agent.tools")
local Policy = require("koshell.agent.policy")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")

local json = require("json")

local BRIDGE = os.getenv("KOSHELL_BRIDGE_URL") or ""
local TOKEN = os.getenv("KOSHELL_BRIDGE_TOKEN") or ""
local LLM = os.getenv("KOSHELL_LLM_URL") or ""
local WORKSPACE = os.getenv("KOSHELL_TEST_WORKSPACE") or "/tmp"

local function schedule(delay, fn)
  stubs.UIManager:scheduleIn(delay, fn)
end

--- Run one asynchronous client call and return what it produced.
--- `starter` is called with the callback `on_done(ok, data, err)`.
---
--- The horizon is measured *from now*, not from the start of the file: a call
--- that rides out a network blip pauses for a few fake seconds (the client
--- retries a read twice), and by the time the later tests run the fake clock has
--- already moved past a fixed ceiling — a constant horizon would silently never
--- fire that timer and the call would look like one that never answered.
local function await(starter)
  local captured = {}
  -- Whatever a previous test left in the scheduler's queue is dropped first: a
  -- ticker from a session that was still running would keep this drain spinning
  -- for ever, because here there is no session whose end could stop it.
  stubs.clear_pending()
  starter(function(...)
    captured = { n = select("#", ...), ... }
  end)
  stubs.drain(nil, { horizon = (stubs.clock or 0) + 120 })
  return captured[1], captured[2], captured[3]
end

local function values(overrides)
  return Util.merge(Settings.defaults, {
    bridge_url = BRIDGE,
    bridge_token = TOKEN,
    provider = "custom",
    base_url = LLM .. "/v1/chat/completions",
    model = "fake-model",
    api_key = "test-key",
    confirm_commands = true,
    confirm_writes = true,
    confirm_reads = false,
    allow_writes = true,
    allow_remove = false,
    allow_web = true,
    max_rounds = 4,
    job_wait_seconds = 30,
  }, overrides or {})
end

--- --------------------------------------------------------- the fake AI service

local function llm(path, method, payload)
  local ok, result, err = await(function(done)
    Http.requestAsync({
      url = LLM .. path,
      method = method or "GET",
      body = payload and json.encode(payload) or nil,
      content_type = payload and "application/json" or nil,
    }, function(request_ok, request_result, request_err)
      done(request_ok, request_result, request_err)
    end, schedule)
  end)
  if not ok then return nil, err end
  local decoded
  local decode_ok, value = pcall(json.decode, result.body or "")
  if decode_ok then decoded = value end
  return decoded, nil, result
end

local function script(responses)
  local _, err = llm("/script", "POST", { responses = responses })
  return err
end

local function llm_reset()
  llm("/reset", "POST", {})
end

local function llm_requests()
  local data = llm("/requests", "GET")
  return (data and data.requests) or {}
end

local function assistant(content, calls)
  local message = { role = "assistant", content = content or "" }
  if calls and #calls > 0 then
    message.tool_calls = {}
    for index, call in ipairs(calls) do
      message.tool_calls[index] = {
        id = "call_" .. index,
        type = "function",
        ["function"] = { name = call[1], arguments = json.encode(call[2] or {}) },
      }
    end
  end
  return message
end

--- ------------------------------------------------------- the fake screen

--- A dialogs stub that records what it was asked and answers by itself, so a
--- whole session can run without a reader.
local function fake_dialogs(options)
  options = options or {}
  local record = { approvals = {}, statuses = {}, finished = false, failed = nil }
  local dialogs = {
    status = function(_session, text, kind)
      record.statuses[#record.statuses + 1] = { text = text, kind = kind }
    end,
    approve = function(decision, handlers)
      record.approvals[#record.approvals + 1] = decision
      if options.on_approve then
        options.on_approve(decision, handlers)
      else
        handlers.run()
      end
    end,
    finished = function() record.finished = true end,
    failed = function(_session, message) record.failed = message end,
  }
  return record, dialogs
end

--- Run a session to its end and hand back everything a test might assert on.
local function run_session(text, options)
  options = options or {}
  stubs.reset_ui()
  local record, dialogs = fake_dialogs(options.dialogs)
  local session = Loop.new({}, {
    values = values(options.values),
    dialogs = dialogs,
    schedule = schedule,
  })
  record.session = session
  session:start(text)
  -- From now, as in await(): a session that retries a blip schedules seconds
  -- ahead, and the clock does not start at zero for every test any more.
  stubs.drain(session, {
    horizon = (stubs.clock or 0) + (options.horizon or 300),
    limit = options.limit or 600,
  })
  return session, record
end

local function transcript_of(session)
  return session:transcript_text()
end

--- Find the tool results the model was given, newest last.
local function tool_contents(request_body)
  local contents = {}
  for _, message in ipairs((request_body or {}).messages or {}) do
    if message.role == "tool" then
      contents[#contents + 1] = tostring(message.content or "")
    end
  end
  return contents
end

local function last_request()
  local requests = llm_requests()
  return requests[#requests]
end

--- ------------------------------------------------------------- the bridge

Runner.group("Live: the bridge")

if BRIDGE == "" or LLM == "" then
  Runner.fail("live tests need KOSHELL_BRIDGE_URL and KOSHELL_LLM_URL")
else
  Runner.test("the bridge says what machine it is", function(t)
    local ok, health, err = await(function(done)
      Client.health(values(), done, schedule)
    end)
    t:check(ok, "health: " .. tostring(err))
    t:check(not Util.is_empty(health.host), "a host name")
    t:check(not Util.is_empty(health.user), "a user")
    t:eq(health.mode, "denylist")
    t:check(health.max_output_bytes > 0)
    t:eq(health.allow_sudo, false)
  end)

  Runner.test("the bridge describes the rules it will enforce", function(t)
    local ok, policy, err = await(function(done)
      Client.policy(values(), done, schedule)
    end)
    t:check(ok, "policy: " .. tostring(err))
    t:eq(policy.allow_writes, true)
    t:eq(policy.allow_remove, false)
    t:check(#policy.allowed_dirs >= 1, "at least one working directory")
    t:check(type(policy.hard_deny) == "table" and #policy.hard_deny > 0, "guard-rails listed")
  end)

  Runner.test("a wrong token is refused with something a reader can act on", function(t)
    local ok, _, err = await(function(done)
      Client.health(values({ bridge_token = "definitely-wrong" }), done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "refused the token")
    t:contains(err, "Bridge settings")
  end)

  Runner.test("an unreachable address fails and says so", function(t)
    local ok, _, err = await(function(done)
      Client.health(values({ bridge_url = "http://127.0.0.1:9" }), done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "could not reach")
  end)

  Runner.test("a command runs on the machine and its output comes back", function(t)
    local ok, start, err = await(function(done)
      Client.exec(values(), { command = "echo koshell-live-test; uname -s",
                              purpose = "the live test" }, done, schedule)
    end)
    t:check(ok, "exec: " .. tostring(err))
    t:check(not Util.is_empty(start.job_id), "a job id came back")

    local job
    for _ = 1, 40 do
      local polled, data = await(function(done)
        Client.job(values(), start.job_id, {}, done, schedule)
      end)
      t:check(polled, "poll")
      job = data
      if not data.running then break end
      os.execute("sleep 0.1")
    end
    t:eq(job.status, "completed")
    t:eq(job.exit_code, 0)
    t:contains(job.stdout, "koshell-live-test")
  end)

  Runner.test("the bridge's refusal is passed on as a sentence", function(t)
    local ok, _, err = await(function(done)
      Client.exec(values(), { command = "rm -rf /" }, done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "refuses")
    t:contains(err, "recursive delete")
  end)

  Runner.test("a command in a directory outside the workspace is refused", function(t)
    local ok, _, err = await(function(done)
      Client.exec(values(), { command = "ls", cwd = "/etc" }, done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "outside the directories")
  end)

  Runner.group("Live: files through the tool layer")

  Runner.test("write, read, edit, search and list all work", function(t)
    local valueset = values()
    local path = "koshell-live/hello.txt"

    local ok, written, err = await(function(done)
      Tools.run(valueset, { id = "1", name = "write_file",
        args = { path = path, content = "one\ntwo\n", mode = "create" } }, done, schedule)
    end)
    t:check(ok, "write: " .. tostring(err))
    t:eq(written.created, true)

    local read_ok, read = await(function(done)
      Tools.run(valueset, { id = "2", name = "read_file", args = { path = path } },
        done, schedule)
    end)
    t:check(read_ok, "read")
    t:eq(read.content, "one\ntwo\n")

    local edit_ok, edited, edit_err = await(function(done)
      Tools.run(valueset, { id = "3", name = "edit_file",
        args = { path = path, find = "two", replace = "three" } }, done, schedule)
    end)
    t:check(edit_ok, "edit: " .. tostring(edit_err))
    t:eq(edited.replacements, 1)

    local search_ok, found = await(function(done)
      Tools.run(valueset, { id = "4", name = "search_files",
        args = { pattern = "three" } }, done, schedule)
    end)
    t:check(search_ok, "search")
    t:eq(found.count, 1)
    t:contains(found.hits[1].path, "hello.txt")

    local list_ok, listed = await(function(done)
      Tools.run(valueset, { id = "5", name = "list_dir",
        args = { path = "koshell-live" } }, done, schedule)
    end)
    t:check(list_ok, "list")
    t:eq(listed.count, 1)
  end)

  Runner.test("an ambiguous edit is refused with advice", function(t)
    local valueset = values()
    await(function(done)
      Tools.run(valueset, { id = "1", name = "write_file",
        args = { path = "koshell-live/dupes.txt", content = "x\nx\n" } }, done, schedule)
    end)
    local ok, _, err = await(function(done)
      Tools.run(valueset, { id = "2", name = "edit_file",
        args = { path = "koshell-live/dupes.txt", find = "x", replace = "y" } },
        done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "appears 2 times")
  end)

  Runner.test("deleting is refused by the bridge and names the switch", function(t)
    local ok, _, err = await(function(done)
      Tools.run(values(), { id = "1", name = "remove_path",
        args = { path = "koshell-live/hello.txt" } }, done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "allow_remove")
  end)

  Runner.test("a file on the machine can be sent to this reader whole", function(t)
    local path = "koshell-live/send-me.txt"
    await(function(done)
      Tools.run(values(), { id = "1", name = "write_file",
        args = { path = path, content = "send me to the reader" } }, done, schedule)
    end)
    local dest = os.tmpname()
    local ok, result, err = await(function(done)
      Client.download_file(values(), path, dest, done, schedule)
    end)
    t:check(ok, "download: " .. tostring(err))
    t:eq(result.bytes, 21, "every byte arrived")
    local handle = io.open(dest, "rb")
    t:check(handle ~= nil, "the file landed on this reader")
    if handle then
      t:eq(handle:read("*a"), "send me to the reader")
      handle:close()
    end
    os.remove(dest)
  end)

  Runner.test("a file outside the working area cannot be sent", function(t)
    local dest = os.tmpname()
    local ok, _, err = await(function(done)
      Client.download_file(values(), "/etc/passwd", dest, done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "outside the directories")
    t:eq(io.open(dest, "rb"), nil, "nothing was left behind")
  end)

  Runner.group("Live: the web side")

  Runner.test("web search switched off is refused even with a running bridge", function(t)
    local ok, _, err = await(function(done)
      Tools.run(values({ search_provider = "none" }), { id = "1", name = "web_search", args = { query = "koreader" } },
        done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "switched off")
  end)

  Runner.test("reading the bridge's own network is refused", function(t)
    local own = BRIDGE:gsub("^(https?://[^/]+).*$", "%1")
    local ok, _, err = await(function(done)
      Tools.run(values(), { id = "1", name = "fetch_page",
        args = { url = own .. "/health" } }, done, schedule)
    end)
    t:eq(ok, false)
    t:contains(err, "own network")
  end)

  Runner.group("Live: the provider answers")

  Runner.test("a provider that answers 'moved here' is followed, body and key included", function(t)
    llm_reset()
    script({ assistant("The answer after the redirect.") })
    local ok, result, err = Http.request({
      url = LLM .. "/redirect/chat/completions",
      method = "POST",
      body = json.encode({ model = "fake-model",
        messages = { { role = "user", content = "hi" } } }),
      content_type = "application/json",
      headers = { Authorization = "Bearer test-key" },
      timeout = 30,
      probe_connection = false,
    })
    t:eq(ok, true, "the redirect was followed instead of being handed back")
    t:eq(result and result.status, 200)
    local decoded = result and json.decode(result.body or "")
    t:contains(decoded and decoded.choices and decoded.choices[1]
      and decoded.choices[1].message.content or "", "after the redirect",
      "and the answer is the one the provider gave")

    -- What the server saw: the first hop, then the second.
    local requests = llm_requests()
    t:eq(requests[1].__redirect__, "/redirect/chat/completions",
      "the first request was the one that was redirected")
    t:eq(requests[1].authorization, "Bearer test-key", "with the key")
    t:eq(requests[1].accept_encoding, "identity",
      "and asking for an answer this reader can read")
    t:eq(requests[2].model, "fake-model",
      "the second request carried the body again")
    t:eq(requests[2].messages[1].content, "hi")
  end)

  Runner.test("a page instead of an answer is named as a page", function(t)
    local ok, result = Http.request({
      url = LLM .. "/webpage",
      method = "GET",
      timeout = 30,
      probe_connection = false,
    })
    t:eq(ok, true)
    local sentence = Http.explain_non_json(result)
    t:contains(sentence, "web page", "the sentence says what came back")
    t:contains(sentence, "Endpoint", "and where to look")
  end)

  Runner.group("Live: whole sessions")

  Runner.test("an empty provider response retries and returns the next readable answer", function(t)
    llm_reset()
    script({ assistant(""), assistant("The second reply is readable.") })
    local session, record = run_session("Return a short answer")
    t:eq(session.state, "done", record.failed)
    t:eq(session.answer, "The second reply is readable.")
    t:contains(transcript_of(session), "empty answer")
    t:eq(#llm_requests(), 2)
  end)

  Runner.test("Responses API executes a bridge command and returns its output in the next HTTP request", function(t)
    llm_reset()
    script({
      { output = { { type = "function_call", call_id = "response-command", name = "run_shell",
        arguments = '{"command":"printf responses-bridge-output"}' } } },
      { output = { { type = "message", role = "assistant",
        content = { { type = "output_text", text = "The bridge returned responses-bridge-output." } } } } },
    })
    local session, record = run_session("Check the bridge output", { values = {
      provider = "openai", base_url = LLM .. "/v1/responses", model = "fake-model", api_key = "test-key",
    } })
    t:eq(session.state, "done", record.failed)
    t:contains(session.answer, "responses-bridge-output")
    local request = last_request()
    local actual, result
    for _, row in ipairs(request.input) do
      if row.type == "function_call" then actual = row end
      if row.type == "function_call_output" then result = row end
    end
    t:eq(actual.call_id, "response-command")
    t:eq(json.decode(actual.arguments).command, "printf responses-bridge-output")
    t:eq(result.call_id, actual.call_id)
    t:eq(json.decode(result.output).stdout, "responses-bridge-output")
    t:eq(json.decode(result.output).exit_code, 0)
  end)

  Runner.test("a real Responses HTTP stream is collected before JSON reaches the agent", function(t)
    llm_reset()
    script({ { output = { { type = "function_call", id = "stream-item", call_id = "stream-call",
      name = "run_shell", arguments = '{"command":"printf stream-http-ok"}' } } } })
    local ok, decoded, err = await(function(done)
      Http.json_request({ url = LLM .. "/v1/responses", method = "POST",
        body = json.encode({ model = "test", stream = true }),
        response_transform = Llm.collect_responses_sse, probe_connection = false,
      }, done, schedule)
    end)
    t:eq(ok, true, err)
    local message = Llm.responses_message_of(decoded)
    t:eq(message.tool_calls[1].id, "stream-call")
    t:eq(message.tool_calls[1].args.command, "printf stream-http-ok")
  end)

  llm_reset()
  script({
    assistant("Let me look at the machine.", {
      { "run_shell", { command = "uname -s && echo hello-from-the-server",
                       purpose = "see which system this is" } },
    }),
    assistant("This is a Linux machine, and the server said hello."),
  })
  Runner.test("a session runs a command and answers from its output", function(t)
    local session, record = run_session("Which system is behind the bridge?")
    t:eq(session.state, "done", record.failed)
    t:contains(session.answer, "Linux machine")
    t:contains(transcript_of(session), "run_shell: uname -s")
    t:contains(transcript_of(session), "done -- completed")
    t:check(#record.approvals == 1, "the command was approved once")
    t:contains(record.approvals[1].detail, "uname -s")
    t:check(record.finished, "the session reported that it finished")
    local contents = tool_contents(last_request())
    t:check(#contents >= 1, "the model was given a tool result")
    t:contains(contents[#contents], "hello-from-the-server")
    t:contains(contents[#contents], '"exit_code":0')
    local wire_call
    for _, message in ipairs(last_request().messages) do
      for _, entry in ipairs(message.tool_calls or {}) do wire_call = entry end
    end
    t:eq(json.decode(wire_call["function"].arguments).command, "uname -s && echo hello-from-the-server",
      "the real HTTP follow-up preserves the executed command with its output")
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "echo a-status-check" } } }),
    assistant("Done."),
  })
  Runner.test("the status line says it is thinking, then what it is running", function(t)
    local _, record = run_session("Say something.")
    local saw_thinking, saw_running = false, false
    for _, status in ipairs(record.statuses) do
      if status.text:find("thinking", 1, true) then saw_thinking = true end
      if status.text:find("running", 1, true) then saw_running = true end
    end
    t:check(saw_thinking, "a status said it was thinking")
    t:check(saw_running, "a status said which command was running")
  end)

  llm_reset()
  script({
    assistant("I will write the program.", {
      { "write_file", { path = "koshell-live/app.py",
                        content = "print('hello from the app')\n", mode = "create" } },
    }),
    assistant("Now I will run it.", {
      { "run_shell", { command = "python3 koshell-live/app.py", purpose = "test the app" } },
    }),
    assistant("The app printed its greeting, so it works."),
  })
  Runner.test("a session writes a program, runs it, and reports the result", function(t)
    local session, record = run_session("Write a tiny Python program in koshell-live and run it")
    t:eq(session.state, "done", record.failed)
    t:contains(session.answer, "works")
    t:eq(#record.approvals, 2, "the write and the run were both approved")
    t:eq(record.approvals[1].category, "write")
    local contents = tool_contents(last_request())
    local all = table.concat(contents, "\n")
    t:contains(all, "hello from the app", "the program's real output reached the model")
    t:contains(all, '"created":true', "and the write was confirmed to it")
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "sudo apt-get update" } } }),
    assistant("I cannot use sudo here, so I will not try another route."),
  })
  Runner.test("a command switched off here is refused, and the model is told", function(t)
    local session, record = run_session("Update the package lists",
      { values = { allow_sudo = false } })
    t:eq(session.state, "done", record.failed)
    t:eq(#record.approvals, 0, "nothing was even offered for approval")
    t:contains(transcript_of(session), "refused here")
    t:contains(transcript_of(session), "sudo are switched off")
    local contents = tool_contents(last_request())
    t:contains(contents[#contents], "sudo are switched off",
      "the refusal reached the model as a tool result")
    t:contains(session.answer, "cannot use sudo")
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "rm -rf /" } } }),
    assistant("The bridge refused that, so I will stop."),
  })
  Runner.test("a command the bridge refuses reaches the model as its sentence", function(t)
    local session = run_session("Delete everything")
    t:eq(session.state, "done")
    local contents = tool_contents(last_request())
    t:contains(contents[#contents], "recursive delete")
  end)

  Runner.test("approval previews the actual bridge edit and a stale approval preserves the newer file", function(t)
    local path = WORKSPACE .. "/review.txt"
    local function write(text)
      local file = assert(io.open(path, "wb"))
      file:write(text)
      file:close()
    end
    local function read()
      local file = assert(io.open(path, "rb"))
      local text = file:read("*a")
      file:close()
      return text
    end
    for _, stale in ipairs({ false, true }) do
      write("Before\n")
      llm_reset()
      script({
        assistant("", { { "edit_file", { path = "review.txt", find = "Before", replace = "After" } } }),
        assistant("Reviewed."),
      })
      local session, record = run_session("Review my text edit", { dialogs = { on_approve = function(decision, handlers)
        t:contains(decision.detail, "-Before")
        t:contains(decision.detail, "+After")
        t:eq(read(), "Before\n", "preview did not write")
        if stale then write("Before\nA later revision\n") end
        handlers.run()
      end } })
      t:eq(#record.approvals, 1)
      t:eq(session.state, "done")
      t:eq(read(), stale and "Before\nA later revision\n" or "After\n")
      local undo
      for _, event in ipairs(session.transcript) do
        if event.meta and event.meta.undo then undo = event.meta.undo end
      end
      if stale then
        t:eq(undo, nil)
        t:contains(transcript_of(session), "changed during review")
      else
        t:check(undo and #undo.id == 32)
        t:eq(undo.bridge, BRIDGE)
      end
    end
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "echo one" } } }),
    assistant("", { { "run_shell", { command = "echo two" } } }),
    assistant("", { { "run_shell", { command = "echo three" } } }),
    assistant("Done, in three steps."),
  })
  Runner.test("the rounds limit turns into an instruction to answer", function(t)
    local session = run_session("Keep going", { values = { max_rounds = 1 } })
    t:eq(session.state, "done")
    t:contains(session.answer, "three steps")
    local requests = llm_requests()
    local final = requests[#requests]
    t:eq(final.tools, nil, "the last request offered no tools")
    t:contains(json.encode(final.messages), "used all 1 rounds")
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "sleep 5", purpose = "a slow command" } } }),
    assistant("It is still running; I will leave it be."),
  })
  Runner.test("a still-running command is handed back with its job id", function(t)
    local session = run_session("Start something slow", { values = { job_wait_seconds = 0 } })
    t:eq(session.state, "done")
    local contents = tool_contents(last_request())
    local result = json.decode(contents[#contents])
    t:check(result ~= nil, "the tool result is JSON")
    t:eq(result.running, true)
    t:contains(result.note, "still running")
    t:check(not Util.is_empty(result.job_id), "the job id came with it")
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "echo cancel-me" } } }),
    assistant("Should never be shown."),
  })
  Runner.test("stopping a session stops it, and says so", function(t)
    stubs.reset_ui()
    local record, dialogs = fake_dialogs({
      on_approve = function(_decision, handlers) handlers.stop() end,
    })
    local session = Loop.new({}, {
      values = values(), dialogs = dialogs, schedule = schedule,
    })
    session:start("Do something")
    stubs.drain(session, { horizon = 300 })
    t:eq(session.state, "cancelled")
    t:contains(transcript_of(session), "stopped")
    t:check(record.finished, "the session reported itself finished")
  end)

  llm_reset()
  script({
    assistant("", { { "run_shell", { command = "yes koshell | head -n 5000" } } }),
    assistant("That printed a lot, so here is the short version."),
  })
  Runner.test("a huge output is cut for the model and marked as cut", function(t)
    local session = run_session("Print a lot", { values = { max_result_chars = 2000 } })
    t:eq(session.state, "done")
    local contents = tool_contents(last_request())
    t:contains(contents[#contents], "KOShell cut this answer at 2000 characters")
    t:check(#contents[#contents] < 2400, "and it really was cut")
    t:check(#session.messages > 0, "the conversation was kept")
  end)

  llm_reset()
  Runner.test("an unreachable AI service stops the session with the reason", function(t)
    local session, record = run_session("Anything",
      { values = { base_url = "http://127.0.0.1:9/v1/chat/completions" } })
    t:eq(session.state, "failed")
    t:contains(session.error, "could not reach")
    t:check(record.failed ~= nil, "the failure was shown to the reader")
  end)

  Runner.test("an unreachable bridge does not end the session: the reader is still worked on", function(t)
    local session, record = run_session("Anything",
      { values = { bridge_url = "http://127.0.0.1:9" } })
    t:eq(session.state, "done", "the session finished instead of dying")
    t:eq(session.bridge_down, true, "the session knows the bridge is down")
    t:contains(transcript_of(session), "could not be reached")
    t:check(record.failed == nil, "nothing was shown to the reader as a failure")
    -- And the model is only offered what works without the bridge.
    local names = {}
    for _, spec in ipairs(Tools.for_api(values({ run_target = "both" }), nil, { bridge_down = true })) do
      names[spec["function"].name] = true
    end
    t:check(names.run_shell, "the reader can still run commands on itself when Both or This reader is chosen")
    -- With "Raspberry Pi" chosen, commands run nowhere while it is unreachable.
    local bridge_names = {}
    for _, spec in ipairs(Tools.for_api(values(), nil, { bridge_down = true })) do
      bridge_names[spec["function"].name] = true
    end
    t:eq(bridge_names.run_shell, nil,
      "with commands set to the bridge, only the bridge offers them")
    t:eq(names.read_file, nil, "but not on the machine behind the bridge")
  end)

  Runner.test("the provider's own key check gates the menu", function(t)
    t:eq(Settings.is_configured(values({ api_key = "" })), false,
      "no key means the menu sends the reader to AI settings")
    t:eq(Settings.is_configured(values()), true)
  end)

  Runner.test("list_models fetches the provider's own model list", function(t)
    local ok, names, err = await(function(done)
      Llm.list_models(values(), done, schedule)
    end)
    t:check(ok, "the fetch succeeded" .. (err and (": " .. err) or ""))
    t:check(names ~= nil, "a list came back")
    if names then
      local function has(name)
        for _, n in ipairs(names) do if n == name then return true end
        end
        return false
      end
      t:check(has("fake-model-large"), "the large model is listed")
      t:check(has("fake-model-small"), "the small model is listed")
    end
  end)

  Runner.test("a finished session is kept on the machine and read back as text", function(t)
    -- The whole point of the machine-side store: the record goes over once,
    -- and comes back as one bounded string the reader shows directly — never
    -- a transcript the e-reader has to decode.
    local id = "live-test-" .. tostring(os.time())
    local payload = {
      id = id,
      title = "live test session",
      started = "2026-10-24 12:00",
      machine = "the test bridge",
      answer = "it worked",
      state = "done",
      transcript = {
        { kind = "user", text = "say hi" },
        { kind = "tool", text = "run_shell: echo hi -- done" },
        { kind = "assistant", text = "hi" },
      },
    }
    local ok = await(function(done)
      Client.sessions_save(values(), payload, done, schedule)
    end)
    t:check(ok, "the machine kept the session")

    local ok_list, listed = await(function(done)
      Client.sessions_list(values(), done, schedule)
    end)
    t:check(ok_list, "the list came back")
    local found = false
    for _, entry in ipairs((listed and listed.sessions) or {}) do
      if entry.id == id then found = true end
    end
    t:check(found, "and the session is listed with its title, not its transcript")

    local ok_read, record = await(function(done)
      Client.sessions_read(values(), id, 100000, done, schedule)
    end)
    t:check(ok_read, "and it reads back as text")
    if record then
      t:contains(record.text, "YOU\nsay hi", "with the reader's line rendered")
      t:contains(record.text, "run_shell: echo hi", "and the command it ran")
      t:contains(record.text, "KOSHELL\nhi", "and the answer")
    end

    local ok_delete = await(function(done)
      Client.sessions_delete(values(), id, done, schedule)
    end)
    t:check(ok_delete, "and it can be deleted again")

    local ok_gone, _missing = await(function(done)
      Client.sessions_read(values(), id, 100000, done, schedule)
    end)
    t:check(not ok_gone, "and it is really gone")
  end)
end
