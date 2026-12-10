local R = require("runner")
local Sessions = require("koshell.core.sessions")
local Titles = require("koshell.core.chat_titles")
local Loop = require("koshell.agent.loop")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Client = require("koshell.bridge.client")
local json = require("json")
local v = Util.merge(Settings.defaults, { save_sessions_remote = false, preflight_connection = false, no_context_compaction = false })
local function isolated(test)
  local old = Sessions.dir
  Sessions.dir = old .. "/saved-chat-regression"
  Sessions.ensure_dir()
  local ok, err = pcall(test)
  for _, record in ipairs(Sessions.list()) do Sessions.delete(record.id, v) end
  Sessions.remove_resume()
  Sessions.dir = old
  if not ok then error(err) end
end
local function chat(id)
  local s = Loop.new({}, { values = v, schedule = function() end })
  s.state, s.saved_id, s.prompt = "done", id, "Organize my reading notes"
  s.answer = "Use Inbox, Reading and Projects folders."
  s.messages = {
    { role = "system", content = "sys" }, { role = "user", content = s.prompt, ko_original = true },
    { role = "assistant", content = "", tool_calls = { { id = "read-1", type = "function", ["function"] = { name = "read_file", arguments = '{"path":"notes.txt"}' } } } },
    { role = "tool", tool_call_id = "read-1", content = "Your notes contain a project idea." },
    { role = "assistant", content = s.answer },
  }
  s.transcript = { { kind = "user", text = s.prompt }, { kind = "tool", text = "read_file: notes.txt" }, { kind = "assistant", text = s.answer } }
  s.completed = { "read_file [notes.txt] -> project idea" }
  return s
end

