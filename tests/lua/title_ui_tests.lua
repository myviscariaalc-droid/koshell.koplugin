return function(H, R, opts)
  local Settings = require("koshell.core.settings")
  local Sessions = require("koshell.core.sessions")
  local Loop = require("koshell.agent.loop")
  local Util = require("koshell.core.util")
  local plugin_dir = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
  local KOShell = assert(loadfile(plugin_dir .. "/main.lua"))()

  local function exercise(id, test)
    H.reset()
    H.width, H.height, H.scale = 600, 800, 1
    local old_values, old_dir = Settings.values, Sessions.dir
    local active, context = H.App._active_plugin, H.App._plugin_context
    local values = Util.merge(Settings.defaults, {
      provider = "openai", model = "test-model", api_key = "title-test-key",
      save_sessions_remote = false, preflight_connection = false,
    })
    Settings.values = function() return values end
    Sessions.dir = old_dir .. "/native-title-regression"
    Sessions.ensure_dir()
    local p = setmetatable({ ui = {}, _release_holds = function() end,
      _sync_holds = function() end }, { __index = KOShell })
    local reply
    local s = Loop.new(p, { values = values, schedule = function() end,
      llm = { chat = function(_, _, _, done) reply = done; return function() end end } })
    s.state, s.saved_id, s.prompt = "done", id, "Organize my reading notes"
    s.answer = "Use Inbox, Reading and Projects folders."
    s.messages = { { role = "user", content = s.prompt }, { role = "assistant", content = s.answer } }
    s.transcript = { { kind = "user", text = s.prompt }, { kind = "assistant", text = s.answer } }
    p.session = s
    local ok, err = xpcall(function()
      assert(Sessions.save(s))
      assert(H.App.show(p, s, opts))
      p:refine_chat_title(s)
      assert(reply, "title request did not start")
      test(p, s, reply)
    end, debug.traceback)
    H.App.close(p)
    for _, record in ipairs(Sessions.list()) do Sessions.delete(record.id, values) end
    Sessions.remove_resume()
    Settings.values, Sessions.dir = old_values, old_dir
    H.App._active_plugin, H.App._plugin_context = active, context
    if not ok then error(err) end
  end

  R.group("Automatic titles: delayed completion and native window lifecycle")

  R.test("a successful title repaints the header while retaining the draft, caret and keyboard", function(t)
    exercise("native-active-title", function(p, s, reply)
      H.paint()
      H.tap(p._chat_composer.input)
      H.UIManager:sendEvent(H.Event:new("TextInput", "Keep this café draft"))
      H.paint()
      local page, composer = p._chat_page, p._chat_composer
      local input, keyboard, caret = composer.input, composer.input.keyboard, composer.input.charpos
      local flow, offset, stamp = p._chat_scroll[1], p._chat_scroll._scroll_offset_y, p._chat_stamp
      H.dirty = {}
      reply(true, { content = "A Home for Reading Notes", tool_calls = {} })
      t:eq(s.title, "A Home for Reading Notes")
      t:eq(p._chat_page, page)
      t:eq(p._chat_composer, composer)
      t:eq(composer.input, input)
      t:eq(input.keyboard, keyboard)
      t:eq(keyboard:isVisible(), true)
      t:eq(input.charpos, caret)
      t:eq(composer:text(), "Keep this café draft")
      t:eq(p._chat_scroll[1], flow, "title changes reuse message bitmaps")
      t:eq(p._chat_scroll._scroll_offset_y, offset)
      t:check(p._chat_stamp ~= stamp, "the title is part of the app's refresh stamp")
      t:eq(p._chat_stamp, H.App._stamp(s))
      t:check(H.find(page, function(w) return w.text == s.title end) ~= nil, "the native header has the title")
      local dirty = H.dirty[#H.dirty]
      t:check(dirty and dirty.widget == page and dirty.shown and not dirty.region,
        "the header pixels receive an e-ink repaint")
      t:eq(#H.UIManager._window_stack, 2)
      H.paint()
    end)
  end)

  for _, mode in ipairs({ "settings", "menu", "closed", "another-chat", "viewer" }) do
    R.test("a delayed successful title respects " .. mode, function(t)
      exercise("native-delayed-" .. mode, function(p, s, reply)
        local overlay
        if mode == "settings" then assert(H.App.show_switches(p, "ai"))
        elseif mode == "menu" then assert(H.App.show_menu(p))
        elseif mode == "closed" then H.App.close(p)
        elseif mode == "another-chat" then
          local next_chat = { state = "done", title = "The next conversation", transcript = {},
            is_over = function() return true end }
          p.session = next_chat
          assert(H.App.show(p, next_chat, opts))
        elseif mode == "viewer" then
          overlay = {}
          p._chat_overlay = overlay
          H.UIManager:show(require("ui/widget/container/inputcontainer"):new{})
        end
        H.paint()
        local page, stamp, windows = p._chat_page, p._chat_stamp, #H.UIManager._window_stack
        H.dirty = {}
        reply(true, { content = "A Home for Reading Notes", tool_calls = {} })
        t:eq(s.title, "A Home for Reading Notes")
        t:eq(s._title_pending, nil)
        t:eq(s._title_cancel, nil)
        t:eq(Sessions.load(s.saved_id).title, s.title)
        t:eq(p._chat_page, page)
        t:eq(p._chat_stamp, stamp, "a background title does not rebuild the selected page")
        t:eq(#H.UIManager._window_stack, windows)
        t:eq(#H.dirty, 0)
        H.paint()
        if mode == "viewer" then
          p._chat_overlay = nil
          H.App.refresh(p, s, opts)
          t:check(H.find(page, function(w) return w.text == s.title end) ~= nil,
            "the chat catches up after its overlay closes")
        end
      end)
    end)
  end
end
