local Runner = require("runner")
local Loop = require("koshell.agent.loop")
local Settings = require("koshell.core.settings")
local Sessions = require("koshell.core.sessions")
local Tools = require("koshell.agent.tools")
local Util = require("koshell.core.util")

local function answer(text)
  return { content = text, tool_calls = {}, raw = {} }
end

local function work(overrides, plugin)
  overrides = overrides or {}
  local replies, timers = {}, {}
  local values = Util.merge(Settings.defaults, {
    provider = "openai", model = "test-model", api_key = "test-key",
    run_target = "device", allow_device_commands = true,
    preflight_connection = false, save_sessions = false, save_sessions_remote = false,
  })
  values = Util.merge(values, overrides.values or {})
  local options = Util.merge({
    values = values,
    schedule = function(delay, callback) timers[#timers + 1] = { delay = delay, fn = callback } end,
    llm = { chat = function(_values, _messages, _tools, done)
      replies[#replies + 1] = done
      return nil -- Pending requests must be tracked even without a cancel handle.
    end },
  }, overrides)
  options.values = values
  local session = Loop.new(plugin or {}, options)
  session.prompt, session.state = "The original question", "thinking"
  session.messages = { { role = "system", content = "test system" },
    { role = "user", content = session.prompt, ko_original = true } }
  session.transcript = { { kind = "user", text = session.prompt } }
  return session, replies, timers
end

Runner.group("Session lifecycle: first send, Stop, retries and stale callbacks")

Runner.test("a pending model request stays single and an old response cannot claim a retried chat", function(t)
  local s, replies = work()
  s:_think()
  s:_think()
  t:eq(#replies, 1)
  t:eq(s.request_pending, true)
  s.queue, s.steering = { { id = "queued" } }, { "old steering" }
  s:cancel()
  t:eq(#s.queue, 0)
  t:eq(#s.steering, 0)
  t:eq(s.request_pending, false)
  t:eq(s:retry(), true)
  t:eq(#replies, 2)
  local count = #s.messages
  replies[1](true, answer("obsolete answer"))
  t:eq(#s.messages, count)
  t:eq(s.request_pending, true, "the old callback cannot clear the new request")
  replies[2](true, answer("current answer"))
  replies[2](true, answer("duplicate answer"))
  t:eq(s.state, "done")
  t:eq(s.answer, "current answer")
  t:eq(s.usage.turns, 1)
  t:eq(s.request_pending, false)
end)

Runner.test("a follow-up sent while the first answer is in flight gets its own answer", function(t)
  local s, replies, timers = work()
  s:_think()
  t:eq(s:follow_up("And the second question?"), true)
  t:eq(#replies, 1, "steering cannot start a concurrent request")
  replies[1](true, answer("The first answer"))
  t:eq(s.state, "thinking")
  t:contains(s:transcript_text(), "The first answer")
  for _, timer in ipairs(timers) do if timer.delay == 0 then timer.fn() end end
  t:eq(#replies, 2)
  t:eq(s.messages[#s.messages].content, "And the second question?")
  replies[2](true, answer("The second answer"))
  t:eq(s.state, "done")
  t:eq(s.answer, "The second answer")
end)

Runner.test("synchronous completion cannot overwrite the next model request's cancel handle", function(t)
  local first_cancelled, second_cancelled, chats = 0, 0, 0
  local tools = Util.shallow_copy(Tools)
  tools.run = function(_values, _call, done) done(true, { path = "x", content = "read" }) end
  local s = work({ tools = tools, llm = { chat = function(_values, _messages, _tools, done)
    chats = chats + 1
    if chats == 1 then
      done(true, { content = "", raw = {}, tool_calls = {
        { id = "c1", name = "read_file", args = { path = "x" } },
      } })
      return function() first_cancelled = first_cancelled + 1 end
    end
    return function() second_cancelled = second_cancelled + 1 end
  end } })
  s:_think()
  t:eq(chats, 2)
  t:eq(s.request_pending, true)
  s:cancel()
  t:eq(first_cancelled, 0, "the completed request needs no cancellation")
  t:eq(second_cancelled, 1, "Stop owns the still-pending request")
end)

Runner.test("preflight completion cannot retain a spent cancellation handle", function(t)
  local spent, checks = 0, 0
  local s, replies = work({ values = { preflight_connection = true }, connection = {
    check = function(_values, _options, done)
      checks = checks + 1
      done(true, {})
      done(true, {})
      return function() spent = spent + 1 end
    end,
  } })
  s:_think()
  t:eq(checks, 1)
  t:eq(#replies, 1)
  t:eq(s.preflight_pending, false)
  t:eq(s.preflight_cancel, nil)
  s:cancel()
  t:eq(spent, 0)
end)

for _, target in ipairs({ "device", "bridge" }) do
  Runner.test("Stop kills a late " .. target .. " command start after the chat is continued", function(t)
    local started, killed, polls, cleanup = nil, {}, 0, 0
    local transport = {
      start = function(_values, _spec, done) started = done end,
      exec = function(_values, _spec, done) started = done end,
      kill = function(_values, id, done, schedule)
        t:check(type(schedule) == "function", "cleanup keeps the raw transport scheduler")
        killed[#killed + 1] = id
        schedule(0, function() cleanup = cleanup + 1 done(true) end)
      end,
      poll = function() polls = polls + 1 end,
      job = function() polls = polls + 1 end,
    }
    local s, replies, timers = work({ values = { run_target = target },
      device_exec = transport, client = transport })
    local call = { id = "c1", name = "run_shell", args = { command = "sleep 10", target = target } }
    s.messages[#s.messages + 1] = { role = "assistant", tool_calls = { { id = "c1" } } }
    s:_run_call(call, { summary = "sleep", run_target = target })
    t:eq(s.state, "starting")
    s:cancel()
    t:eq(s:follow_up("A different question in this chat"), true)
    t:eq(#replies, 1)
    started(true, { job_id = "late-job" })
    started(true, { job_id = "late-job" })
    t:eq(#killed, 1)
    t:eq(killed[1], "late-job")
    t:eq(polls, 0)
    t:eq(s.job, nil)
    t:eq(s.state, "thinking")
    for _, timer in ipairs(timers) do if timer.delay == 0 then timer.fn() end end
    t:eq(cleanup, 1, "late-job cleanup runs after agent work has been retired")
  end)
end

Runner.test("old job polls cannot answer or clear a newer request after Stop", function(t)
  local polled, killed = nil, 0
  local s, replies = work({ device_exec = {
    poll = function(_values, _id, _offsets, done) polled = done end,
    kill = function(_values, _id, done) killed = killed + 1 done(true) end,
  } })
  s.job = { id = "old-job", device = true, started = os.time(),
    call = { id = "c1", name = "run_shell", args = { command = "sleep 10" } },
    stdout = {}, stderr = {}, stdout_offset = 0, stderr_offset = 0 }
  s.state = "poll"
  s:_poll()
  s:cancel()
  s:follow_up("Fresh instruction")
  local count = #s.messages
  polled(true, { running = false, stdout = "old output" })
  t:eq(killed, 1)
  t:eq(s.job, nil)
  t:eq(#s.messages, count)
  t:eq(#replies, 1)
  t:eq(s.request_pending, true)
end)

Runner.test("Stop retains commands handed back as still running after the polling budget", function(t)
  local killed = 0
  local s, replies = work({ values = { job_wait_seconds = 0 }, device_exec = {
    start = function(_values, _spec, done) done(true, "device:123-456") end,
    poll = function(_values, _id, _offsets, done)
      done(true, { running = true, status = "running", stdout = "still working" })
    end,
    kill = function(_values, id, done)
      t:eq(id, "device:123-456")
      killed = killed + 1
      done(true)
    end,
  } })
  local call = { id = "c1", name = "run_shell", args = { command = "sleep 30" } }
  s.messages[#s.messages + 1] = { role = "assistant", tool_calls = {
    { id = "c1", name = "run_shell" },
  } }
  s:_run_call(call, { run_target = "device", summary = "sleep" })
  t:eq(s.job, nil, "the AI received its still-running result")
  t:eq(#replies, 1)
  t:check(next(s.active_jobs) ~= nil, "Stop still owns the running command")
  s:cancel()
  t:eq(killed, 1)
  t:eq(next(s.active_jobs), nil)
end)

Runner.test("old delayed agent work stays retired when a stopped chat is revived", function(t)
  local s, replies, timers = work()
  local advances = 0
  s:_schedule_work(0, function() advances = advances + 1 end)
  s:schedule_next_think_online(2)
  s:cancel()
  s:follow_up("Continue with this")
  local old_count = #timers
  for index = 1, old_count do timers[index].fn() end
  t:eq(advances, 0)
  t:eq(#replies, 1)
end)

Runner.test("stale approval buttons cannot act on a continued chat", function(t)
  local handlers, runs = nil, 0
  local s = work({ dialogs = { approve = function(_decision, given) handlers = given end },
    policy = { evaluate = function() return { allowed = true, needs_confirmation = true, summary = "write" } end } })
  s._run_call = function() runs = runs + 1 end
  s.queue = { { id = "c1", name = "write_file", args = { path = "x", content = "data" } } }
  s:_next_tool()
  s:cancel()
  s:follow_up("New instruction")
  local count = #s.transcript
  handlers.run()
  handlers.always()
  handlers.skip()
  handlers.stop()
  t:eq(runs, 0)
  t:eq(#s.transcript, count)
  t:eq(next(s.remembered), nil)
  t:eq(s.cancelled, false)
end)

Runner.test("a surviving approval card accepts only one tap", function(t)
  local handlers, runs = nil, 0
  local s = work({ dialogs = { approve = function(_decision, given) handlers = given end },
    policy = { evaluate = function() return { allowed = true, needs_confirmation = true, summary = "write" } end } })
  s._run_call = function() runs = runs + 1 end
  s.queue = { { id = "c1", name = "write_file", args = { path = "x" } } }
  s:_next_tool()
  handlers.run()
  handlers.run()
  handlers.stop()
  t:eq(runs, 1)
  t:eq(s.cancelled, false)
end)

Runner.test("late typed question answers and close callbacks cannot change the next attempt", function(t)
  local handlers
  local s = work({ dialogs = { ask_choice = function(_question, given) handlers = given end } })
  s:ask_the_reader({ id = "q1", name = "ask_reader", args = { question = "Which folder?" } })
  s:cancel()
  s:follow_up("Continue elsewhere")
  local count = #s.transcript
  handlers.typed("the old answer")
  handlers.closed()
  handlers.stop()
  t:eq(#s.transcript, count)
  t:eq(s.state, "thinking")
  t:eq(s.cancelled, false)
end)

Runner.test("a stopped startup retries the original question with no second user message", function(t)
  local ready
  local s, replies = work(nil, { run_when_online = function(_, done) ready = done end })
  s.messages, s.transcript = {}, {}
  t:eq(s:start("First question", { wait_for_network = true }), true)
  local obsolete = ready
  s:cancel()
  t:eq(s:retry(), true)
  obsolete()
  t:eq(#replies, 0)
  ready()
  t:eq(#replies, 1)
  t:eq(s.messages[2].content, "First question")
  local user_lines = 0
  for _, line in ipairs(s.transcript) do if line.kind == "user" then user_lines = user_lines + 1 end end
  t:eq(user_lines, 1)
end)

Runner.test("a stalled Wi-Fi gate has one bounded startup fallback", function(t)
  local s, replies, timers = work(nil, { run_when_online = function() end })
  s.messages, s.transcript = {}, {}
  s:start("First question", { wait_for_network = true })
  for _, timer in ipairs(timers) do if timer.delay == Loop.NETWORK_WAIT_SECONDS then timer.fn() end end
  t:eq(#replies, 1)
  t:eq(s.startup_pending, false)
  t:eq(s.messages[2].content, "First question")
end)

Runner.test("a question waiting for Wi-Fi survives a restart and still sends once", function(t)
  local s = work(nil, { run_when_online = function() end })
  s.messages, s.transcript = {}, {}
  s:start("Question before restart", { wait_for_network = true })
  t:eq(s:interrupt("screen closed"), true)
  t:eq(s:snapshot_to_disk(nil, true), true)
  local saved = Sessions.load_resume()
  t:eq(saved.startup_pending, true)
  local ready, replies = nil, {}
  local restored = assert(Loop.from_snapshot({ run_when_online = function(_, done) ready = done end }, {
    values = s.values, schedule = function() end,
    llm = { chat = function(_values, _messages, _tools, done) replies[#replies + 1] = done end },
  }, saved))
  t:eq(restored:resume(), true)
  t:eq(restored.state, "connecting")
  ready()
  ready()
  t:eq(#replies, 1)
  t:eq(restored.messages[2].content, "Question before restart")
  t:check(#restored.messages[1].content > 0, "the placeholder was rebuilt before asking the AI")
end)

Runner.test("a response from before sleep cannot replace the wake-time request", function(t)
  local s, replies, timers = work()
  s:_think()
  s:suspend_for_sleep()
  replies[1](true, answer("answer while asleep"))
  t:eq(s.usage.turns, 0)
  s:resume_from_sleep()
  for _, timer in ipairs(timers) do if timer.delay == 3 then timer.fn() end end
  t:eq(#replies, 2)
  replies[1](true, answer("late pre-sleep answer"))
  t:eq(s.request_pending, true)
  replies[2](true, answer("answer after wake"))
  t:eq(s.answer, "answer after wake")
  t:eq(s.usage.turns, 1)
end)

Runner.test("a model transport that fails during startup leaves a usable Retry action", function(t)
  local s = work({ llm = { chat = function() error("test transport failed") end } })
  s:_think()
  t:eq(s.state, "failed")
  t:eq(s.request_pending, false)
  t:contains(s.error, "Please try again")
  local asked = 0
  s.llm = { chat = function(_values, _messages, _tools, done)
    asked = asked + 1
    done(true, answer("recovered"))
  end }
  t:eq(s:retry(), true)
  t:eq(asked, 1)
  t:eq(s.answer, "recovered")
end)

Runner.test("tool results must match every call id before a new user turn is legal", function(t)
  local messages = {
    { role = "assistant", tool_calls = {
      { id = "one", name = "read_file" }, { id = "two", name = "read_file" },
    } },
    { role = "tool", tool_call_id = "one", content = "first" },
    { role = "tool", tool_call_id = "one", content = "duplicate" },
  }
  t:eq(Loop._can_add_user_turn(messages), false, "duplicates do not answer the second call")
  local s = work()
  s.messages = messages
  s:_close_open_calls()
  t:eq(#messages, 4)
  t:eq(messages[4].tool_call_id, "two")
  t:eq(Loop._can_add_user_turn(messages), true)
  s:_close_open_calls()
  t:eq(#messages, 4, "closing a round twice cannot duplicate results")
end)

Runner.test("old bridge discovery cannot rebuild a restarted conversation", function(t)
  local ready = {}
  local s, replies = work({ values = { run_target = "bridge" }, client = {
    health = function(_values, done) ready[#ready + 1] = done end,
    policy = function(_values, done) done(true, {}) done(true, {}) end,
  } })
  s:start("Old discovery")
  s:cancel()
  s:start("Fresh discovery")
  ready[1](true, { host = "old" })
  t:eq(#replies, 0)
  ready[2](true, { host = "fresh" })
  ready[2](true, { host = "fresh" })
  t:eq(#replies, 1)
  t:eq(s.messages[2].content, "Fresh discovery")
  t:eq(s.health.host, "fresh")
end)

Runner.test("late mentioned-file results cannot rebuild a fresh question", function(t)
  local reads = {}
  local s, replies = work({ values = { run_target = "bridge" }, client = {
    health = function(_values, done) done(true, { host = "test" }) end,
    policy = function(_values, done) done(true, {}) end,
    files_read = function(_values, _spec, done) reads[#reads + 1] = done end,
  } })
  s:start("Read @old.lua")
  t:eq(#reads, 1)
  s:cancel()
  s:start("Read @fresh.lua")
  t:eq(#reads, 2)
  reads[1](true, { content = "old file" })
  t:eq(#replies, 0)
  reads[2](true, { content = "fresh file" })
  reads[2](true, { content = "fresh file" })
  t:eq(#replies, 1)
  t:eq(s.messages[2].content, "Read @fresh.lua")
  t:not_contains(s.messages[1].content, "old file")
end)

Runner.test("a replaced chat rejects all public revival operations", function(t)
  local s, replies = work()
  s._chat_detached = true
  t:eq(s:start("old"), false)
  t:eq(s:steer("old"), false)
  s.state, s.cancelled = "cancelled", true
  t:eq(s:retry(), false)
  t:eq(s:follow_up("old"), false)
  t:eq(s:resume("old"), false)
  t:eq(s:is_continuable(), false)
  t:eq(#replies, 0)
end)

Sessions.remove_resume()
Sessions.remove_live()
