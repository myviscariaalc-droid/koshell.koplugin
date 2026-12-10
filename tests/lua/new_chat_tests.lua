local Runner = require("runner")
local stubs = require("stubs")
local App = require("koshell.ui.app")
local Loop = require("koshell.agent.loop")
local Sessions = require("koshell.core.sessions")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
-- The earlier lazy-loading regression reloads App. Load this plugin wiring
-- against the same current App instance instead of the earlier cached one.
local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)")
local plugin_dir = os.getenv("KOSHELL_PLUGIN_DIR") or here .. "../../koshell.koplugin"
local KOShell = assert(loadfile(plugin_dir .. "/main.lua"))()
local Network = require("ui/network/manager")

local function exercise(test)
  local active, context = App._active_plugin, App._plugin_context
  stubs.reset_ui()
  Sessions.remove_resume()
  Sessions.remove_live()
  local saved_values, connected = Settings.values, Network.runWhenConnected
  local values = Util.merge(Settings.defaults, {
    provider = "openai", api_key = "new-chat-test-key", model = "test-model",
    run_target = "device", save_sessions_remote = false,
    preflight_connection = false, save_sessions = true,
  })
  Settings.values = function() return values end
  local plugin = setmetatable({ ui = {} }, { __index = KOShell })
  plugin._release_holds = function() end
  plugin._sync_holds = function() end
  plugin.announce_if_quiet = function() end
  plugin.open_chat = function(self) App.show(self, self.session, {}) end
  plugin._new_session = function(self, settings)
    local session = Loop.new(self, { values = settings,
      dialogs = self:session_dialogs(), schedule = function() end,
      llm = { chat = function(_, _, _, done)
        local current = self.session
        current.test_replies = current.test_replies or {}
        current.test_replies[#current.test_replies + 1] = done
        return function() end
      end } })
    return session
  end
  local ok, err = pcall(test, plugin, values)
  App.close(plugin)
  App._active_plugin, App._plugin_context = active, context
  Settings.values, Network.runWhenConnected = saved_values, connected
  Sessions.remove_resume()
  Sessions.remove_live()
  stubs.reset_ui()
  if not ok then error(err) end
end

local function button(widget, label)
  if widget.text == label and widget.callback then return widget end
  for _, child in ipairs(widget) do
    local found = button(child, label)
    if found then return found end
  end
end

local function outgoing(plugin, values)
  local session = Loop.new(plugin, { values = values,
    dialogs = plugin:session_dialogs(), schedule = function() end })
  session.state, session.prompt = "thinking", "Previous private context"
  session.messages = { { role = "system", content = "Old system" },
    { role = "user", content = session.prompt } }
  session.transcript = { { kind = "user", text = session.prompt } }
  plugin.session = session
  return session
end

Runner.group("New chat: independent conversations and delayed callbacks")

Runner.test("New chat stops and saves the old run and sends a fresh conversation", function(t)
  exercise(function(p, values)
    local old = outgoing(p, values)
    local cancelled, followups = 0, 0
    old.request_cancel = function() cancelled = cancelled + 1 end
    old.follow_up = function() followups = followups + 1 return true end
    t:check(Sessions.save_resume(old))
    App.show(p, old, {})
    local previous = p._chat_page
    p._chat_composer:set_text("Unsent reply to the previous chat")
    p._chat_composer:show_keyboard()
    local new_chat = button(previous, "New chat")
    t:check(new_chat ~= nil, "New chat is available during the old run")
    new_chat.callback()
    new_chat.callback()
    t:eq(p.session, old, "finish routing the tap before replacing native widgets")
    stubs.drain(nil, { horizon = 0 })
    t:eq(cancelled, 1)
    t:eq(old.cancelled, true)
    t:eq(p.session, nil)
    t:eq(Sessions.has_resume(), false)
    t:eq(p._chat_composer:text(), "")
    t:eq(p._chat_draft, "")
    t:check(p._chat_page ~= previous)
    local saved = false
    for _, record in ipairs(Sessions.list()) do
      if record.id == old.saved_id then saved = true end
    end
    t:eq(saved, true, "the outgoing conversation remains in history")
    p._chat_composer:set_text("A completely different question")
    p._chat_page:onSendMessage()
    stubs.drain(nil, { horizon = 0 })
    t:check(p.session ~= nil and p.session ~= old)
    t:eq(p.session.messages[2].content, "A completely different question")
    t:eq(#p.session.messages, 2)
    t:eq(followups, 0, "new chat never steers the previous run")
    t:eq(p._chat_new_chat, false)
  end)
end)

Runner.test("outgoing completion and checkpoint callbacks cannot reopen an old chat", function(t)
  exercise(function(p, values)
    local old = outgoing(p, values)
    App.new_chat(p)
    p:run_task("The new conversation")
    local current, page = p.session, p._chat_page
    old.dialogs.finished(old)
    old.dialogs.failed(old, "Late failure")
    p:remember_session(old)
    t:eq(p.session, current)
    t:eq(p._chat_page, page)
    t:eq(old:snapshot_to_disk(nil, true), false)
    t:eq(Sessions.load_resume().prompt, current.prompt, "only the new chat owns its checkpoint")
  end)
end)

Runner.test("a Wi-Fi callback queued before New chat cannot start or follow up afterward", function(t)
  exercise(function(p)
    local waiting = {}
    Network.runWhenConnected = function(_, callback) waiting[#waiting + 1] = callback end
    p:run_task("Old queued message")
    App.new_chat(p)
    p:run_task("New queued message")
    t:eq(#waiting, 2)
    waiting[2]()
    local fresh = p.session
    t:eq(fresh.messages[2].content, "New queued message")
    waiting[1]()
    t:eq(p.session, fresh)
    t:eq(#fresh.messages, 2)
    t:eq(#fresh.steering, 0)
  end)
end)

Runner.test("one Send publishes its message before Wi-Fi and answers with auto-open disabled", function(t)
  exercise(function(p, values)
    values.open_live_window = false
    local waiting = {}
    Network.runWhenConnected = function(_, callback) waiting[#waiting + 1] = callback end
    App.new_chat(p)
    p._chat_composer:set_text("My first question")
    p._chat_page:onSendMessage()
    stubs.drain(nil, { horizon = 0 })
    local session = p.session
    t:check(session ~= nil, "Send creates a session immediately")
    t:eq(session.state, "connecting")
    t:eq(session.transcript[1].text, "My first question")
    t:contains(session.status_plain, "Wi-Fi")
    t:eq(p._chat_session, session, "the visible welcome page follows the sent question")
    t:eq(p._chat_composer:text(), "")
    t:eq(#waiting, 1)
    waiting[1]()
    waiting[1]()
    t:eq(#session.test_replies, 1, "one connection callback starts one AI request")
    t:eq(session.messages[2].content, "My first question")
    session.test_replies[1](true, { content = "The first answer", tool_calls = {}, raw = {} })
    stubs.drain(nil, { horizon = 0 })
    t:eq(session.state, "done")
    t:contains(session:transcript_text(), "The first answer")
    t:eq(p._chat_session, session)
  end)
end)

Runner.test("a parked chat's running job is stopped when a new conversation replaces it", function(t)
  exercise(function(p, values)
    local old = outgoing(p, values)
    local stopped = 0
    old.interrupted, old.cancelled = true, true
    old.job = { id = "old-job", device = true }
    old.device_exec = { kill = function(_, id, done)
      t:eq(id, "old-job")
      stopped = stopped + 1
      done(true)
    end }
    App.new_chat(p)
    t:eq(stopped, 1)
    t:eq(old.cancelled, true)
    t:eq(old.interrupted, nil)
    t:eq(p:current_session(), nil)
  end)
end)

Runner.test("Stop also kills a parked chat's command instead of only dropping its snapshot", function(t)
  exercise(function(p, values)
    local old = outgoing(p, values)
    local killed = 0
    old.interrupted, old.cancelled, old.state = true, true, "interrupted"
    old.job = { id = "parked-job", device = true }
    old.device_exec = { kill = function(_, id, done)
      t:eq(id, "parked-job")
      killed = killed + 1
      done(true)
    end }
    Sessions.save_resume(old)
    p:stop_session()
    t:eq(killed, 1)
    t:eq(old.state, "cancelled")
    t:eq(old.interrupted, nil)
    t:eq(old.job, nil)
    t:eq(Sessions.has_resume(), false)
  end)
end)

Runner.test("opening the app after New chat keeps it empty until a message is sent", function(t)
  exercise(function(p, values)
    local old = outgoing(p, values)
    old.state = "done"
    Sessions.save_resume(old, { ended = true })
    App.new_chat(p)
    App.close(p)
    p:open_app()
    t:eq(p._chat_session, nil)
    t:eq(p:current_session(), nil)
    t:eq(p._chat_new_chat, true)
    t:eq(p._chat_composer:text(), "")
  end)
end)

Runner.test("first Send works with no bridge and with an explicitly disabled computer", function(t)
  for _, destination in ipairs({ "bridge", "chat" }) do
    exercise(function(p, values)
      values.run_target = destination
      values.bridge_url = destination == "chat" and "http://paired.example" or ""
      local blocked = false
      p.show_bridge_settings = function() blocked = true end
      App.new_chat(p)
      p._chat_composer:set_text("What is a sonnet?")
      p._chat_page:onSendMessage()
      stubs.drain(nil, { horizon = 0 })
      t:eq(blocked, false)
      t:check(p.session and p.session.test_replies and #p.session.test_replies == 1)
      local tools = require("koshell.agent.tools")
      for _, spec in ipairs(tools.for_api(values)) do
        t:check(tools.chat_tool(spec["function"].name))
      end
      local decision = require("koshell.agent.policy").evaluate({ name = "read_file", args = { path = "notes.txt" } }, values, {})
      t:eq(decision.allowed, false)
      p.session.test_replies[1](true, { content = "A fourteen-line poem.", tool_calls = {}, raw = {} })
      t:eq(p.session.state, "done")
    end)
  end
end)

Runner.test("a passage opens the closed chat and the answer notes the original selection", function(t)
  exercise(function(p, values)
    values.open_live_window = false
    local doc = { getCurrentPage = function() return 7 end }
    local original = { text = "A little light", pos0 = { page = 7, x = 1, y = 3 },
      pos1 = { page = 7, x = 4, y = 3 } }
    local annotations, edits, closes = {}, {}, 0
    local highlight = { selected_text = original, highlightFromHoldPos = function() end,
      onClose = function() closes = closes + 1 end,
      saveHighlight = function(self, extend)
        t:eq(extend, false)
        t:eq(self.selected_text.pos0.x, 1)
        annotations[#annotations + 1] = self.selected_text
        return #annotations
      end,
      editNote = function(_, index, fresh, answer)
        edits[#edits + 1] = { index, fresh, answer }
      end }
    p.ui.document, p.ui.highlight, p.ui.annotation = doc, highlight, { annotations = annotations }
    App.show(p, nil, {})
    App.close(p)
    p:choose_selection_action(highlight)
    local explain = assert(button(p._chat_page, "Explain without spoilers"))
    original.pos0.x, original.text = 99, "An unrelated selection"
    explain.callback()
    stubs.drain(nil, { horizon = stubs.clock })
    local session = p.session
    t:eq(closes, 1)
    t:eq(p._chat_session, session)
    t:contains(session.messages[2].content, "using only this passage")
    t:contains(session.messages[2].content, "A little light")
    session.test_replies[1](true, { content = "The lamp lights the room.", tool_calls = {}, raw = {} })
    stubs.drain(nil, { horizon = stubs.clock })
    local save = assert(button(p._chat_page, "Save answer as a note"))
    save.callback()
    stubs.drain(nil, { horizon = stubs.clock })
    t:eq(#annotations, 1)
    t:eq(edits[1][1], 1)
    t:eq(edits[1][2], true)
    t:eq(edits[1][3], "The lamp lights the room.")
    t:eq(highlight.selected_text, original)
    p:save_book_note(session.book_source, session.answer)
    t:eq(#annotations, 1)
    t:eq(edits[2][2], false)
    p.ui.document = {}
    p:save_book_note(session.book_source, session.answer)
    t:eq(#edits, 2, "a different book receives no note")
  end)
end)
