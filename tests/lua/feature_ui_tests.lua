return function(H, R, opts)
  local root = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
  local KOShell = assert(loadfile(root .. "/main.lua"))()
  R.group("Native KOShell typing regression")
  R.test("touch input works when device or keyboard plugins report DPad support", function(t)
    H.reset()
    local old_dpad = H.Device.hasDPad
    H.Device.hasDPad = function() return true end
    local p = setmetatable({ ui = {}, _chat_new_chat = true }, { __index = KOShell })
    function p:current_session() return self.session end
    function p:_sync_holds() end
    function p:_release_holds() end
    local ok, err = pcall(function()
      H.App.show(p, nil, opts); H.paint()
      t:eq(p.show_attachments, nil)
      t:eq(H.find(p._chat_page, function(w) return w.text == "Context" and w.callback end), nil)
      local input = p._chat_composer.input
      H.tap(input); H.paint()
      local keyboard = input.keyboard
      t:eq(keyboard:isVisible(), true)
      for _, letter in ipairs({ "h", "i" }) do
        H.tap(assert(H.find(keyboard, function(w) return w.key == letter and w.callback end)))
      end
      t:eq(input:getText(), "hi")
      H.tap(input); H.paint()
      t:eq(input:getText(), "hi")
    end)
    H.App.close(p)
    H.Device.hasDPad = old_dpad
    if not ok then error(err) end
  end)
  R.test("saved-chat Continue restores context and sends from the native keyboard", function(t)
    H.reset()
    local Sessions = require("koshell.core.sessions")
    local Settings = require("koshell.core.settings")
    local Loop = require("koshell.agent.loop")
    local Util = require("koshell.core.util")
    local previous = Settings.values
    local v = Util.merge(Settings.defaults, { save_sessions_remote = false, save_sessions = true, preflight_connection = false })
    Settings.values = function() return v end
    local p = setmetatable({ ui = {} }, { __index = KOShell })
    function p:_sync_holds() end
    function p:_release_holds() end
    local s = Loop.new(p, { values = v, schedule = function() end })
    s.state, s.prompt, s.title, s.title_source = "done", "Organize my notes", "A Home for Reading Notes", "ai"
    s.transcript = { { kind = "user", text = s.prompt }, { kind = "assistant", text = "Use three folders." } }
    s.messages = { { role = "system", content = "sys" }, { role = "user", content = s.prompt }, { role = "assistant", content = "Use three folders." } }
    local id = assert(Sessions.save(s))
    local ok, err = pcall(function()
      H.App.show(p, nil, opts); H.paint()
      p:open_saved_chat({ id = id, title = s.title })
      H.paint()
      t:eq(p._chat_mode, "viewer")
      H.tap(H.button(p._chat_page, "Continue chat"))
      H.stubs.drain(nil, { horizon = 0 }); H.paint()
      t:eq(p.session.saved_id, id)
      t:eq(p.session.title, s.title)
      t:eq(p.session.state, "done")
      t:eq(p.session.messages[3].content, "Use three folders.")
      t:eq(p._chat_composer:text(), "")
      local requests = 0
      p.session.schedule = function() end
      p.session.llm = { chat = function(_, messages, _, done)
        requests = requests + 1
        t:eq(messages[#messages].content, "hi")
        done(true, { content = "Your notes plan is still here.", tool_calls = {}, raw = {} })
        return function() end
      end }
      H.tap(p._chat_composer.input); H.paint()
      local keyboard = p._chat_composer.input.keyboard
      for _, letter in ipairs({ "h", "i" }) do H.tap(assert(H.find(keyboard, function(w) return w.key == letter and w.callback end))) end
      t:eq(requests, 0)
      H.tap(H.button(p._chat_page, "Send"))
      H.stubs.drain(nil, { horizon = 0 }); H.paint()
      t:eq(requests, 1)
      t:eq(p.session.saved_id, id)
      t:eq(Sessions.load(id).answer, "Your notes plan is still here.")
    end)
    H.App.close(p)
    Sessions.delete(id, v); Sessions.remove_resume()
    Settings.values = previous
    if not ok then error(err) end
  end)
end