R.group("Saved conversations: continuation, topic titles and memory bounds")
R.test("every saved chat restores its own tool history and appends to the same ID", function(t)
  isolated(function()
    local first = chat("first")
    t:eq(Sessions.save(first), "first")
    t:eq(Sessions.save(chat("second")), "second")
    local snapshot
    Sessions.continuation("first", v, function(data) snapshot = data end)
    t:eq(snapshot.saved_id, "first")
    t:eq(snapshot.messages[4].tool_call_id, "read-1")
    t:eq(snapshot.completed[1], first.completed[1])
    t:eq(snapshot.state, "done")
    t:eq(snapshot.job, nil)
    t:eq(next(snapshot.active_jobs), nil)
    local requests = 0
    local restored = assert(Loop.from_snapshot({}, { values = v, schedule = function() end,
      llm = { chat = function(_, messages, _, done)
        requests = requests + 1
        t:eq(messages[#messages].content, "What were the folders?")
        t:contains(messages[#messages - 1].content, "Inbox")
        t:contains(messages[1].content, "project idea")
        done(true, { content = "Inbox, Reading and Projects.", tool_calls = {}, raw = {} })
        return function() end
      end } }, snapshot))
    t:eq(requests, 0, "opening sends no AI request")
    t:eq(restored:follow_up("What were the folders?"), true)
    t:eq(requests, 1)
    t:eq(restored.state, "done")
    t:eq(Sessions.save(restored), "first")
    t:eq(#Sessions.list(), 2, "a reply does not duplicate the chat")
    Sessions.continuation("first", v, function(data) snapshot = data end)
    t:eq(snapshot.messages[#snapshot.messages].content, "Inbox, Reading and Projects.")
  end)
end)

R.test("legacy chats retain their opening request, latest turns and historical work", function(t)
  isolated(function()
    local s = chat("legacy")
    s.messages = nil
    for i = 1, 80 do s.transcript[#s.transcript + 1] = { kind = i % 2 == 0 and "assistant" or "user", text = string.rep("x", 2990) .. i } end
    t:eq(Sessions.save(s), "legacy")
    local data
    Sessions.continuation("legacy", v, function(snapshot) data = snapshot end)
    t:eq(data.messages[2].content, s.prompt)
    t:contains(data.messages[#data.messages].content, "80")
    t:contains(data.transcript[1].text, "Earlier lines")
    t:contains(data.system_facts, "verify current state")
    t:check(#data.messages < 83, "legacy restore stays bounded")
    t:eq(data.saved_id, "legacy")
  end)
end)

R.test("renamed metadata stays visible even when record headers are unreadable", function(t)
  isolated(function()
    local s = chat("metadata")
    Sessions.save(s)
    t:eq(Sessions.update_title("metadata", "A Home for Reading Notes", "ai", v), true)
    local data
    Sessions.continuation("metadata", v, function(snapshot) data = snapshot end)
    t:eq(data.title, "A Home for Reading Notes")
    Sessions.rename("metadata", "My Notes Plan", v, function(ok) t:eq(ok, true) end)
    t:eq(Sessions.update_title("metadata", "An AI Override", "ai", v), false)
    t:eq(Sessions.list()[1].title, "My Notes Plan")
    Sessions.continuation("metadata", v, function(snapshot) data = snapshot end)
    t:eq(data.title_source, "manual")
    t:eq(data.title, "My Notes Plan")
    Sessions.delete("metadata", v)
    t:eq(io.open(Sessions.dir .. "/continuations/metadata.json"), nil)
    t:eq(io.open(Sessions.dir .. "/metadata/metadata.json"), nil)
  end)
end)

R.test("title requests are short, use no tools and exclude tool output and reasoning", function(t)
  local values = Util.merge(v, { long_run = true, request_timeout = 180 })
  local transcript = { { kind = "user", text = "Please organize notes" }, { kind = "thinking", text = "private-reasoning" },
    { kind = "tool", text = "private-file-contents" }, { kind = "assistant", text = "Use three folders" } }
  local title
  Titles.generate(values, transcript, function(result) title = result end, function() end,
    { chat = function(actual, messages, tools, done)
      t:eq(tools, nil)
      t:eq(actual.long_run, false)
      t:eq(actual.request_timeout, 30)
      t:not_contains(json.encode(messages), "private-")
      t:eq(#messages, 2)
      done(true, { content = 'Title: "Organizing Your Reading Notes"', tool_calls = {} })
      return function() end
    end })
  t:eq(title, "Organizing Your Reading Notes")
  t:eq(values.long_run, true)
  for _, response in ipairs({ { content = "Please organize notes" }, { content = "" }, { content = "{}" }, { content = "Wrong", tool_calls = { { id = "tool" } } } }) do
    Titles.generate(v, transcript, function(result) title = result end, nil,
      { chat = function(_, _, _, done) done(true, response); return function() end end })
    t:eq(title, nil)
  end
  Titles.generate(v, transcript, function(result) title = result end, nil,
    { chat = function(_, _, _, done) done(false, nil, "offline"); return function() end end })
  t:eq(title, nil)
  t:eq(Titles.suggest("How full is the disk?"), "Storage and Disk Usage")
  t:eq(Titles.suggest("Help me improve koshell"), "Improving KOShell")
end)

R.test("Unicode title and snapshot cuts end at complete characters", function(t)
  t:eq(Util.prefix("café next", 4), "caf")
  t:eq(Util.prefix("café next", 5), "café")
  t:eq(Util.prefix("🙂x", 3), "")
  t:eq(Util.prefix("🙂x", 4), "🙂")
  t:eq(Util.one_line("café next", 7), "caf...")
  isolated(function()
    local s = chat("unicode")
    s.transcript[3].text = string.rep("a", 2999) .. "🙂"
    Sessions.save(s)
    t:eq(Sessions.load("unicode").transcript[3].text, string.rep("a", 2999) .. "\n[... cut for storage ...]")
  end)
end)

R.test("budgeted snapshots remove orphan tool results before a follow-up", function(t)
  isolated(function()
    local s = chat("budget")
    s.messages[3].content = string.rep("a", 160000)
    Sessions.save(s)
    local data
    Sessions.continuation("budget", v, function(snapshot) data = snapshot end)
    t:eq(data.messages[2].role, "user")
    t:eq(data.messages[3].role, "assistant")
    t:eq(#data.messages, 3)
  end)
end)

R.test("manual naming and a new turn invalidate delayed automatic titles", function(t)
  isolated(function()
    local plugin_dir = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
    local KOShell = assert(loadfile(plugin_dir .. "/main.lua"))()
    local old = Settings.values
    Settings.values = function() return v end
    local ok, err = pcall(function()
      local p = setmetatable({ ui = {}, _shell_enabled = true }, { __index = KOShell })
      local s = chat("delayed")
      Sessions.save(s)
      p.session = s
      local reply, cancelled = nil, 0
      s.llm = { chat = function(_, _, tools, done)
        t:eq(tools, nil)
        reply = done
        return function() cancelled = cancelled + 1 end
      end }
      p:refine_chat_title(s)
      t:check(s._title_pending ~= nil)
      Sessions.rename(s.saved_id, "My Personal Notes", v, function(ok) t:eq(ok, true) end)
      s.title, s.title_source = "My Personal Notes", "manual"
      reply(true, { content = "An Automatic Title", tool_calls = {} })
      t:eq(Sessions.load(s.saved_id).title, "My Personal Notes")
      s.title, s.title_source = "Organizing Reading Notes", "automatic"
      p:refine_chat_title(s)
      t:check(s._title_pending ~= nil)
      s:_invalidate_work()
      t:eq(cancelled, 1)
      reply(true, { content = "A Late Title", tool_calls = {} })
      t:eq(Sessions.load(s.saved_id).title, "My Personal Notes")
      t:eq(s._title_pending, nil)
    end)
    Settings.values = old
    if not ok then error(err) end
  end)
end)

local function delayed_title(id, test)
  isolated(function()
    local plugin_dir = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
    local KOShell = assert(loadfile(plugin_dir .. "/main.lua"))()
    local App, stubs = require("koshell.ui.app"), require("stubs")
    local old_values, active, context = Settings.values, App._active_plugin, App._plugin_context
    Settings.values = function() return v end
    stubs.reset_ui()
    local p = setmetatable({ ui = {}, _release_holds = function() end,
      _sync_holds = function() end }, { __index = KOShell })
    local s, transport = chat(id), { cancelled = 0 }
    s.plugin, p.session = p, s
    s.llm = { chat = function(_, _, _, done)
      transport.reply = done
      return function()
        transport.cancelled = transport.cancelled + 1
        -- A transport may deliver its completion while it is being cancelled.
        done(true, { content = "An Obsolete Cancellation Title", tool_calls = {} })
      end
    end }
    local ok, err = pcall(function()
      assert(Sessions.save(s))
      assert(App.show(p, s, { now = function() return stubs.clock + 100 end }))
      p:refine_chat_title(s)
      assert(transport.reply, "automatic title did not start")
      test(p, s, transport, App)
    end)
    App.close(p)
    Settings.values, App._active_plugin, App._plugin_context = old_values, active, context
    stubs.reset_ui()
    if not ok then error(err) end
  end)
end

R.test("successful delayed titles respect settings, menus and closed chat windows", function(t)
  for _, mode in ipairs({ "settings", "menu", "closed", "chat" }) do
    delayed_title("successful-" .. mode, function(p, s, transport, App)
      if mode == "settings" then assert(App.show_switches(p, "ai"))
      elseif mode == "menu" then assert(App.show_menu(p))
      elseif mode == "closed" then App.close(p) end
      local page, shown = p._chat_page, #require("stubs").shown
      transport.reply(true, { content = "A Home for Reading Notes", tool_calls = {} })
      t:eq(s.title, "A Home for Reading Notes", mode)
      t:eq(s.title_source, "ai")
      t:eq(s._title_pending, nil)
      t:eq(s._title_cancel, nil)
      t:eq(Sessions.load(s.saved_id).title, s.title)
      local snapshot
      Sessions.continuation(s.saved_id, v, function(data) snapshot = data end)
      t:eq(snapshot.title, s.title, "the saved continuation receives its title")
      t:eq(p._chat_page, page, "the selected page keeps its event owner")
      t:eq(#require("stubs").shown, shown, "completion cannot open a window")
      transport.reply(true, { content = "A Duplicate Title", tool_calls = {} })
      t:eq(s.title, "A Home for Reading Notes", "duplicate callbacks are ignored")
    end)
  end
end)

R.test("new chats and plugin teardown retire title requests before cancelling them", function(t)
  for _, action in ipairs({ "new-chat", "close-widget", "close-document" }) do
    delayed_title("retired-" .. action, function(p, s, transport, App)
      local fallback = s.title
      if action == "new-chat" then p:reset_chat()
      elseif action == "close-widget" then p:onCloseWidget()
      else p:onCloseDocument() end
      local next_chat = chat("next-" .. action)
      Sessions.save(next_chat)
      assert(Sessions.save_resume(next_chat, { ended = true }))
      t:eq(transport.cancelled, 1, action .. " cancels the background request")
      t:eq(s._title_pending, nil)
      t:eq(s._title_cancel, nil)
      transport.reply(true, { content = "A Late Previous Chat Title", tool_calls = {} })
      t:eq(s.title, fallback, "a retired callback cannot rename the old chat")
      t:eq(Sessions.load(s.saved_id).title, fallback)
      t:eq(Sessions.load_resume().saved_id, next_chat.saved_id,
        "a late callback cannot replace the next chat's recovery file")
      t:eq(Sessions.load_resume().title, next_chat.title)
    end)
  end
end)

R.test("remote-only chats use the existing bounded bridge reader", function(t)
  isolated(function()
    local old = Client.sessions_read
    local calls = 0
    Client.sessions_read = function(_, id, cap, done)
      calls = calls + 1
      t:eq(id, "remote")
      t:eq(cap, 90000)
      done(true, { text = "YOU\nPlan a blog\nKOSHELL\nUse a static site.", title = "Planning a Personal Blog" })
    end
    local ok, err = pcall(function()
      Sessions.continuation("remote", Util.merge(v, { bridge_url = "http://fake", save_sessions_remote = true }), function(data)
        t:eq(data.saved_id, "remote")
        t:contains(data.messages[2].content, "Use a static site")
        t:eq(data.state, "done")
      end)
      Sessions.continuation("missing", v, function(data) t:eq(data, nil) end)
      Sessions.continuation("../escape", v, function(data) t:eq(data, nil) end)
      t:eq(calls, 1)
    end)
    Client.sessions_read = old
    if not ok then error(err) end
  end)
end)

R.test("independent reader IDs and persistent deletes scoped to the original computer", function(t)
  isolated(function()
    local first, second = chat("one"), chat("two")
    first.saved_id, second.saved_id = nil, nil
    local id1, id2 = Sessions.save(first), Sessions.save(second)
    t:check(id1 ~= id2 and id1:match("^%d+%-%d+%-%x+$"))
    t:eq(#id1:match("%-(%x+)$"), 32)
    t:eq(Sessions.save(first), id1)

    local client = require("koshell.bridge.client")
    local original = client.sessions_delete
    local values = Util.merge(v, { run_target = "bridge", bridge_url = "http://computer-a", save_sessions_remote = true })
    local other = Util.merge(values, { bridge_url = "http://computer-b" })
    local ok, err = pcall(function()
      local attempts, online = 0, false
      client.sessions_delete = function(config, id, done)
        attempts = attempts + 1
        t:eq(id, id1)
        t:eq(config.bridge_url, values.bridge_url)
        done(online)
      end
      local removed, message = Sessions.delete(id1, values)
      t:check(removed and message)
      t:eq(Sessions.load(id1), nil)
      t:eq(Sessions.pending_deletes(values)[id1], true)
      Sessions.sync_deletes(other)
      t:eq(attempts, 1)
      online = true
      Sessions.sync_deletes(values)
      t:eq(attempts, 2)
      t:eq(Sessions.pending_deletes(values)[id1], nil)
    end)
    client.sessions_delete = original
    assert(ok, err)
  end)
end)
