--[[--
KOShell: an AI agent for a computer of your choice, driven from KOReader.

The plugin does two things. It talks to an AI provider (OpenAI-compatible), and
it talks to the KOShell bridge: a small server on the machine you want worked on,
which runs commands and reads and writes files there. Every command and every
file change is shown to you first.

The split matters: the AI is a service somewhere, the work happens on your
machine, and this plugin is the reader's seat in front of both.
]]

local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local SpinWidget = require("ui/widget/spinwidget")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local Audit = require("koshell.core.audit")
local Log = require("koshell.core.logger")
local Icons = require("koshell.ui.icons")
local Phase = require("koshell.ui.phase")
local Beacon = require("koshell.ui.beacon")
local Sessions = require("koshell.core.sessions")
local Titles = require("koshell.core.chat_titles")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Cover = require("koshell.device.cover")
local Llm = require("koshell.api.llm")
local Connection = require("koshell.api.connection")
local Codex = require("koshell.api.codex")
local Client = require("koshell.bridge.client")
local Tools = require("koshell.agent.tools")
local Loop = require("koshell.agent.loop")
local Dialogs = require("koshell.ui.dialogs")
local Picker = require("koshell.ui.picker")
local Transfer = require("koshell.ui.transfer")
local Terminal = require("koshell.ui.terminal")
local Viewer = require("koshell.ui.viewer")
local Commands = require("koshell.ui.commands")
local Activity = require("koshell.ui.activity")
local App = require("koshell.ui.app")
local Export = require("koshell.ui.export")

local KOShell = WidgetContainer:extend{
  name = "koshell",
  is_doc_only = false,
}

function KOShell:init()
  self._initialized_as_shell = true
  App._plugin_context = self
  self._shell_closed = true
  local values = Settings.values()
  Log.set_debug(values.debug)
  Log.dbg("KOShell loaded from", Settings.dir)

  -- A run cut short — KOReader killed, the battery flat — can leave the cover
  -- sensor switched off with nothing left alive to switch it back on. The marker
  -- it leaves in the reader's own settings says so, and this puts it right
  -- before anything else happens.
  pcall(function() Cover.recover() end)

  self.ui.menu:registerToMainMenu(self)
  if self.ui.highlight then
    self:addToHighlightDialog()
  end


  if #values.load_errors > 0 then
    -- A broken configuration.lua or apikeys.lua is worth saying out loud: the
    -- reader would otherwise wonder why their file is being ignored.
    App.notice(self, {
      text = T(_("KOShell could not read:\n\n%1\n\nThe file is ignored until it is fixed."),
        table.concat(values.load_errors, "\n")),
      icon = "notice-warning",
    })
  end
end

--- ------------------------------------------------------------- the session

--- A session's dialogs: the shared module plus the buttons this plugin wires to
--- "continue", "new task" and "try again".
function KOShell:session_dialogs()
  local plugin = self
  return {
    status = function(session, text, kind)
      if session._chat_detached then return end
      Dialogs.status(session, text, kind)
      plugin:_sync_holds()
    end,
    approve = function(decision, handlers) return Dialogs.approve(decision, handlers, plugin) end,
    -- The model's questions reach the reader through the same table as its
    -- approvals: one place where the session's screens are wired.
    ask_choice = function(opts, handlers) return Dialogs.ask_choice(opts, handlers, plugin) end,
    finished = function(session)
      if session._chat_detached then return end
      plugin:remember_session(session)
      plugin:_release_holds()
      Beacon.hide()
      Dialogs.finished(session, plugin:result_handlers())
    end,
    failed = function(session, message)
      if session._chat_detached then return end
      plugin:remember_session(session)
      plugin:_release_holds()
      Beacon.hide()
      Dialogs.failed(session, message, plugin:result_handlers())
    end,
  }
end

-- Kept for older callers; progress is displayed inside the chat.
function KOShell:_update_beacon() Beacon.hide() end

function KOShell:result_handlers()
  local plugin = self
  return {
    continue_callback = function() plugin:ask_follow_up() end,
    new_task_callback = function() plugin:ask_task() end,
    retry_callback = function()
      local session = plugin:current_session()
      -- A parked run (the reader moved to another screen, or restarted) comes
      -- back the same way the menu's Continue does.
      if session and session.interrupted then
        plugin:resume_session()
        return
      end
      -- The session retries itself where it can (it knows what the failure left
      -- behind: rounds used, a queued call, a refusal count). Anything else — no
      -- conversation to continue, or a session that never failed — starts a new
      -- task, because a button that does nothing is worse than a fresh question.
      if session and type(session.retry) == "function"
          and session.messages and #session.messages > 0 and session:retry() then
        return
      end
      plugin:ask_task()
    end,
    settings_callback = function() plugin:show_ai_settings() end,
    export_callback = function()
      local session = plugin:current_session()
      if not session then
        plugin:show_toast(_("There is no conversation to export."))
        return
      end
      local dir = Export.dest_dir()
      local path, err = Export.to_file(session, dir)
      if path then
        Dialogs.view{ plugin = self,
          title = _("Conversation exported"),
          text = T(_("Saved as:\n\n%1\n\nOpen it from the file browser (KOReader's "
            .. "download folder)."), path),
        }
      else
        plugin:show_toast(_("Could not write the export: ") .. tostring(err), "notice-warning")
      end
    end,
  }
end

--- Keep the last session (so the menus can refer to it) and save it, unless the
--- reader has switched saving off.
function KOShell:remember_session(session)
  if session._chat_detached then return end
  self.session = session
  -- A chat that ended is still a chat: it is written down as continuable, so
  -- "continue the last chat" works from a fresh instance too — after a stop
  -- and a failure as much as after an answer. A new task replaces the file
  -- with its own checkpoint the moment it runs.
  if (session.state == "cancelled" and not session.interrupted) or not Settings.values().save_sessions then
    pcall(function() Sessions.save_resume(session, { ended = true }) end)
    return
  end
  local id, err = Sessions.save(session)
  pcall(function() Sessions.save_resume(session, { ended = true }) end)
  if id then
    self:refine_chat_title(session)
    Log.dbg("session saved as", id)
    -- The live record has done its job: the real one exists now.
    pcall(function() Sessions.remove_live() end)
  elseif err then
    Log.warn("could not save the session:", err)
  end
end

--- ------------------------------------------------- where a run is picked up
--
-- KOReader builds its plugin instances per screen and closes them when the
-- reader moves on — a book to the file manager, the file manager to a book,
-- opening another book, quitting. The session used to live in memory only, so
-- all of that ended the run and "Continue the last session" had nothing to
-- continue from. Now a run is *parked* on the way out (koshell/agent/loop.lua,
-- Loop:interrupt) and written down (koshell/core/sessions.lua,
-- Sessions.save_resume); the next instance picks it up from the file.

--- Build a session with this plugin's own wiring, so a fresh task and a picked
--- up run are set up exactly the same way.
function KOShell:_new_session(values)
  local plugin = self
  return Loop.new(plugin, {
    values = values or Settings.values(),
    dialogs = plugin:session_dialogs(),
    on_note = function(kind, note) plugin:note_hook(kind, note) end,
  })
end

function KOShell:sync_session_settings(session)
  if not self._shell_enabled then return end
  session = session or self.session
  if session and session.apply_settings then session:apply_settings(Settings.values()) end
end

function KOShell:set_run_target(target)
  Settings.set("run_target", Settings.run_target({ run_target = target }))
  self:sync_session_settings()
end

--- The snapshot of a parked run, without building anything from it. Cheap
--- enough for a menu redraw (one stat, and a decode only when there is one).
function KOShell:parked_snapshot()
  if self.session and not self.session:is_over() then return nil end
  if not Sessions.has_resume() then return nil end
  return Sessions.load_resume()
end

--- The session this instance knows about: the one in memory, or the one rebuilt
--- from the snapshot the instance before it left behind. Decoded at most once
--- per instance, and only when something asks for the session itself — a menu
--- asking "is there anything to continue?" uses parked_snapshot() instead.
function KOShell:current_session()
  if self.session then return self.session end
  if self._chat_new_chat then return nil end
  local data = Sessions.load_resume()
  if not data then return nil end
  local session, err = Loop.from_snapshot(self, {
    values = Settings.values(),
    dialogs = self:session_dialogs(),
    on_note = function(kind, note) self:note_hook(kind, note) end,
  }, data)
  if not session then
    Log.warn("a parked run could not be rebuilt:", tostring(err))
    return nil
  end
  self.session = session
  Log.dbg("a parked run was found:", Sessions.describe_resume(data))
  return session
end

--- A new conversation has no previous messages or pending startup. Save the
--- outgoing run before detaching it; its late callbacks cannot reclaim this
--- plugin or recreate the resume file after the reader starts another chat.
function KOShell:reset_chat()
  local session = self:current_session()
  self._chat_generation = (self._chat_generation or 0) + 1
  self._chat_new_chat = true
  if session then
    Titles.cancel(session)
    local unfinished = session.interrupted or not session:is_over()
    local has_jobs = session.active_jobs and next(session.active_jobs) ~= nil
    session._chat_detached = true
    session.on_update = nil
    if unfinished or has_jobs then
      if session.interrupted then
        session.interrupted, session.cancelled = nil, false
      end
      session:cancel(_("Started a new chat."))
      if unfinished and Settings.values().save_sessions then
        pcall(function()
          Sessions.save(session)
        end)
      end
    end
  end
  self.session = nil
  self._ui_pending, self._ui_notice = nil, nil
  self:_release_holds()
  Beacon.hide()
  Dialogs.hide_status()
  pcall(function() Sessions.remove_resume() end)
  pcall(function() Sessions.remove_live() end)
  return true
end

--- Is there a run waiting to be picked up (rather than working or finished)?
--- This is what the menu's wording, the Stop/Continue entries and the corner dot
--- go by.
function KOShell:session_parked()
  return self:last_chat_kind() == "parked"
end

--- What "continue" means right now: "working" (a run in flight, still
--- steerable), "parked" (a run stopped by a screen switch or a restart,
--- waiting to carry on), "ended" (a chat that answered, failed or was
--- stopped, waiting for a follow-up), or nil when there is nothing at all.
--- One place, so the menu's wording, the buttons and the corner dot agree —
--- and so a chat that ended is never mistaken for a run that is waiting.
function KOShell:last_chat_kind()
  local session = self.session
  if session then
    if session.interrupted then return "parked" end
    -- Field checks first: a bare session table (the way the UI tests build
    -- one) has no methods, and asking it "are you over?" must not raise.
    local state = tostring(session.state or "")
    local over = state == "done" or state == "failed"
    if type(session.is_over) == "function" then over = session:is_over() end
    if session.cancelled or over then return "ended" end
    return "working"
  end
  local data = self:parked_snapshot()
  if not data then return nil end
  if data.interrupted then return "parked" end
  local state = tostring(data.state or "")
  if state == "done" or state == "failed" or state == "cancelled" then
    return "ended"
  end
  return "parked"
end

--- Everything this instance must do when KOReader closes it. Called from the
--- widget events below (the plugin is a widget of the reader's UI, so a screen
--- switch and a quit both end here).
function KOShell:_detach_run(reason)
  local session = self.session
  Titles.cancel(session)
  -- The device gets its sleep timer and its cover sensor back whatever happens:
  -- this instance is not going to be there to release them.
  self:_release_holds()
  Dialogs.hide_status()
  Beacon.hide()
  -- The live window goes with this screen: stop watching before the menu
  -- widget is torn down, so a late update cannot poke at a dead menu.
  if session and session.on_update then session.on_update = nil end
  self._activity_menu = nil
  self._activity_session = nil
  if not session or session:is_over() or session.interrupted then return end
  if not session:interrupt(reason) then return end
  -- Written at once rather than on the loop's throttle: this is the last moment
  -- this instance exists.
  session:snapshot_to_disk(nil, true)
  Log.dbg("parked a running session:", tostring(reason))
end

function KOShell:onCloseWidget()
  self:_detach_run(_("the screen KOShell was on went away (another book, "
    .. "the file manager, or quitting)"))
  App.close(self)
  self._ui_pending = nil
  if App._plugin_context == self then App._plugin_context = nil end
end

function KOShell:onCloseDocument()
  self:_detach_run(_("the book was closed"))
end

--- KOReader flushes settings on a sleep, a rotation and a quit. A good wide net
--- for "the reader is leaving", and cheap: the loop throttles the write, and a
--- finished session writes nothing at all.
function KOShell:onFlushSettings()
  local session = self.session
  if session and not session:is_over() then
    session:snapshot_to_disk(nil, true)
  end
end

--- Pick a parked run up. `text` is what the reader typed after tapping Continue
--- (often nothing at all).
function KOShell:resume_session(text)
  local session = self:current_session()
  self:sync_session_settings(session)
  if not session or not session.interrupted then
    App.notice(self, {
      text = _("There is no parked run to pick up — start a task and it stays here."),
    })
    return false
  end
  Dialogs.hide_status()
  local ok, err = session:resume(text)
  if not ok then
    App.notice(self, { text = tostring(err or _("It could not be resumed.")) })
    return false
  end
  self:announce_if_quiet()
  -- Picking a run up deserves the live window as much as starting one.
  if Settings.values().open_live_window ~= false then
    self:open_chat()
  end
  return true
end

--- ------------------------------------------------------------ staying awake

--- While a session works, two independent things are held back so that the
--- reader can put the device down — or shut the cover — without ending the run:
---
--- * KOReader's standby/suspend timers, in long-run mode (the mode for jobs
---   nobody is sitting in front of);
--- * the cover sensor, on a device that has one, for every session. A closed
---   cover is a hardware event the framework answers with a suspend, which takes
---   the radio down mid-request; koshell/device/cover.lua borrows the sensor and
---   puts it back exactly as it was the moment the session ends.
---
--- Called on every status change, so both halves are cheap and idempotent: a call
--- that would change nothing returns at once. Honest limits: this defers
--- KOReader's own timers and the cover; a power button, a deep sleep or a reboot
--- still sleeps the device — and for that, the session parks and resumes on wake
--- instead of dying (onSuspend/onResume below).
function KOShell:_sync_holds()
  local values = Settings.values()
  local running = self:session_running()

  local hold_timers = running and values.long_run and values.keep_awake_while_running
  if hold_timers and not self._standby_held then
    self._standby_held = true
    pcall(function() UIManager:preventStandby() end)
  elseif not hold_timers and self._standby_held then
    self:_release_standby()
  end

  if running and values.hold_cover_while_running then
    self._cover_held = true
    pcall(function() Cover.hold() end)
  elseif self._cover_held then
    self:_release_cover()
  end
end

function KOShell:_release_standby()
  if not self._standby_held then return end
  self._standby_held = false
  pcall(function() UIManager:allowStandby() end)
end

--- Give the cover sensor back. Called wherever a session ends, wherever the
--- device sleeps, and wherever the reader switches the switch for it off: the
--- hold has done its job, and the reader's own hardware should not keep behaving
--- differently for one moment longer than the run.
function KOShell:_release_cover()
  if not self._cover_held then return end
  self._cover_held = false
  pcall(function() Cover.release() end)
end

--- Everything a session was holding, both halves, whichever of them were on.
function KOShell:_release_holds()
  self:_release_standby()
  self:_release_cover()
end

--- The device is going to sleep (power button, or an idle timer this plugin did
--- not hold off). Pause the running session instead of letting its in-flight
--- request die as a failure, and give the cover sensor back: the hold has done
--- its job, and the sensor is what wakes the device again. Broadcasts must never
--- return true.
function KOShell:onSuspend()
  local session = self.session
  if session and self:session_running() and not session.awaiting_wake then
    session:suspend_for_sleep()
  end
  self:_release_cover()
end

--- Back from sleep: resume a paused session once the network has had a moment to
--- settle, and take the cover sensor back off it, since the session is working
--- again. The bridge jobs kept running on the machine; polling picks their output
--- up from the recorded offsets.
function KOShell:onNetworkConnected()
  Sessions.sync_deletes(Settings.values())
end

function KOShell:onResume()
  local session = self.session
  if session and session.awaiting_wake then
    session:resume_from_sleep()
  end
  self:_sync_holds()
end

--- One line per tool call or error, into the local audit log. The reasoning the
--- model publishes goes into the transcript (Loop:note), which is where a reader
--- reads it afterwards — the screen itself is left to the status line, which the
--- reader can switch off.
function KOShell:note_hook(kind, text)
  if kind == "tool" or kind == "error" then
    Audit.record({ kind = kind, tool = "session", detail = Util.one_line(text, 200) })
  end
end

--- One short line when a task is taken and the progress popups are switched off.
--- Without it, a reader who asked for quiet would get no sign at all that
--- anything is happening until the answer opens: the toast lasts three seconds,
--- then the screen is theirs, which is the point of the switch.
function KOShell:announce_if_quiet()
  if Settings.values().show_progress_popups == false then
    Dialogs.toast(_("KOShell is on it — the answer will open when it is done."))
  end
end

--- The agent loop's Wi-Fi recovery: a retry that lands while the network is
--- down waits here until KOReader has reconnected the remembered network (the
--- same flow starting a task uses) and only then carries on. The loop pcall's
--- this and falls back to plain scheduling, so nothing here can break a run.
function KOShell:run_when_online(fn)
  NetworkMgr:runWhenConnected(fn)
end

--- Start a session for one request. `context` is what the AI should know about
--- what you were reading, if anything.
function KOShell:run_task(text, context, options)
  text = Util.trim(tostring(text or ""))
  if text == "" then return false end
  options = options or {}
  if (options.new_chat and not self._chat_new_chat)
      or (self._chat_new_chat and self.session) then
    self:reset_chat()
  end
  local values = Settings.values()

  if not Settings.is_configured(values) then
    App.notice(self, {
      text = _("KOShell needs an AI provider first: open AI settings and choose a "
        .. "provider and a model."),
      icon = "notice-warning",
    })
    self:show_ai_settings()
    return false
  end

  Dialogs.hide_status()
  local plugin = self
  local live = plugin:current_session()
  if live and not live.cancelled and not live.interrupted and not live:is_over() then
    local sent = live:follow_up(text) == true
    if sent and options.book_source then
      live.book_source = options.book_source
      plugin:open_chat()
    end
    return sent
  end
  if live then plugin:reset_chat() end
  local generation = plugin._chat_generation or 0
  local session = plugin:_new_session(values)
  session:add_context(context)
  session.book_source = options.book_source
  session.prompt = text
  plugin._chat_new_chat = false
  plugin.session = session
  Audit.record({ kind = "session", tool = "task", detail = Util.one_line(text, 200) })
  -- A visible chat always follows its own Send, including when automatic
  -- windows are disabled. Publish it before a Wi-Fi dialog or provider wait.
  local visible_chat = plugin._chat_page and plugin._chat_mode == "chat"
  if options.book_source or (not plugin._shell_closed and (visible_chat or values.open_live_window ~= false)) then
    plugin:open_chat()
  end
  session:start(text, { wait_for_network = true })
  if (plugin._chat_generation or 0) ~= generation or plugin.session ~= session then return true end
  plugin:announce_if_quiet()
  if plugin._chat_page and plugin._chat_mode == "chat" then App.show(plugin, session, {}) end
  return true
end

--- Is there anything to continue — a live session, a parked one waiting on
--- disk, or a chat that ended and is waiting for a follow-up? One place, so
--- the Continue and Stop entries and the corner dot agree.
function KOShell:has_continue()
  return self:last_chat_kind() ~= nil
end

function KOShell:ask_task()
  Dialogs.ask{ plugin = self,
    title = _("What should KOShell do?"),
    description = _("It works on the machine behind the bridge: check something, fix "
      .. "something, build something. Type /help for the commands."),
    multiline = true,
    on_submit = function(text)
      -- One box for both: a line that names a command is a command, anything else
      -- is a task. That is the whole feel of a prompt — you do not pick a mode
      -- before typing.
      if Commands.run(text, self) then return end
      self:run_task(text)
    end,
  }
end

--- Ask what to continue with. Three shapes of "the last session":
---
--- * one is parked (the reader moved to another screen, or KOReader restarted):
---   this is the tap that picks it up, and what they type goes in as the next
---   thing said to a run that still remembers everything;
--- * one has ended — the answer was shown, it was stopped, or it failed: the
---   whole conversation is still there, and this is the follow-up that
---   brings it back to life (the way a chat works everywhere else);
--- * one is alive in memory: an ordinary follow-up.
function KOShell:ask_follow_up()
  local kind = self:last_chat_kind()
  local parked = kind == "parked"
  local where = parked and self:parked_snapshot() or nil
  Dialogs.ask{ plugin = self,
    title = parked and _("Pick the run back up")
      or kind == "ended" and _("Continue the chat")
      or _("Anything else?"),
    description = parked
      and T(_("It was stopped when KOReader left this screen (%1). It still "
        .. "remembers what it did; type anything you want to add, or send it "
        .. "empty to just carry on."), Sessions.describe_resume(where))
      or kind == "ended"
        and _("This picks the conversation back up: KOShell still remembers "
          .. "what you asked and everything it did — after a stop or a failure "
          .. "too, not only after an answer.")
        or _("This continues the conversation: KOShell still remembers what it did."),
    multiline = true,
    submit_text = parked and _("Pick it up") or _("Send"),
    -- Picking a parked run up with no words at all is the normal case.
    allow_empty = parked,
    on_submit = function(text)
      -- The same box takes commands, so /stop, /status or /model work without
      -- leaving the conversation — and plain text still continues it.
      if Commands.run(text, self) then return end
      local session = self:current_session()
      self:sync_session_settings(session)
      if session and session.interrupted then
        self:resume_session(text)
        return
      end
      if session then
        -- One conversation, any way it ended: the follow-up revives it with
        -- everything it learned, instead of quietly starting a new one.
        local ok = session:follow_up(text)
        if ok then
          Dialogs.hide_status()
          self:announce_if_quiet()
          if Settings.values().open_live_window ~= false then
            self:open_chat()
          end
          return
        end
      end
      self:run_task(text)
    end,
  }
end

--- Is a session working *right now* (so steering and stopping make sense)? A
--- parked run is not working: it is waiting for the reader, and the corner dot
--- and the menu say so differently.
function KOShell:session_running()
  local session = self.session
  if not session then return false end
  if session.cancelled or session.interrupted then return false end
  return session.state ~= "done" and session.state ~= "failed"
end

--- The live view: what it is doing, its own reasoning so far, and the two things
--- worth doing about it (steer, stop). Redrawn from scratch each time, with
--- `refresh` for a reader who taps it by hand.
--- Run one task inside a fresh folder: the folder is created on the machine
--- first (through its own rules), then the task starts there. Typing "make a
--- folder called X and do Y inside it" on an e-ink keyboard is nobody's idea of
--- a good time, so this is one tap instead. `kind` is only a starting suggestion
--- (website, plugin, app, ...); the reader types the real task on the next screen.
function KOShell:start_project(kind)
  local plugin = self
  if Settings.run_target(Settings.values()) == "device" then
    App.new_chat(self, { draft = _("Create a new project in ")
      .. require("koshell.device.exec").default_cwd(Settings.values()) .. ": " })
    if self._chat_composer then self._chat_composer:show_keyboard() end
    return
  end
  local presets = {
    website = { folder = "my-site", hint = "e.g. a landing page for my bakery" },
    plugin = { folder = "my-plugin", hint = "e.g. a KOReader plugin that ..." },
    app = { folder = "my-app", hint = "e.g. a small tracker that ..." },
    general = { folder = "my-task", hint = "e.g. describe what to make here" },
  }
  local preset = presets[kind] or presets.general
  local title_kind = (kind == "general" or not kind) and _("task") or kind
  local values = Settings.values()
  Dialogs.status(nil, _("KOShell: finding where the AI works..."))
  Client.dirs(values, nil, false, function(ok, listing, err)
    Dialogs.hide_status()
    if not ok then
      Viewer.show{ plugin = self, title = _("That folder could not be read"), text = tostring(err) }
      return
    end
    listing = listing or {}
    local base = tostring(listing.path or listing.cwd or ".")
    local shown = tostring(listing.relative or base)
    if shown == "" then shown = base end
    Dialogs.ask{ plugin = self,
      title = T(_("New %1 in %2"), title_kind, shown),
      description = _("The folder name. It is created on the machine, then you say what to do there."),
      hint = preset.folder,
      submit_text = _("Next"),
      on_submit = function(name)
        local folder = Util.trim(name or "")
        if folder == "" then folder = preset.folder end
        folder = folder:gsub("^/+", ""):gsub("/+$", "")
        if folder == "" then folder = preset.folder end
        local path = folder
        if listing.relative and listing.relative ~= "" and listing.relative ~= "." then
          path = tostring(listing.relative) .. "/" .. folder
        end
        Dialogs.status(nil, _("KOShell: creating the folder..."))
        Client.files_mkdir(values, { path = path }, function(mk_ok, mk_result, mk_err)
          Dialogs.hide_status()
          if not mk_ok then
            Viewer.show{ plugin = self, title = _("That folder could not be created"), text = tostring(mk_err) }
            return
          end
          mk_result = mk_result or {}
          local cwd = tostring(mk_result.absolute_path or mk_result.path or path)
          Client.set_workspace(values, cwd, function(ws_ok, ws_result, ws_err)
            if ws_ok and ws_result and ws_result.cwd then cwd = tostring(ws_result.cwd) end
            Audit.record({ kind = "workspace", cwd = cwd, project = kind or "general" })
            Dialogs.ask{ plugin = self,
              title = T(_("What should KOShell do in %1?"), folder),
              description = _("Anything: research, write, organise, build, fix. It works inside that folder."),
              hint = preset.hint,
              multiline = true,
              submit_text = _("Start"),
              on_submit = function(task)
                plugin:run_task(tostring(task or "") .. "\n\nWork in " .. cwd .. ".",
                  "Task in new folder " .. cwd .. ".")
              end,
            }
          end)
        end)
      end,
    }
  end)
end

--- A glance at what it is doing right now: three short lines and the two buttons
--- worth having (steer, stop). Deliberately a glance and not a page — the
--- transcript is one tap away under "Continue the last session", and a window of
--- it is not what a reader wants over their book.
--- The Peek is in the window now: its status row always says what the run is
--- doing — step, command in flight, job — so this opens the window on exactly
--- that. The three-line popup is gone with the other little windows.
function KOShell:peek_status()
  self:open_app()
end

--- Say something while it works. The message reaches the model before its next
--- step, so it can change course without throwing away what it has already done.
function KOShell:steer_session()
  local plugin = self
  if not self:session_running() then
    App.notice(self, { text = _("Nothing is running. Start a task first.") })
    return
  end
  Dialogs.ask{ plugin = self,
    title = _("Steer KOShell"),
    description = _("Whatever you say here reaches it before its next step, without "
      .. "interrupting what it is doing."),
    hint = _("for example: stop looking at the config, the answer is in the logs"),
    submit_text = _("Send"),
    on_submit = function(text)
      local session = plugin:current_session()
      local sent = session and session:steer(text)
      if not sent then
        App.notice(self, { text = _("Nothing is running to steer. Start a task first.") })
        return
      end
      Dialogs.toast(_("Sent to KOShell."))
    end,
  }
end

--- Stop. Two meanings, decided by what the session is doing:
---
--- * working: cancel it, in flight and on the machine (the command it started is
---   killed through the bridge);
--- * parked (the reader moved to another screen, KOReader restarted): stop any
---   command it left running and drop its resume snapshot.
function KOShell:stop_session()
  local session = self:current_session()
  if not session then
    App.notice(self, { text = _("Nothing is running.") })
    return
  end
  if session.interrupted then
    session:cancel(_("stopped by the reader"))
    self:_release_holds()
    pcall(function() Sessions.remove_resume() end)
    App.notice(self, {
      text = _("The parked run was dropped. What it did is in KOShell's own log."),
      timeout = 4,
    })
    return
  end
  local has_jobs = session.active_jobs and next(session.active_jobs) ~= nil
  if session.cancelled or ((session.state == "done" or session.state == "failed") and not has_jobs) then
    App.notice(self, { text = _("Nothing is running.") })
    return
  end
  session:cancel(_("stopped by the reader"))
  self:_release_holds()
  App.notice(self, { text = _("KOShell stopped.") })
end

-- The highlight widget reuses its selection when the reader taps another passage.
local function capture_passage(plugin, highlight)
  highlight:highlightFromHoldPos()
  local selection = highlight.selected_text
  if not selection or Util.is_empty(selection.text) then return end
  local source = { document = plugin.ui.document, selection = util.tableDeepCopy(selection) }
  highlight:onClose(true)
  return source
end

function KOShell:ask_about_selection(highlight, question, source)
  source = source or capture_passage(self, highlight)
  local selected = source and source.selection.text
  if Util.is_empty(selected) then
    App.notice(self, { text = _("Select some text first.") })
    return
  end
  if self.ui.document ~= source.document then return end
  local text = Util.trim(util.cleanupSelectedText(selected))

  local context
  local title = self.ui.doc_settings and self.ui.doc_settings:readSetting("title")
  if type(title) == "table" then title = title.display_title end
  local parts = {}
  if not Util.is_empty(title) then
    parts[#parts + 1] = "The reader is reading \"" .. tostring(title) .. "\"."
  end
  -- The current page, so the answer can refer back to it. Guarded: some
  -- documents do not expose a page number, and the call must never raise.
  if self.ui and self.ui.document then
    local ok, page = pcall(function() return self.ui.document:getCurrentPage() end)
    if ok and type(page) == "number" then
      parts[#parts + 1] = "The reader is on page " .. tostring(page) .. "."
    end
  end
  if #parts > 0 then
    context = table.concat(parts, " ")
  end

  self:run_task((question or _("Explain this passage.")) .. "\n\nSelected text:\n" .. text, context,
    { book_source = source })
end

function KOShell:choose_selection_action(highlight)
  local source = capture_passage(self, highlight)
  if not source then return self:show_toast(_("Select some text first.")) end
  self:open_chat()
  local language = G_reader_settings and G_reader_settings:readSetting("language")
  local function ask(question) self:ask_about_selection(highlight, question, source) end
  self:show_items_menu(_("Ask about this passage"), {
    { text = _("Explain"), callback = function() ask(_("Explain this passage.")) end },
    { text = _("Explain without spoilers"), callback = function()
        ask(_("Explain using only this passage. Leave out later events and plot predictions."))
      end },
    { text = _("Translate"), callback = function()
        ask(language and T(_("Translate this passage into the language with code %1."), language)
          or _("Translate this passage into my language."))
      end },
    { text = _("Ask a question…"), callback = function()
        self:ask_text{ title = _("Question about this passage"), on_submit = function(text)
          if not Util.is_empty(text) then ask(text) end
        end }
      end },
  })
end

local function same_book_position(a, b)
  if type(a) == "table" and type(b) == "table" then
    return a.page == b.page and a.x == b.x and a.y == b.y
  end
  return a ~= nil and a == b
end

function KOShell:save_book_note(source, answer)
  if not self.ui or source.document ~= self.ui.document or Util.is_empty(answer) then
    return self:show_toast(_("Open the original book to save this note."))
  end
  local highlight, selection = self.ui.highlight, source.selection
  local annotation = self.ui.annotation
  if not annotation or not highlight or not highlight.editNote or not selection.pos0 or not selection.pos1 then
    return self:show_toast(_("This selection has no editable book location."))
  end
  local index, fresh
  for i, item in ipairs(annotation.annotations or {}) do
    if same_book_position(item.pos0, selection.pos0) and same_book_position(item.pos1, selection.pos1) then
      index = i
      break
    end
  end
  if not index then
    local previous = highlight.selected_text
    highlight.selected_text = selection
    local ok, created = pcall(highlight.saveHighlight, highlight, false)
    highlight.selected_text = previous
    if not ok or not created then return self:show_toast(_("Could not attach a note to this passage.")) end
    index, fresh = created, true
  end
  App.close(self)
  highlight:editNote(index, fresh or false, answer)
end

function KOShell:addToHighlightDialog()
  local plugin = self
  self.ui.highlight:addToHighlightDialog("15_koshell_ask", function(highlight)
    return {
      text = _("Ask KOShell about this"),
      callback = function() plugin:choose_selection_action(highlight) end,
    }
  end)
end

--- ------------------------------------------------------- editing settings

--- A text setting, edited in a dialog. `validate` returns ok, message.
--- `save` replaces the default "write this key into settings" when the value
--- belongs somewhere else (an API key belongs to its provider, not to the
--- shared api_key field). `input` overrides the text the box starts with, for
--- a value that does not live under `key` (the backup provider's key).
function KOShell:edit_text(key, opts)
  opts = opts or {}
  local values = Settings.values()
  local validate = opts.validate
  if key == "bridge_url" and not validate then
    validate = function(value)
      return Client.valid_base_url(value), _("Enter an HTTP or HTTPS bridge address without a query or fragment.")
    end
  end
  if self._shell_enabled then
    local options = Util.shallow_copy(opts)
    options.validate = validate
    options.input = tostring(opts.input ~= nil and opts.input or values[key] or opts.default or "")
    options.secret = opts.secret or key:find("key", 1, true) ~= nil or key:find("token", 1, true) ~= nil
    options.paste_replace = true
    options.on_submit = function(value)
      if opts.save then return opts.save(value) end
      Settings.set(key, value)
      return true
    end
    return require("koshell.ui.panels").editor(self, options)
  end
  local dialog
  dialog = InputDialog:new{
    title = opts.title,
    description = opts.description,
    input = tostring(opts.input or values[key] or opts.default or ""),
    input_hint = opts.hint,
    allow_newline = false,
    save_callback = function(text)
      local value = Util.trim(text)
      if validate then
        local ok, message = validate(value)
        if not ok then return false, message end
      end
      UIManager:close(dialog)
      if opts.save then
        opts.save(value)
      else
        Settings.set(key, value)
      end
      if opts.on_saved then opts.on_saved(value) end
      return true
    end,
  }
  UIManager:show(dialog)
  if dialog.activate then
    UIManager:setDirty(dialog, "ui")
    dialog:activate()
  end
end

function KOShell:edit_number(key, opts)
  local values = Settings.values()
  if self._shell_enabled then
    local options = Util.shallow_copy(opts)
    options.value = opts.value ~= nil and opts.value or values[key]
    options.on_submit = function(value)
      if opts.save then opts.save(value) else Settings.set(key, value) end
      return true
    end
    return require("koshell.ui.panels").number(self, options)
  end
  UIManager:show(SpinWidget:new{
    title_text = opts.title,
    info_text = opts.description,
    value = tonumber(opts.value ~= nil and opts.value or values[key])
      or opts.default or 0,
    value_min = opts.min or 0,
    value_max = opts.max or 100,
    value_step = opts.step or 1,
    value_hold_step = opts.hold_step or 5,
    default_value = opts.default or 0,
    keep_shown_on_apply = false,
    callback = function(spin)
      if opts.save then opts.save(spin.value) else Settings.set(key, spin.value) end
      if opts.on_saved then opts.on_saved(spin.value) end
    end,
  })
end

function KOShell:checkbox(key, text, help)
  local plugin = self
  return {
    text = text,
    help_text = help,
    checked_func = function()
      return Settings.values()[key] and true or false
    end,
    callback = function()
      local values = Settings.values()
      Settings.set(key, not values[key])
      Log.set_debug(Settings.values().debug)
      plugin:refresh_menu()
    end,
  }
end

--- Rebuild the menu, so a switch that changes what is offered is reflected at
--- once instead of only after a restart.
function KOShell:refresh_menu()
  if self.ui and self.ui.menu then
    self.ui.menu:registerToMainMenu(self)
  end
end

--- ------------------------------------------------------------ status pages

function KOShell:show_remote_status()
  local values = Settings.values()
  Dialogs.status(nil, _("KOShell: asking the bridge..."))
  Client.health(values, function(ok, health, err)
    Dialogs.hide_status()
    if not ok then
      Viewer.show{ plugin = self,
        title = _("The bridge did not answer"),
        text = tostring(err) .. "\n\nBridge address: " .. tostring(values.bridge_url)
          .. "\n\nOn that machine: systemctl status koshell-bridge",
        buttons = {
          { text = _("Bridge settings"), callback = function() self:show_bridge_settings() end },
        },
      }
      return
    end
    Client.policy(values, function(policy_ok, policy, policy_err)
      local lines = {}
      lines[#lines + 1] = _("Machine: ") .. tostring(health.host) .. "  ("
        .. tostring(health.platform) .. ", " .. tostring(health.machine) .. ")"
      lines[#lines + 1] = _("Running as: ") .. tostring(health.user) .. " (uid "
        .. tostring(health.uid) .. ")"
      lines[#lines + 1] = _("Working in: ") .. tostring(health.cwd)
      lines[#lines + 1] = _("Shell: ") .. tostring(health.shell)
      lines[#lines + 1] = ""
      lines[#lines + 1] = _("Command timeout: ") .. tostring(health.timeout) .. "s"
      lines[#lines + 1] = _("Output per command: ")
        .. Util.format_bytes(health.max_output_bytes)
      lines[#lines + 1] = _("Commands at once: ") .. tostring(health.max_concurrent_jobs)
      lines[#lines + 1] = _("Rules: ") .. tostring(health.mode) .. " ("
        .. (health.allow_sudo and _("sudo allowed") or _("sudo refused")) .. ", "
        .. (health.allow_remove and _("deleting allowed") or _("deleting refused")) .. ")"
      lines[#lines + 1] = _("Uptime: ") .. Util.format_seconds(health.uptime_seconds)
      lines[#lines + 1] = _("Audit log on the bridge: ")
        .. (health.audit_log ~= "" and health.audit_log or _("in memory only"))
      if policy_ok then
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("Directories it may touch: ")
          .. table.concat(policy.allowed_dirs or {}, ", ")
        lines[#lines + 1] = _("Web search backend: ")
          .. tostring((policy.search or {}).provider or "none")
        if (policy.search or {}).searxng_url and policy.search.searxng_url ~= "" then
          lines[#lines + 1] = _("SearXNG: ") .. policy.search.searxng_url
        end
        if #(policy.deny or {}) > 0 then
          lines[#lines + 1] = _("Deny rules: ") .. table.concat(policy.deny, ", ")
        end
        if #(policy.hard_deny or {}) > 0 then
          lines[#lines + 1] = ""
          lines[#lines + 1] = _("Always refused:")
          for _, entry in ipairs(policy.hard_deny) do
            lines[#lines + 1] = "  - " .. tostring(entry.reason)
          end
        end
      else
        lines[#lines + 1] = _("\nThe bridge would not describe its rules: ")
          .. tostring(policy_err)
      end
      Viewer.show{ plugin = self,
        title = _("Remote machine"),
        text = table.concat(lines, "\n"),
        buttons = {
          { text = _("History"), callback = function() self:show_remote_history() end },
          { text = _("What the AI may do"), callback = function() self:show_tools() end },
          { text = _("Working directory"),
            callback = function() self:open_workspace_picker() end },
        },
      }
    end)
  end)
end

function KOShell:show_remote_history()
  local values = Settings.values()
  Dialogs.status(nil, _("KOShell: asking the bridge for its history..."))
  Client.history(values, 60, function(ok, data, err)
    Dialogs.hide_status()
    if not ok then
      Viewer.show{ plugin = self, title = _("The bridge did not answer"), text = tostring(err) }
      return
    end
    local lines = {}
    for _, entry in ipairs(data.entries or {}) do
      local what = entry.command or entry.request or entry.event or "?"
      lines[#lines + 1] = string.format("%s  %-8s %s", tostring(entry.time or ""),
        tostring(entry.decision or entry.event or ""), Util.one_line(what, 60))
      if entry.reason and entry.reason ~= "" then
        lines[#lines + 1] = "      " .. Util.one_line(entry.reason, 80)
      end
    end
    if #lines == 0 then lines[1] = _("Nothing yet.") end
    Viewer.show{ plugin = self,
      title = _("What the bridge has been asked to do"),
      text = table.concat(lines, "\n"),
    }
  end)
end

function KOShell:show_local_log()
  Viewer.show{ plugin = self,
    title = _("KOShell's own log"),
    text = Audit.as_text(80),
    buttons = {
      { text = _("Plugin log"), callback = function()
          Viewer.show{ plugin = self,
            title = _("Plugin log (this session)"),
            text = Log.recent(80),
          }
        end },
      { text = _("Delete the log"), callback = function()
          Dialogs.confirm(_("Delete KOShell's local log?"), function()
            Audit.clear()
            App.notice(self, { text = _("Deleted.") })
          end)
        end },
    },
  }
end

function KOShell:continue_saved_chat(record)
  local generation = self._chat_generation or 0
  local request = {}
  self._saved_chat_request = request
  Dialogs.status(nil, _("Restoring this chat..."))
  Sessions.continuation(record.id, Settings.values(), function(data, err)
    if self._saved_chat_request ~= request or (self._chat_generation or 0) ~= generation or self._shell_closed then return end
    self._saved_chat_request = nil
    Dialogs.hide_status()
    if not data then return self:show_toast(tostring(err or _("That chat could not be continued."))) end
    local session, reason = Loop.from_snapshot(self, {
      values = Settings.values(), dialogs = self:session_dialogs(),
      on_note = function(kind, note) self:note_hook(kind, note) end,
    }, data)
    if not session then return self:show_toast(tostring(reason)) end
    self:reset_chat()
    session.title = record.title or session.title
    session._chat_detached = nil
    session.log_built = -1
    self.session, self._chat_new_chat, self._chat_draft = session, false, ""
    self._chat_focus, self._chat_process_expanded = false, false
    pcall(function() Sessions.save_resume(session, { ended = true }) end)
    App.show(self, session, { force = true })
  end)
end

function KOShell:refine_chat_title(session)
  if not self._shell_enabled or session._chat_detached or not session.saved_id
      or session.title_source == "ai" or session.title_source == "manual" then return end
  if session._title_pending then return end
  local request = {}
  session._title_pending = request
  local fallback = session.title
  local id, generation = session.saved_id, self._chat_generation or 0
  local finished = false
  local ok, cancel = pcall(Titles.generate,
    session:_ai_values(), session.transcript, function(title)
      finished = true
      if session._title_pending ~= request then return end
      session._title_pending, session._title_cancel = nil, nil
      if not title or session._chat_detached or session.saved_id ~= id
          or (self._chat_generation or 0) ~= generation
          or session.title ~= fallback or session.title_source == "manual" then return end
      if Sessions.update_title(id, title, "ai", Settings.values()) then
        session.title, session.title_source = title, "ai"
        pcall(function() Sessions.save_resume(session, { ended = true, id = session.saved_id }) end)
        if self.session == session and not session._chat_detached then
          pcall(function() Sessions.save_resume(session, { ended = true }) end)
        end
        if self.session == session and not self._shell_closed then App.refresh(self, session) end
      end
    end, session.schedule, session.llm)
  if ok and not finished then
    if session._title_pending == request then
      session._title_cancel = type(cancel) == "function" and cancel or nil
    elseif type(cancel) == "function" then
      pcall(cancel)
    end
  elseif session._title_pending == request then
    session._title_pending = nil
  end
end

function KOShell:open_saved_chat(record)
  local values = Settings.values()
  local generation, owner = self._chat_generation or 0, self._chat_page
  Dialogs.status(nil, _("KOShell: opening it..."))
  Sessions.open_text(record.id, values, function(text, err)
    Dialogs.hide_status()
    if (self._chat_generation or 0) ~= generation or self._shell_closed
        or (owner and self._chat_page ~= owner) then return end
    local shown = type(text) == "string" and text or ""
    if shown == "" then
      shown = tostring(err or "") ~= "" and tostring(err) or _("That session is no longer here.")
    end
    Viewer.show{ plugin = self,
      title = tostring(record.title or _("Conversation")), text = shown, pin_end = true,
      buttons = {
        { text = _("Continue chat"), callback = function() self:continue_saved_chat(record) end },
        { text = _("Rename"), callback = function()
          self:ask_text{ title = _("Chat name"), input = record.title or "",
            on_submit = function(title)
              Sessions.rename(record.id, title, Settings.values(), function(ok, err)
                if ok then
                  record.title = title
                  if self.session and self.session.saved_id == record.id then
                    self.session.title, self.session.title_source = title, "manual"
                  end
                end
                self:show_toast(err or (ok and _("Chat renamed.") or _("Chat could not be renamed.")))
              end)
            end }
        end },
        { text = _("Delete"), callback = function()
          Dialogs.confirm(_("Delete this saved session?"), function()
            if self.session and self.session.saved_id == record.id then self:reset_chat() end
            local removed, message = Sessions.delete(record.id, values)
            App.notice(self, { text = message or (removed and _("Deleted.") or _("Could not delete chat.")) })
          end)
        end },
      },
    }
  end)
end

function KOShell:show_sessions(term, page_number)
  term = Util.trim(term or ""):lower()
  page_number = math.max(1, tonumber(page_number) or 1)
  local Menu = require("ui/widget/menu")
  local Screen = require("device").screen
  local plugin = self
  local values = Settings.values()

  -- One chat in the history, opened: wherever the record lives, the reader
  -- gets one bounded page of text — the machine's rendered copy when it can
  -- be reached, the local pre-rendered copy when it cannot. The old path
  -- decoded a whole transcript JSON on the e-reader, which is what crashed
  -- KOReader on "entering a chat in the history".
  local function open_record(record)
    return plugin:open_saved_chat(record)
  end

  local function menu_of(records)
    if #records == 0 then
      App.notice(self, {
        text = _("No sessions saved yet. Each one is kept here when it finishes."),
      })
      return
    end
    local items = {
      { text = _("Search chats"), callback = function()
        plugin:ask_text{ title = _("Search chats"), input = term,
          description = _("Search by title, date or machine. Empty shows all chats."),
          on_submit = function(value) plugin:show_sessions(value) end }
      end },
    }
    if term ~= "" then items[#items + 1] = { text = _("Show all chats"), callback = function() plugin:show_sessions() end } end
    local matches = {}
    for _, record in ipairs(records) do
      local haystack = (tostring(record.title or "") .. " " .. tostring(record.started or "") .. " " .. tostring(record.machine or "")):lower()
      if term == "" or haystack:find(term, 1, true) then
        matches[#matches + 1] = record
      end
    end
    local page_size = 30
    local pages = math.max(1, math.ceil(#matches / page_size))
    page_number = math.min(page_number, pages)
    for index = (page_number - 1) * page_size + 1, math.min(page_number * page_size, #matches) do
      local record = matches[index]
      items[#items + 1] = {
        text = tostring(record.started or "") .. "  "
          .. tostring(record.title or "Session"),
        callback = function() open_record(record) end,
      }
    end
    if #matches == 0 then items[#items + 1] = { text = _("No matching chats"), callback = function() end } end
    if page_number > 1 then items[#items + 1] = { text = _("Previous page"), callback = function() plugin:show_sessions(term, page_number - 1) end } end
    if page_number < pages then items[#items + 1] = { text = _("Next page"), callback = function() plugin:show_sessions(term, page_number + 1) end } end
    if pages > 1 then items[#items + 1] = { text = _("Go to page"), callback = function()
      plugin:ask_text{ title = _("Go to chat page"), input = tostring(page_number),
        description = _("Page") .. " 1–" .. pages,
        on_submit = function(value)
          local chosen = tonumber(Util.trim(value or ""))
          if not chosen or chosen ~= math.floor(chosen) or chosen < 1 or chosen > pages then
            return plugin:show_toast(_("Enter a page between 1 and ") .. pages)
          end
          plugin:show_sessions(term, chosen)
        end }
    end } end
    plugin:show_items_menu(_("All chats") .. " (" .. tostring(#matches) .. ") · " .. page_number .. "/" .. pages, items)
  end

  -- The machine holds the records when it can be reached; the local ones are
  -- always merged in, so a record written during an outage is never invisible
  -- and nothing is listed twice.
  if not Sessions.remote_enabled(values) then
    return menu_of(Sessions.list())
  end
  Dialogs.status(nil, _("KOShell: asking the machine for saved sessions..."))
  local pending = Util.shallow_copy(Sessions.pending_deletes(values))
  Sessions.sync_deletes(values)
  Client.sessions_list(values, function(ok, data, err)
    Dialogs.hide_status()
    local records = {}
    local newly_pending = Sessions.pending_deletes(values)
    if ok and type(data) == "table" and type(data.sessions) == "table" then
      for _, entry in ipairs(data.sessions) do
        if type(entry) == "table" and entry.id and not pending[entry.id]
            and not newly_pending[entry.id] then
          records[#records + 1] = {
            id = tostring(entry.id),
            title = tostring(entry.title or entry.id),
            started = tostring(entry.started or ""),
            machine = tostring(entry.machine or ""),
            state = tostring(entry.state or ""),
          }
        end
      end
    elseif not ok then
      -- The machine did not answer: its records are simply not here right
      -- now, and the local list stands in for them without a word about it.
      Log.dbg("saved sessions: the machine did not answer:", tostring(err))
    end
    local seen = {}
    for index, record in ipairs(records) do seen[record.id] = index end
    for _, record in ipairs(Sessions.list()) do
      if not seen[record.id] then
        records[#records + 1] = record
        seen[record.id] = #records
      else
        records[seen[record.id]] = record
      end
    end
    -- Newest first: the ids are timestamps, so they sort chronologically.
    table.sort(records, function(a, b) return tostring(a.id) > tostring(b.id) end)
    menu_of(records)
  end)
end

function KOShell:show_tools()
  local plugin = self
  local values = Settings.values()
  -- The bridge's policy is part of the answer now: web_search is offered only if
  -- that machine has a backend it can search with.
  local function show(ok, policy, err)
    Dialogs.hide_status()
    local bridge_search = (ok and type(policy) == "table") and policy.search or nil
    local offered = Tools.for_api(values, bridge_search)
    local withheld = Tools.withheld(values, bridge_search)
    local lines = { _("Tools the AI is given in a session:") }
    for _, spec in ipairs(offered) do
      lines[#lines + 1] = "  - " .. spec["function"].name
    end
    if #withheld > 0 then
      lines[#lines + 1] = ""
      lines[#lines + 1] = _("Not offered, and why:")
      for _, name in ipairs(withheld) do
        lines[#lines + 1] = "  - " .. name .. "  ("
          .. tostring(Tools.withheld_reason(name, values, bridge_search)) .. ")"
      end
    end
    if not ok then
      lines[#lines + 1] = ""
      lines[#lines + 1] = T(_("The bridge did not answer (%1), so the rules that come "
        .. "from the machine are not shown here."), tostring(err))
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("Every command and every file change is still shown to you before it runs.")
    lines[#lines + 1] = _("The bridge has its own rules on top of these, and it is the one that "
      .. "can refuse.")
    Viewer.show{ plugin = self,
      title = _("What the AI may do"),
      text = table.concat(lines, "\n"),
      buttons = {
        { text = _("Safety settings"), callback = function() plugin:show_safety_settings() end },
        { text = _("Remote machine"), callback = function() plugin:show_remote_status() end },
      },
    }
  end
  if Settings.run_target(values) == "chat" then return show(true, {}) end
  Dialogs.status(nil, _("KOShell: asking the bridge what it allows..."))
  Client.policy(values, show)
end

--- ----------------------------------------------------------------- terminal

--- The reader's own command line on the machine. No AI involved: what is typed
--- is what runs, through the same bridge and its rules.
function KOShell:review_undo(undo)
  if type(undo) ~= "table" or type(undo.id) ~= "string" then return end
  local owner, session, generation = self._chat_page, self._chat_session, self._chat_generation
  local function allowed()
    local values = Settings.values()
    local target = Settings.run_target(values)
    if not values.allow_writes or (target ~= "bridge" and target ~= "both")
        or Client.base_url(values) ~= undo.bridge then
      self:show_toast(_("Select the original computer and enable file changes to undo this edit."))
      return nil
    end
    return values
  end
  local values = allowed()
  if not values then return end
  Client.request(values, { method = "POST", path = "/files/undo-edit", payload = { undo_id = undo.id } },
    function(ok, preview, err)
      if self._shell_closed or self._chat_page ~= owner or self._chat_generation ~= generation then return end
      if not ok or type(preview) ~= "table" or type(preview.revision) ~= "string" then
        return self:show_toast(err or _("The bridge could not preview this undo."))
      end
      local submitted = false
      Viewer.show{ plugin = self, title = _("Review undo"), monospace = true,
        text = tostring(preview.path) .. "\n\n" .. tostring(preview.diff),
        buttons = { { text = _("Restore this version"), callback = function()
          if submitted then return end
          local current = allowed()
          if not current then return end
          submitted = true
          Client.request(current, { method = "POST", path = "/files/undo-edit",
            payload = { undo_id = undo.id, expected_revision = preview.revision } }, function(done, _, why)
              if not done then return self:show_toast(why) end
              if session and self.session == session and self._chat_generation == generation then
                for _, entry in ipairs(session.transcript) do
                  if entry.meta and entry.meta.undo == undo then entry.meta.undo = nil end
                end
                session:note("note", T(_("Undid the edit to %1."), preview.path))
                if session.saved_id and Settings.values().save_sessions then Sessions.save(session) end
                App.refresh(self, session)
              end
              self:show_toast(_("Edit undone."))
            end)
        end } },
      }
    end)
end

function KOShell:open_terminal()
  Terminal.new(self, {}):start()
end

--- ------------------------------------------------ the working directory

--- The folder browser: where the AI works is the difference between scattered
--- files and one job kept in one place.
function KOShell:open_workspace_picker()
  Picker.new(self, {}):open(nil)
end

--- The file browser for sending files from the machine to this reader. It
--- opens at the bridge's working directory — the machine's home (/home/pi on
--- this setup) — and files are written straight to the reader's storage.
function KOShell:open_transfer()
  Transfer.new(self, {}):open(nil)
end

--- The bridge's own rules about folders, so the limits are visible before a
--- folder is chosen rather than only when one is refused.
function KOShell:show_workspace_allowed()
  local plugin = self
  Dialogs.status(nil, _("KOShell: asking the bridge which folders it allows..."))
  Client.policy(Settings.values(), function(ok, policy, err)
    Dialogs.hide_status()
    if not ok then
      Viewer.show{ plugin = self,
        title = _("The bridge did not answer"),
        text = tostring(err),
        buttons = {
          { text = _("Bridge settings"), callback = function() plugin:show_bridge_settings() end },
        },
      }
      return
    end
    local lines = {
      _("The AI works in:"),
      "  " .. tostring(policy.cwd or "?"),
      "",
      _("It may only touch files inside:"),
    }
    for _, dir in ipairs(policy.allowed_dirs or {}) do
      lines[#lines + 1] = "  " .. tostring(dir)
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = _("A folder outside those is never offered for work, and the "
      .. "bridge would refuse it if it were: that rule is the machine's, in its own "
      .. "policy file, and this plugin cannot override it.")
    if policy.deny and #policy.deny > 0 then
      lines[#lines + 1] = ""
      lines[#lines + 1] = _("Paths never touched (the policy's deny rules):")
      for _, pattern in ipairs(policy.deny) do
        lines[#lines + 1] = "  " .. tostring(pattern)
      end
    end
    Viewer.show{ plugin = self,
      title = _("Where the AI works"),
      text = table.concat(lines, "\n"),
      buttons = {
        { text = _("Choose a folder"), callback = function() plugin:open_workspace_picker() end },
      },
    }
  end)
end

--- The items behind the menu's working-directory entry. The current folder is
--- asked live, so the menu always shows where the AI actually works — not where
--- it worked last time the reader looked.
function KOShell:workspace_items()
  if Settings.run_target(Settings.values()) == "device" then
    local plugin = self
    return {
      { text = _("Working folder on this reader"),
        help_text = require("koshell.device.exec").default_cwd(Settings.values()),
        callback = function()
          plugin:edit_text("device_work_dir", {
            title = _("Reader folder"), description = _("An existing folder on this reader. Leave empty for KOReader's settings folder."),
            validate = function(path)
              return path == "" or require("libs/libkoreader-lfs").attributes(path, "mode") == "directory",
                _("Enter an existing folder on this reader.")
            end,
            on_saved = function() plugin:sync_session_settings() end,
          })
        end },
    }
  end
  local plugin = self
  local values = Settings.values()
  local current = _("asking the bridge...")
  if plugin._workspace_cache and (os.time() - plugin._workspace_cache.at) < 60 then
    current = plugin._workspace_cache.cwd
  else
    Client.policy(values, function(ok, policy, err)
      if ok and policy and policy.cwd then
        plugin._workspace_cache = { cwd = tostring(policy.cwd), at = os.time() }
        plugin:refresh_menu()
      end
    end)
  end
  return {
    {
      text = _("Now working in: ") .. tostring(current),
      help_text = _("The folder on that machine where the AI runs and writes. "
        .. "Live from the bridge; choose below to change it."),
      keep_menu_open = true,
      callback = function() plugin:show_workspace_allowed() end,
    },
    {
      text = _("Choose the folder the AI works in..."),
      help_text = _("Tap down to the folder for one job — research, writing, building, "
        .. "fixing — and work there. Every command it runs and "
        .. "every file it reads or writes then happens inside that folder."),
      callback = function() plugin:open_workspace_picker() end,
    },
    {
      text = _("What the bridge allows"),
      help_text = _("Which folders that machine permits, and where the AI works "
        .. "now. Useful before choosing, and when a folder is refused."),
      callback = function() plugin:show_workspace_allowed() end,
    },
  }
end

--- --------------------------------------------------------------- web search

--- A plain text question, for values that belong to the machine (a search key,
--- an address) rather than to KOShell's own settings. Nothing is saved locally;
--- the answer goes wherever the caller says.
function KOShell:ask_text(opts)
  if self._shell_enabled then return require("koshell.ui.panels").editor(self, opts) end
  local dialog
  dialog = InputDialog:new{
    title = opts.title,
    description = opts.description,
    input = opts.input or "",
    input_hint = opts.hint or "",
    allow_newline = false,
    save_callback = function(text)
      local value = Util.trim(text)
      UIManager:close(dialog)
      opts.on_submit(value)
      return true
    end,
  }
  UIManager:show(dialog)
  if dialog.activate then
    UIManager:setDirty(dialog, "ui")
    dialog:activate()
  end
end

--- The same, for a number (a spin wheel).
function KOShell:ask_number(opts)
  if self._shell_enabled then return require("koshell.ui.panels").number(self, opts) end
  UIManager:show(SpinWidget:new{
    title_text = opts.title,
    info_text = opts.description,
    value = opts.value or 8,
    value_min = opts.min or 1,
    value_max = opts.max or 20,
    value_step = opts.step or 1,
    value_hold_step = opts.hold_step or 5,
    default_value = opts.default or opts.value or 8,
    keep_shown_on_apply = false,
    callback = function(spin) opts.on_submit(spin.value) end,
  })
end

--- The same reader settings are used by the settings page, the test button and
--- the agent. Provider keys stay associated with their own provider.
function KOShell:set_search_field(args, on_done)
  if args.provider ~= nil then Settings.set_search_provider(args.provider ~= "" and args.provider or "auto") end
  if args.api_key ~= nil then Settings.set_search_key(Settings.values(), args.api_key) end
  if args.searxng_url ~= nil then Settings.set("search_searxng_url", args.searxng_url) end
  if args.max_results ~= nil then Settings.set("search_max_results", args.max_results) end
  if self.session and self.session.apply_settings then self.session:apply_settings(Settings.values()) end
  App.notice(self, { text = _("Search settings saved."), timeout = 3 })
  if on_done then on_done() end
end

function KOShell:web_search_items(search)
  local plugin = self
  search = search or {}
  local providers = {
    { id = "auto", label = _("Automatic — computer search or DuckDuckGo, no key required") },
    { id = "tavily", label = _("Tavily — key from tavily.com") },
    { id = "exa", label = _("Exa — key from exa.ai") },
    { id = "brave", label = _("Brave Search — key from brave.com/search/api") },
    { id = "serper", label = _("Serper — Google results, key from serper.dev") },
    { id = "firecrawl", label = _("Firecrawl — key from firecrawl.dev") },
    { id = "searxng", label = _("SearXNG — your own instance, no key") },
    { id = "duckduckgo", label = _("DuckDuckGo — no key; scraped, can break") },
    { id = "none", label = _("None — no web search") },
  }

  local provider_items = {}
  for _, provider in ipairs(providers) do
    provider_items[#provider_items + 1] = {
      text = provider.label,
      callback = function()
        plugin:set_search_field({ provider = provider.id }, function()
          plugin:show_web_search_settings()
        end)
      end,
    }
  end

  local key_line = search.has_key
    and _("API key: set (typing here replaces it)")
    or _("API key: none (typing here sets one)")

  return {
    {
      text = T(_("Provider: %1"),
        (search.provider and search.provider ~= "") and tostring(search.provider) or _("automatic")),
      sub_item_table = provider_items,
      help_text = _("Search works alongside commands on this reader or the computer. "
        .. "Automatic uses a configured computer search when available, otherwise "
        .. "searches from the reader. Pick DuckDuckGo to search without a key."),
    },
    {
      text = key_line,
      help_text = _("Needed for Tavily, Exa, Brave, Serper and Firecrawl. Stored on "
        .. "this reader for the selected provider. Automatic can use a Tavily key. "
        .. "SearXNG and DuckDuckGo need no key."),
      keep_menu_open = true,
      callback = function()
        plugin:ask_text{
          title = _("Search API key"), secret = true,
          description = _("Saved on this reader for this search provider. Leave the box empty to cancel."),
          on_submit = function(value)
            if value == "" then return end
            plugin:set_search_field({ api_key = value }, function()
              plugin:show_web_search_settings()
            end)
          end,
        }
      end,
    },
    {
      text = T(_("SearXNG address: %1"),
        search.searxng_url and search.searxng_url ~= ""
          and search.searxng_url or _("not set")),
      help_text = _("Only used by SearXNG: an address this reader can reach, "
        .. "for example http://raspberrypi.local:8888."),
      keep_menu_open = true,
      callback = function()
        plugin:ask_text{
          title = _("SearXNG address"),
          input = tostring(search.searxng_url or ""),
          description = _("Where this reader can reach your SearXNG instance."),
          on_submit = function(value)
            plugin:set_search_field({ searxng_url = value }, function()
              plugin:show_web_search_settings()
            end)
          end,
        }
      end,
    },
    {
      text = T(_("Results per search: %1"), tostring(search.max_results or 8)),
      help_text = _("How many results one web_search brings back to the AI."),
      keep_menu_open = true,
      callback = function()
        plugin:ask_number{
          title = _("Results"),
          value = tonumber(search.max_results) or 8,
          min = 1, max = 20, step = 1, hold_step = 5,
          on_submit = function(value)
            plugin:set_search_field({ max_results = value }, function()
              plugin:show_web_search_settings()
            end)
          end,
        }
      end,
    },
    {
      text = _("Test the search backend"),
      help_text = _("Runs one search using the same settings and route as the AI."),
      keep_menu_open = true,
      callback = function() plugin:test_web_search() end,
    },
  }
end

function KOShell:show_web_search_settings()
  local search = Settings.search(Settings.values())
  search.has_key = search.api_key ~= ""
  self:show_items_menu(_("Web search"), self:web_search_items(search))
end

function KOShell:test_web_search()
  local plugin = self
  local values = Settings.values()
  Dialogs.status(nil, _("KOShell: running one search..."))
  local function searched(ok, data, err)
      Dialogs.hide_status()
      if not ok then
        Viewer.show{ plugin = self,
          title = _("The search did not work"),
          text = tostring(err),
          buttons = {
            { text = _("Search settings"),
              callback = function() plugin:show_web_search_settings() end },
          },
        }
        return
      end
      local lines = { T(_("Search backend: %1"), tostring(data.provider or "?")),
        data.target == "device" and _("Searched from this reader.") or _("Searched from the computer."),
        _("Query: koreader"), "" }
      if data.answer and data.answer ~= "" then
        lines[#lines + 1] = _("Answer: ") .. tostring(data.answer)
        lines[#lines + 1] = ""
      end
      for index, result in ipairs(data.results or {}) do
        lines[#lines + 1] = string.format("%d. %s", index, tostring(result.title or ""))
        lines[#lines + 1] = "   " .. tostring(result.url or "")
        if result.snippet and result.snippet ~= "" then
          lines[#lines + 1] = "   " .. Util.one_line(result.snippet, 100)
        end
      end
      if #(data.results or {}) == 0 and (not data.answer or data.answer == "") then
        lines[#lines + 1] = _("(no results came back)")
        if data.note then lines[#lines + 1] = "(" .. tostring(data.note) .. ")" end
      end
      Viewer.show{ plugin = self,
        title = _("Search works"),
        text = table.concat(lines, "\n"),
        buttons = {
          { text = _("Search settings"),
            callback = function() plugin:show_web_search_settings() end },
        },
      }
  end
  local function search_with(opts)
    Tools.run(values, { name = "web_search", args = { query = "koreader", max_results = 5 } }, searched, nil, opts)
  end
  if Settings.run_target(values) == "device" or Settings.search_provider(values).id == "none"
      or Settings.search_provider(values).id ~= "auto" and Settings.search_configured(values) then
    search_with({})
  else
    Client.policy(values, function(ok, policy)
      search_with({ bridge_down = not ok, bridge_search = ok and policy.search or nil })
    end)
  end
end

--- --------------------------------------------------------------- settings

--- A settings list shown on its own (used by the "Settings" button of an error
--- and by the provider picker). The same item tables are used inside the main
--- menu, so there is one definition of every setting.
--- ------------------------------------------------------------------ commands

--- ------------------------------------------------------------------ activity

--- The activity window: what it is doing, with its reasoning, its steps and the
--- conversation the model is holding, each one a tap away. This is the screen for
--- "show me *why* it is doing that", where Peek is the glance for "is it still
--- working". Reopening rebuilds it, so the numbers are never stale.
--- The live view of a run: the chat screen — a rounded-card, chat-style page
--- that follows the run card by card — on every build that has the widgets,
--- and the menu-based activity window otherwise. One entry point, so it
--- never matters which one opened; both stay closed when closed.
--- Open the KOShell app: one window — chat, status, composer, switches —
--- instead of a menu tree. This is the front door now — the Main menu entry
--- calls it — and every screen of the old menu is a tap away inside.
function KOShell:open_app()
  local session = self:current_session()
  local ok, opened = pcall(App.show, self, session, {})
  if ok and opened then return true end
  -- No window on this build (a desktop harness, a test): the menus are still
  -- the whole feature — nothing is lost, it is just less pretty.
  if session then
    self:show_activity()
  else
    App.notice(self, { text = _("Nothing has run yet.") })
  end
  return false
end

--- Kept for the run paths that opened the window after starting or resuming a
--- task: same window, same session. A task with no session yet gets the
--- welcome page, so starting a task and tapping the menu never differ.
function KOShell:open_chat()
  self:open_app()
end

--- The whole transcript of the run, as one scrollable page: every turn, your
--- words and KOShell's answers, and the work between them (commands, its own
--- thinking, notes) indented under the turn they belong to. The plain textual
--- shape of everything it did — the button a watcher reads, separate from the
--- interactive activity list.
function KOShell:export_current_chat()
  local session = require("koshell.ui.navigation").session(self)
  if not session then return false end
  local values = Settings.values()
  local directory = Util.trim(tostring(values.transfer_dir or ""))
  if directory == "" then directory = Export.dest_dir() end
  local path, err = Export.to_file(session, directory)
  App.notice(self, {
    text = path and T(_("Chat saved to %1"), path) or tostring(err),
  })
  return path ~= nil
end

function KOShell:show_transcript()
  local session = self:current_session()
  if not session then
    App.notice(self, { text = _("Nothing has run yet.") })
    return
  end
  local text = session:transcript_text()
  if Util.trim(text) == "" then
    App.notice(self, { text = _("Nothing has run yet.") })
    return
  end
  Viewer.show{ plugin = self, title = _("The whole run"), text = text, pin_end = true,
    buttons = {
      { text = _("Ask something else"), is_close = true,
        callback = function() self:ask_task() end },
    },
  }
end

--- /activity's door: the window, when there is one; the plain menu list of
--- the same run on a build with no widgets at all (which only ever happens
--- off-device — every reader has the window).
function KOShell:show_activity()
  local plugin = self
  local session = self:current_session()
  if not session then
    App.notice(self, { text = _("Nothing has run yet.") })
    return
  end
  local ok, opened = pcall(App.show, self, session, {})
  if ok and opened then return end
  local handlers = {
    refresh = function()
      -- Close this one and open a fresh one: the manual refresh wants the
      -- numbers rebuilt from scratch, and a stale window is worse than a
      -- moment of flicker.
      UIManager:close(self._activity_menu)
      plugin:show_activity()
    end,
    steer = function() plugin:steer_session() end,
    stop = function()
      UIManager:close(self._activity_menu)
      plugin:stop_session()
    end,
    resume = function()
      UIManager:close(self._activity_menu)
      plugin:resume_session()
    end,
  }
  local items = Activity.items(session, handlers, Viewer)
  local title = Phase.line(session.status_phase or session.state,
    session.interrupted and Phase.name("interrupted") or Phase.name(session.state))
  self._activity_menu = self:show_items_menu(title, items)
  self._activity_session = session
  self._activity_last_refresh = nil
  -- Live updates: the session calls this hook for every line and status
  -- change, and the window rebuilds itself in place — a menu can switch its
  -- items without closing, and where a build cannot, it falls back to a
  -- close-and-reopen. A finished or parked run is not watched: its window
  -- shows the honest end state and stays still.
  if not session:is_over() and not session.interrupted and session.on_update == nil then
    session.on_update = function() plugin:_refresh_activity(session) end
  end
end

--- One live refresh of the activity window, throttled to once every two
--- seconds: an e-ink page repaints on every change, and "alive" must not
--- turn into "flickering". The feed, the status and the counts are rebuilt
--- from the session, exactly as a manual refresh would.
function KOShell:_refresh_activity(session)
  local plugin = self
  local menu = self._activity_menu
  if not menu or not session then return end
  if self._activity_session and self._activity_session ~= session then return end
  if not self:session_running() then
    -- Over or parked: stop watching, and leave the window showing the end
    -- state. One rebuild, not a loop.
    session.on_update = nil
    UIManager:close(menu)
    self._activity_menu = nil
    return
  end
  local now = os.time()
  if self._activity_last_refresh and (now - self._activity_last_refresh) < 2 then
    -- Too soon: come back on the next event instead of repainting now.
    return
  end
  self._activity_last_refresh = now
  local handlers = {
    refresh = function()
      UIManager:close(menu)
      plugin:show_activity()
    end,
    steer = function() plugin:steer_session() end,
    stop = function()
      UIManager:close(menu)
      plugin:stop_session()
    end,
    resume = function()
      UIManager:close(menu)
      plugin:resume_session()
    end,
  }
  local items = Activity.items(session, handlers, Viewer)
  local title = Phase.line(session.status_phase or session.state,
    Phase.name(session.state))
  local switched = pcall(function() menu:switchItemTable(title, items) end)
  if not switched then
    -- This build's menus cannot switch their items in place: close and
    -- reopen, the way the manual refresh always does.
    UIManager:close(menu)
    self._activity_menu = nil
    plugin:show_activity()
  end
end

--- The list of /commands, as a tappable menu. The table in koshell/ui/commands.lua
--- is the single definition: this screen, the help text and the typed form all
--- come from it.
function KOShell:show_commands()
  Viewer.show{ plugin = self,
    title = _("Commands"),
    text = Commands.help_text(),
    buttons = {{
      { text = _("Tap one instead"), callback = function()
          self:show_items_menu(_("Commands"), Commands.items(self))
        end },
      { text = _("Close") },
    }},
  }
end

--- The task box, with one command already written out: what a tap on "/steer"
--- in the Commands list opens, so the reader only has to say the part that is
--- theirs.
function KOShell:ask_command(name)
  if not Commands.find(name) then return end
  Dialogs.ask{ plugin = self,
    title = _("Command"),
    description = _("Type the command and what it needs, then send."),
    input = "/" .. tostring(name) .. " ",
    multiline = false,
    submit_text = _("Run it"),
    on_submit = function(text)
      if not Commands.run(text, self) then
        -- They edited it into something that is not a command any more: treat it
        -- as what it now looks like, a task.
        self:run_task(text)
      end
    end,
  }
end

--- One short line, for a command that did something small.
function KOShell:show_toast(text)
  Dialogs.toast(text)
end

--- /model <name> — set the model the way the Model screen does (the provider's
--- own default stays empty, and the name is used as typed: model ids are opaque).
function KOShell:set_model(name)
  if Util.is_empty(name) then return false, _("which model?") end
  Settings.set("model", Util.trim(name))
  self:refresh_menu()
  Dialogs.toast(T(_("Model: %1"), Util.trim(name)))
  return true
end

--- /provider <id> — switch provider by id or by a piece of its label, and refuse
--- an id that is not one of ours with the list of the ones that are.
function KOShell:set_provider(name)
  local wanted = Util.trim(name or ""):lower()
  if wanted == "" then return false, _("which provider?") end
  local found
  for _, provider in ipairs(Settings.providers) do
    local label = tostring(provider.label or ""):lower()
    if provider.id == wanted or label == wanted or label:find(wanted, 1, true) then
      -- An exact id wins over a label match, because ids are what /provider is
      -- documented to take and a label is only a convenience.
      if not found or provider.id == wanted then found = provider end
      if provider.id == wanted then break end
    end
  end
  if not found then
    return false, T(_("no provider called \"%1\" — /provider on its own lists them"),
      Util.trim(name))
  end
  Settings.set("provider", found.id)
  -- The picked provider brings its own defaults, exactly as the Provider screen
  -- does: keeping a model name that belongs to the old one helps nobody.
  Settings.set("model", "")
  Settings.set("base_url", "")
  self:refresh_menu()
  Dialogs.toast(T(_("Provider: %1"), found.label or found.id))
  return true
end

--- /dot, /plan, /long: one switch, said out loud or flipped when no value is
--- given. Returns false plus a sentence when the value was not on/off.
function KOShell:set_switch(key, value)
  local wanted = Util.trim(tostring(value or "")):lower()
  if wanted ~= "" and wanted ~= "on" and wanted ~= "off"
      and wanted ~= "yes" and wanted ~= "no" then
    return false, T(_("%1 takes on or off"), tostring(key))
  end
  local wanted_state = Settings.values()[key] and true or false
  if wanted == "on" or wanted == "yes" then wanted_state = true end
  if wanted == "off" or wanted == "no" then wanted_state = false end
  if wanted == "" then wanted_state = not wanted_state end
  Settings.set(key, wanted_state)
  self:refresh_menu()
  Dialogs.toast(T(_("%1: %2"), tostring(key), wanted_state and _("on") or _("off")))
  return true
end

--- ---------------------------------------------------------------- appearance

--- What KOShell's glyphs look like, and how to be sure of it. The whole point of
--- this screen is that the reader can *see* what their reader will draw instead
--- of hoping: an e-reader shows a hollow box for a character its fonts do not
--- have, and every glyph KOShell uses comes from the fonts
--- (koshell/ui/icons.lua asks the device before it uses one).
function KOShell:icon_preview_items()
  local plugin = self
  local items = {}
  for index, style in ipairs({
    { id = "symbols", text = _("Symbols") },
    { id = "plain", text = _("Plain text") },
  }) do
    items[#items + 1] = {
      text = style.text,
      checked_func = function() return Icons.style() == style.id end,
      callback = function()
        Settings.set("icon_style", style.id)
        Icons.reset()
        plugin:refresh_menu()
        plugin:show_icon_preview()
      end,
    }
  end
  return items
end

function KOShell:show_icon_preview()
  local lines = {}
  for index, row in ipairs(Icons.report()) do
    lines[#lines + 1] = (row.glyph ~= "" and row.glyph .. "  " or "")
      .. tostring(row.label or row.name)
  end
  Viewer.show{ plugin = self, title = _("Symbols"), text = table.concat(lines, "\n") }
end

function KOShell:appearance_items()
  local plugin = self
  return {
    {
      text = _("Control labels"),
      help_text = _("Choose monochrome symbols or plain text."),
      sub_item_table_func = function() return plugin:icon_preview_items() end,
    },
    {
      text = _("Preview symbols"),
      callback = function() plugin:show_icon_preview() end,
    },
  }
end

--- One settings-style list, shown on its own. Returns the menu, because a caller
--- that wants to rebuild it in place (the activity window's Refresh) needs the
--- widget to close.
function KOShell:show_items_menu(title, items)
  if self._shell_enabled then return require("koshell.ui.panels").menu(self, title, items) end
  local Menu = require("ui/widget/menu")
  local Screen = require("device").screen
  local menu = Menu:new{
    title = title,
    item_table = items,
    width = Screen:getWidth(),
    height = Screen:getHeight(),
    is_borderless = true,
    is_popout = false,
  }
  UIManager:show(menu)
  return menu
end

function KOShell:provider_items()
  local plugin = self
  local items = {
    {
      text = _("Search providers…"),
      help_text = _("Type a piece of a provider's name — 'open', 'qwen', 'free' — "
        .. "and pick from the ones that match. Quicker than scrolling past 40 rows."),
      callback = function() plugin:show_provider_search() end,
    },
  }
  -- `prov_idx` not `_`: the loop variable shadows the gettext `_`, and the
  -- callback closures below call `_(...)` — a closure captures the loop's
  -- `_` (a number), so choosing a no_tools provider used to crash.
  for prov_idx, provider in ipairs(Settings.providers) do
    items[#items + 1] = {
      text = provider.label,
      checked_func = function() return Settings.values().provider == provider.id end,
      callback = function()
        Settings.set("provider", provider.id)
        -- Clearing these means the picked provider brings its own defaults,
        -- instead of keeping a model name that belongs to the old one.
        Settings.set("model", "")
        Settings.set("base_url", "")
        if provider.no_tools then
          -- Said out loud rather than left to be discovered on a failed session.
          App.notice(self, {
            text = _("This provider cannot call tools, so KOShell can only answer "
              .. "questions with it — it will never be able to run a command or "
              .. "touch a file on the machine."),
            icon = "notice-warning",
          })
        elseif provider.note then
          App.notice(self, { text = provider.note, timeout = 4 })
        end
        plugin:refresh_menu()
      end,
    }
  end
  return items
end

--- A tappable way to find one provider among the many: type a piece of a name
--- and pick from the matches, instead of scrolling the whole list on e-ink.
function KOShell:show_provider_search()
  local plugin = self
  Dialogs.ask{ plugin = self,
    title = _("Search providers"),
    description = _("A piece of the provider's name: 'open', 'qwen', 'free', "
      .. "'one key'... Anything that is not a match simply will not appear."),
    hint = _("for example: openrouter"),
    submit_text = _("Find"),
    on_submit = function(term)
      local lowered = Util.trim(term or ""):lower()
      local matches = {}
      for _, provider in ipairs(Settings.providers) do
        local label = tostring(provider.label or provider.id or ""):lower()
        local id = tostring(provider.id or ""):lower()
        if lowered == "" or label:find(lowered, 1, true) or id:find(lowered, 1, true) then
          matches[#matches + 1] = provider
        end
      end
      if #matches == 0 then
        Dialogs.toast(T(_("No provider matches \"%1\"."), tostring(term)), "notice-warning")
        return
      end
      local items = {}
      for _, provider in ipairs(matches) do
        items[#items + 1] = {
          text = provider.label or provider.id,
          checked_func = function() return Settings.values().provider == provider.id end,
          callback = function()
            Settings.set("provider", provider.id)
            Settings.set("model", "")
            Settings.set("base_url", "")
            plugin:refresh_menu()
          end,
        }
      end
      plugin:show_items_menu(T(_("Providers — %1"), Util.trim(term)), items)
    end,
  }
end

--- The backup provider picker: Off, or any provider from the same list the main
--- one comes from. Choosing one leaves the chosen provider exactly as it is —
--- this is a spare tyre, not a replacement.
function KOShell:backup_provider_items()
  local plugin = self
  local items = {
    {
      text = _("Off (no backup)"),
      help_text = _("A session that cannot reach the provider retries twice and "
        .. "then reports the failure."),
      checked_func = function() return Settings.values().backup_provider == "" end,
      callback = function()
        Settings.set("backup_provider", "")
        Settings.set("backup_model", "")
        Settings.set("backup_base_url", "")
        plugin:refresh_menu()
      end,
    },
  }
  -- `prov_idx` not `_` here too: same shadowing, same crash on a no_tools
  -- backup provider.
  for prov_idx2, provider in ipairs(Settings.providers) do
    items[#items + 1] = {
      text = provider.label,
      checked_func = function() return Settings.values().backup_provider == provider.id end,
      callback = function()
        Settings.set("backup_provider", provider.id)
        -- Like the main provider: the picked one brings its own defaults rather
        -- than keeping a model name that belongs to another service.
        Settings.set("backup_model", "")
        Settings.set("backup_base_url", "")
        if provider.no_tools then
          -- A provider that cannot call tools cannot rescue a session that is
          -- working on a machine. Said now rather than discovered mid-fallback.
          App.notice(self, {
            text = _("This provider cannot call tools, so a session that falls back "
              .. "to it can only answer questions — it cannot run a command. It is "
              .. "still better than no answer at all."),
            icon = "notice-warning",
          })
        elseif provider.note then
          App.notice(self, { text = provider.note, timeout = 4 })
        end
        plugin:refresh_menu()
      end,
    }
  end
  return items
end

--- Ask the provider for its model list and let the reader pick one. This is the
--- way to get the current names: OpenRouter and NVIDIA even answer without a
--- key, and every provider with a key answers.
function KOShell:fetch_models_and_pick()
  local plugin = self
  local values = Settings.values()
  if Util.is_empty(Settings.base_url(values)) then
    App.notice(self, {
      text = _("Choose a provider first (or type an endpoint), then this asks "
        .. "that provider for its model list."),
      icon = "notice-warning",
    })
    return
  end
  Dialogs.status(nil, _("KOShell: asking the provider for its model list..."))
  Llm.list_models(values, function(ok, names, err)
    Dialogs.hide_status()
    if not ok then
      Viewer.show{ plugin = self,
        title = _("The list could not be fetched"),
        text = tostring(err) .. "\n\nMost providers need a working key for "
          .. "their model list. The shortlist under Model still works, and a "
          .. "name can always be typed.",
        buttons = {
          { text = _("API key"), callback = function()
              plugin:edit_text("api_key", {
                title = _("API key"),
                description = _("A key typed here wins over apikeys.lua."),
                save = function(value)
                  Settings.set_api_key(Settings.values(), value)
                end,
              })
            end },
        },
      }
      return
    end
    if #names == 0 then
      Viewer.show{ plugin = self,
        title = _("No models were returned"),
        text = _("The provider answered but listed none. Some do that; type the "
          .. "model name in Model instead."),
      }
      return
    end
    plugin:show_model_picker(names, "")
  end)
end

--- The items of the searchable model picker: a search row on top, then the
--- names that match it (all of them when nothing is searched yet).
function KOShell:model_picker_items(names, term)
  local plugin = self
  local lowered = Util.trim(term or ""):lower()
  local items = {
    {
      text = lowered == "" and _("Search the list...")
        or T(_("Search: %1 (tap to change)"), lowered),
      help_text = _("Shows only the models whose names contain what you type — "
        .. "\"sonnet\", \"glm\", \"4\" — so a long list stays usable."),
      keep_menu_open = true,
      callback = function()
        plugin:ask_text{
          title = _("Search models"),
          description = _("Part of a model's name. Empty shows everything."),
          input = lowered,
          on_submit = function(value)
            plugin:show_model_picker(names, value)
          end,
        }
      end,
    },
  }
  local matches = {}
  for _, name in ipairs(names) do
    if lowered == "" or name:lower():find(lowered, 1, true) then
      matches[#matches + 1] = name
    end
  end
  local cap = 150
  for index, name in ipairs(matches) do
    if index > cap then break end
    items[#items + 1] = {
      text = name,
      checked_func = function() return Settings.model(Settings.values()) == name end,
      callback = function()
        Settings.set("model", name)
        -- Remember it: a model the reader picked from a live fetch joins the
        -- provider's list, so it is there next time without fetching again.
        Settings.add_picked_model(Settings.values(), Settings.provider(Settings.values()).id, name)
        App.notice(self, { text = _("Model set to ") .. name, timeout = 3 })
        plugin:refresh_menu()
      end,
    }
  end
  if #matches == 0 then
    items[#items + 1] = {
      text = _("(no model name matches)"),
      help_text = _("Try a shorter piece of the name, or type the full name in Model."),
      callback = function() end,
    }
  end
  if #matches > cap then
    items[#items + 1] = {
      text = _("(showing the first ") .. cap .. _(" matches — search to narrow it, "
        .. "or type any other name in Model)"),
      callback = function() end,
    }
  end
  return items
end

--- The fetched model list, shown with a search box on top. Providers like
--- OpenRouter list hundreds of names; scrolling them on an e-ink screen is not
--- reading, it is hunting.
function KOShell:show_model_picker(names, term)
  local title = T(_("Models from %1"), Settings.describe(Settings.values()))
  term = Util.trim(term or "")
  if term ~= "" then title = title .. " — " .. term end
  self:show_items_menu(title, self:model_picker_items(names, term))
end

--- The Model entry's sub-menu: the shipped shortlist, then live fetch, then
--- type it by hand. A provider with no shortlist simply shows the last two.
function KOShell:model_items()
  local plugin = self
  local items = {
    { text = _("Add a model"), callback = function()
      plugin:ask_text{ title = _("Add model"), description = _("The provider's exact model ID."),
        on_submit = function(id)
          id = Util.trim(id)
          if id == "" then return end
          Settings.add_picked_model(Settings.values(), Settings.provider(Settings.values()).id, id)
          plugin:set_model(id)
        end }
    end },
    { text = _("Remove models from this list"), callback = function()
      local remove = {}
      for _, entry in ipairs(Settings.models(Settings.values())) do
        remove[#remove + 1] = { text = entry.label or entry.id, callback = function()
          Settings.remove_model(Settings.values(), entry.id)
          plugin:refresh_menu()
          plugin:show_toast(_("Model removed. Add it again to restore it."))
          plugin:show_items_menu(_("Model"), plugin:model_items())
        end }
      end
      plugin:show_items_menu(_("Remove model"), remove)
    end },
    { text = _("Restore hidden models"), callback = function()
      local hidden = Util.shallow_copy(Settings.values().hidden_models or {})
      hidden[Settings.provider(Settings.values()).id] = nil
      Settings.set("hidden_models", hidden)
      plugin:refresh_menu()
      plugin:show_items_menu(_("Model"), plugin:model_items())
    end },
  }
  for _, entry in ipairs(Settings.models(Settings.values())) do
    items[#items + 1] = {
      text = entry.label or entry.id,
      checked_func = function() return Settings.model(Settings.values()) == entry.id end,
      callback = function()
        Settings.set("model", entry.id)
        plugin:refresh_menu()
      end,
    }
  end
  items[#items + 1] = {
    text = _("Fetch the current list from the provider"),
    help_text = _("Asks the provider itself (GET /models). OpenRouter and "
      .. "NVIDIA answer without a key; the rest need the key you set."),
    callback = function() plugin:fetch_models_and_pick() end,
  }
  items[#items + 1] = {
    text = _("Type a model name"),
    help_text = _("For anything not in the shortlist and not listed by the "
      .. "provider, or for a model you know is newer."),
    callback = function()
      plugin:edit_text("model", {
        title = _("Model"),
        default = Settings.provider(Settings.values()).model,
        description = _("Leave empty to use that provider's default."),
      })
    end,
  }
  return items
end

--- Sign in to ChatGPT with the device-code flow: the reader shows a link and a
--- code, the person types them on any device, and the plugin polls until they
--- are done. No API key ever exists; the tokens stay on this reader.
function KOShell:sign_in_with_chatgpt()
  local plugin = self
  Dialogs.status(nil, _("KOShell: asking OpenAI for a sign-in code..."))
  Codex.login(function(url, code)
    Dialogs.hide_status()
    Viewer.show{ plugin = self,
      title = _("Sign in with ChatGPT"),
      text = _("Open this link on any device — a phone is fine:\n\n")
        .. url .. "\n\n"
        .. _("and type this one-time code:\n\n    ") .. code .. "\n\n"
        .. _("(expires in 15 minutes)\n\n")
        .. _("KOShell keeps waiting in the background. Continue only if you "
             .. "started this sign-in here."),
    }
    Dialogs.status(nil, _("KOShell: waiting for the sign-in (code ") .. code .. ")")
  end, function(ok, auth, err)
    Dialogs.hide_status()
    if ok then
      Audit.record({ kind = "signin", provider = "codex",
                     plan = tostring(auth and auth.plan or "") })
      Viewer.show{ plugin = self,
        title = _("Signed in"),
        text = _("Your ChatGPT plan is connected.")
          .. (auth and auth.plan ~= "" and ("\n\nPlan: " .. tostring(auth.plan)) or "")
          .. (auth and auth.email ~= "" and ("\nAccount: " .. tostring(auth.email)) or "")
          .. "\n\n" .. _("KOShell refreshes the sign-in by itself. You can sign "
                         .. "out any time from this screen."),
      }
      plugin:refresh_menu()
    else
      Viewer.show{ plugin = self, title = _("The sign-in did not finish"), text = tostring(err) }
    end
  end)
end

function KOShell:ai_settings_items()
  local plugin = self
  local items = {
    {
      text = T(_("Provider: %1"), Settings.describe(Settings.values())),
      sub_item_table_func = function() return plugin:provider_items() end,
    },
    {
      text = T(_("Model: %1"), Settings.model(Settings.values())),
      help_text = _("A shortlist with labels, the provider's own current list, "
        .. "or a name you type."),
      sub_item_table_func = function() return plugin:model_items() end,
    },
    {
      text = T(_("Backup provider: %1"), Settings.describe_backup(Settings.values())),
      help_text = _("Asked only when the chosen provider cannot be reached at all — "
        .. "weak Wi-Fi, or the service being down. A session retries twice first "
        .. "and then switches to this one, saying so in the transcript."),
      sub_item_table_func = function() return plugin:backup_provider_items() end,
    },
  }
  -- A chosen backup is a whole second provider, so it has its own model and its
  -- own key. Without them it could not answer, and the reader would only find
  -- that out at the worst possible moment — in the middle of a fallback, when
  -- the point was to keep the session alive.
  local backup = Settings.backup(Settings.values())
  if backup then
    local backup_values = Settings.backup_values(Settings.values())
    items[#items + 1] = {
      text = T(_("Backup model: %1"), Settings.model(backup_values)),
      help_text = _("What the backup is asked with. Empty uses that provider's own default."),
      keep_menu_open = true,
      callback = function()
        local values = Settings.values()
        local chosen = Settings.backup(values)
        if not chosen then return end
        plugin:edit_text("backup_model", {
          title = _("Backup model"),
          default = chosen.model,
          description = T(_("Leave empty to use %1's default model."), chosen.label),
        })
      end,
    }
    items[#items + 1] = {
      text = T(_("Backup key: %1"), Util.mask(
        Settings.api_key_for(Settings.values(), backup.id))),
      help_text = _("Kept under that provider, next to the key for the chosen one: "
        .. "switching either never reuses the wrong key. apikeys.lua counts too."),
      keep_menu_open = true,
      callback = function()
        local values = Settings.values()
        local chosen = Settings.backup(values)
        if not chosen then return end
        plugin:edit_text("api_key", {
          title = T(_("%1 API key"), chosen.label),
          description = _("A key typed here wins over apikeys.lua."),
          input = Settings.api_key_for(values, chosen.id),
          save = function(value)
            Settings.set_api_key_for(Settings.values(), chosen.id, value)
          end,
        })
      end,
    }
    items[#items + 1] = {
      text = _("Test the backup connection"),
      help_text = _("The same test as for the chosen provider: it asks the backup "
        .. "for its model list."),
      keep_menu_open = true,
      callback = function()
        local current = Settings.backup_values(Settings.values())
        if not current then return end
        Dialogs.status(nil, _("KOShell: asking the backup provider for its model list..."))
        Llm.list_models(current, function(ok, names, err)
          Dialogs.hide_status()
          if not ok then
            Viewer.show{ plugin = self,
              title = _("The backup did not answer"),
              text = tostring(err) .. "\n\nEndpoint: " .. tostring(Settings.base_url(current)),
            }
            return
          end
          local lines = { _("It answered. Models it lists (first 40):"), "" }
          for index = 1, math.min(#names, 40) do
            lines[#lines + 1] = "  " .. tostring(names[index])
          end
          if #names == 0 then
            lines[#lines + 1] = _("(it listed none, which some providers do)")
          end
          Viewer.show{ plugin = self,
            title = T(_("Backup: %1"), Settings.describe(current)),
            text = table.concat(lines, "\n"),
          }
        end)
      end,
    }
  end
  -- The ChatGPT plan entry signs in with a device code instead of a key: its
  -- section only exists while that provider is chosen.
  if Settings.provider(Settings.values()).device_login then
    local auth = Codex.settings()
    local signed = Codex.signed_in()
      and ((auth.plan ~= nil and auth.plan ~= "") and tostring(auth.plan) or _("connected"))
      or _("not signed in yet")
    items[#items + 1] = {
      text = T(_("ChatGPT plan: %1"), signed),
      help_text = _("Your subscription through the same device sign-in the "
        .. "official Codex CLI uses: no API key, no per-token billing."),
      keep_menu_open = true,
      callback = function() end,
    }
    items[#items + 1] = {
      text = _("Sign in with ChatGPT (device code)"),
      help_text = _("Shows a link and a one-time code. Open the link on any "
        .. "device, type the code, and KOShell waits for the rest."),
      callback = function() plugin:sign_in_with_chatgpt() end,
    }
    if Codex.signed_in() then
      items[#items + 1] = {
        text = _("Sign out of ChatGPT"),
        help_text = _("Drops the stored tokens on this reader. Sign in again "
          .. "whenever you like."),
        callback = function()
          Codex.sign_out()
          plugin:refresh_menu()
        end,
      }
    end
  end
  local rest = {
    {
      text = _("About this provider"),
      help_text = _("Anything worth knowing before you pick it."),
      keep_menu_open = true,
      callback = function()
        local note = Settings.provider_note(Settings.values())
        local provider = Settings.provider(Settings.values())
        local values = Settings.values()
        local backup = Settings.backup(values)
        local backup_line = ""
        if backup then
          backup_line = "\n" .. _("Backup provider: ")
            .. Settings.describe_backup(values)
            .. (Settings.backup_ready(values) and ""
              or (" — " .. _("not ready yet (it needs a model and a key)")))
        end
        Viewer.show{ plugin = self,
          title = Settings.describe(Settings.values()),
          text = (note ~= "" and note or _("No special notes for this provider."))
            .. "\n\n"
            .. _("Endpoint: ") .. (Settings.base_url(Settings.values()) ~= ""
              and Settings.base_url(Settings.values())
              or _("(the provider's own default)"))
            .. "\n"
            .. _("API key: ") .. Util.mask(Settings.api_key(Settings.values()))
            .. backup_line
            .. (Settings.is_local(provider) and "\n\nIt runs on your own machine."
              or ""),
        }
      end,
    },
    {
      text = _("API key"),
      help_text = _("Kept in KOReader's settings. apikeys.lua is used when this is empty."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_text("api_key", {
          title = _("API key"),
          description = _("A key typed here wins over apikeys.lua."),
          save = function(value)
            Settings.set_api_key(Settings.values(), value)
          end,
        })
      end,
    },
    {
      text = _("Endpoint"),
      help_text = _("Only needed for a proxy, a mirror or your own server."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_text("base_url", {
          title = _("Endpoint"),
          default = Settings.provider(Settings.values()).base_url,
          description = _("The full chat/completions URL."),
          validate = function(value)
            if value ~= "" and not value:match("^https?://") then
              return false, _("It must start with http:// or https://")
            end
            return true
          end,
        })
      end,
    },
    {
      text = T(_("Temperature: %1"), tostring(Settings.values().temperature)),
      help_text = _("Lower is more careful. 0.2 suits work on a machine."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_number("temperature", {
          title = _("Temperature"), min = 0, max = 2, step = 1, hold_step = 5, default = 0.2,
          description = _("0 (exact) to 2 (loose), in hundredths"),
        })
      end,
    },
    {
      text = T(_("Reasoning effort: %1"),
        Settings.values().reasoning_effort ~= ""
          and Settings.values().reasoning_effort or _("provider default")),
      help_text = _("How hard a reasoning model thinks. Only sent when set, so models that do not reason are unaffected."),
      keep_menu_open = true,
      callback = function()
        local plugin = self
        local values = Settings.values()
        local allowed = Settings.reasoning_effort_options(values)
        if not allowed then
          App.notice(self, {
            text = _("This model does not have a reasoning effort setting in KOShell yet."),
            icon = "notice-info",
          })
          return
        end
        local order = {
          { id = "", label = _("Provider default") },
          { id = "none", label = _("Off") },
          { id = "low", label = _("Low — fast, cheap") },
          { id = "medium", label = _("Medium") },
          { id = "high", label = _("High — slowest, most thorough") },
          { id = "xhigh", label = _("Extra high") },
          { id = "max", label = _("Max") },
        }
        local items = {}
        for _, choice in ipairs(order) do
          if choice.id == "" or allowed[choice.id] then
            items[#items + 1] = {
              text = choice.label,
              checked_func = function() return Settings.values().reasoning_effort == choice.id end,
              callback = function()
                Settings.set("reasoning_effort", choice.id)
              end,
            }
          end
        end
        plugin:show_items_menu(_("Reasoning effort"), items)
      end,
    },
    {
      text = T(_("Rounds of tool use: %1"), tostring(Settings.values().max_rounds)),
      help_text = _("How many think-and-act rounds before it must answer with what it has."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_number("max_rounds", {
          title = _("Rounds"), min = 1, max = 1000, step = 1, hold_step = 5, default = 12,
        })
      end,
    },
    {
      text = T(_("Wait for one command: %1s"),
        tostring(Settings.values().job_wait_seconds)),
      help_text = _("A command still running after this comes back with its job id, so it "
        .. "is not lost and the screen is not held."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_number("job_wait_seconds", {
          title = _("Seconds"), min = 10, max = 900, step = 10, hold_step = 60, default = 120,
        })
      end,
    },
    {
      text = T(_("Answer size limit: %1 characters"),
        tostring(Settings.values().max_result_chars)),
      help_text = _("How much of one tool answer is kept in the conversation. Anything "
        .. "cut is marked as cut."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_number("max_result_chars", {
          title = _("Characters"), min = 1000, max = 100000, step = 1000, hold_step = 10000,
          default = 12000,
        })
      end,
    },
    {
      text = _("Test the AI connection"),
      keep_menu_open = true,
      callback = function()
        local current = Settings.values()
        Dialogs.status(nil, _("KOShell: asking the AI service for its model list..."))
        Llm.list_models(current, function(ok, names, err)
          Dialogs.hide_status()
          if not ok then
            Viewer.show{ plugin = self,
              title = _("The AI service did not answer"),
              text = tostring(err) .. "\n\nEndpoint: " .. tostring(Settings.base_url(current)),
            }
            return
          end
          local lines = { _("The service answered. Models it lists (first 40):"), "" }
          for index = 1, math.min(#names, 40) do
            lines[#lines + 1] = "  " .. tostring(names[index])
          end
          if #names == 0 then
            lines[#lines + 1] = _("(it listed none, which some providers do)")
          end
          Viewer.show{ plugin = self, title = _("AI connection"), text = table.concat(lines, "\n") }
        end)
      end,
    },
    {
      text = _("Diagnose the connection"),
      value = _("checks the key and the model list"),
      help_text = _("A deeper check than the automatic preflight: it also asks the "
        .. "provider for its current model list and checks the chat endpoint "
        .. "itself, so a retired model id, a refused key or a wrong Endpoint is "
        .. "named before you start a task."),
      keep_menu_open = true,
      callback = function()
        local current = Settings.values()
        Dialogs.status(nil, _("KOShell: checking the connection..."))
        Connection.diagnose(current, function(_, lines)
          Dialogs.hide_status()
          Viewer.show{ plugin = self,
            title = _("Connection diagnosis"),
            text = table.concat(lines or {}, "\n"),
          }
        end)
      end,
    },
  }
  for _, entry in ipairs(rest) do
    items[#items + 1] = entry
  end
  return items
end

function KOShell:show_ai_settings()
  if self._shell_enabled then return App.show_switches(self, "ai") end
  self:show_items_menu(_("AI settings"), self:ai_settings_items())
end

function KOShell:bridge_settings_items()
  local plugin = self
  return {
    {
      text = T(_("Address: %1"), Settings.values().bridge_url),
      help_text = _("The URL of the machine KOShell works on, for example "
        .. "http://raspberrypi.local:8788. setup_pi.sh prints this."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_text("bridge_url", {
          title = _("Bridge address"),
          default = "http://raspberrypi.local:8788",
          hint = "http://host:8788",
          description = _("Where the machine is. A trailing slash is removed."),
          on_saved = function(value)
            Settings.set("bridge_url", (value:gsub("/+$", "")))
          end,
        })
      end,
    },
    {
      text = _("Token"),
      help_text = _("The shared secret from the bridge. Without it the bridge refuses "
        .. "every request."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_text("bridge_token", {
          title = _("Bridge token"),
          description = _("From /etc/default/koshell-bridge on that machine, or the token "
            .. "file you gave it."),
        })
      end,
    },
    {
      text = _("Test the connection"),
      keep_menu_open = true,
      callback = function() plugin:show_remote_status() end,
    },
    {
      text = _("How long to wait for one command"),
      help_text = _("After this the command keeps running and you get its job id."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_number("job_wait_seconds", {
          title = _("Seconds"), min = 10, max = 900, step = 10, hold_step = 60, default = 120,
        })
      end,
    },
  }
end

function KOShell:show_bridge_settings()
  if self._shell_enabled then return App.show_switches(self, "connections") end
  self:show_items_menu(_("Bridge settings"), self:bridge_settings_items())
end

function KOShell:safety_settings_items()
  local plugin = self
  return {
    {
      text = _("What the AI may do"),
      callback = function() plugin:show_tools() end,
    },
    plugin:checkbox("confirm_commands", _("Ask before every command"),
      _("On by default. This is the dialog that shows the exact command line.")),
    plugin:checkbox("confirm_writes", _("Ask before every file change"),
      _("On by default, for writing, editing and creating directories.")),
    plugin:checkbox("confirm_reads", _("Ask before reading files and the web"),
      _("Off by default: reading changes nothing, so it does not interrupt you.")),
    plugin:checkbox("allow_writes", _("Let it change files"),
      _("Off means the AI cannot write or edit anything, and the write tools are not "
        .. "even offered to it.")),
    plugin:checkbox("allow_device_commands", _("Let it run commands on this reader"),
      _("On by default. This is a separate permission from the machine behind the "
        .. "bridge: a build on the reader can fill its flash, heat it, or leave a "
        .. "process running. With this off, 'This reader' and 'Both' cannot run a "
        .. "command here.")),
    {
      text = _("Terminal commands run on"),
      help_text = _("This e-reader, the machine behind the bridge, or both "
        .. "(the AI chooses for each command)."),
      sub_item_table_func = function() return plugin:run_target_items() end,
    },
    plugin:checkbox("allow_remove", _("Let it delete files"),
      _("Off by default, and it always asks first even when on.")),
    plugin:checkbox("allow_sudo", _("Let it use sudo"),
      _("Off by default. The bridge refuses sudo unless its own policy allows it too.")),
    plugin:checkbox("allow_network_commands", _("Let it run network commands"),
      _("curl, wget, ssh and the like. Turning this off also withdraws the web tools, "
        .. "since they need network access on the bridge.")),
    plugin:checkbox("allow_web", _("Let it search the web and read pages"),
      _("Uses the bridge's own search backend (SearXNG, Tavily, and others).")),
    plugin:checkbox("show_progress_popups", _("Show progress popups while it works"),
      _("On by default: one small line over the page saying which step it is on and "
        .. "how long that step has taken. Switch it off to read in peace — the work "
        .. "carries on unseen, approvals and the answer still appear, and Peek shows "
        .. "the same line whenever you ask for it.")),
    plugin:checkbox("hold_cover_while_running", _("Ignore the cover while it works"),
      _("On by default where the device has a cover sensor: while a task runs, closing "
        .. "the cover no longer sleeps the reader, so the run is not cut off mid-request. "
        .. "The sensor is put back exactly as it was the moment the task ends, and "
        .. "nothing is touched on a device without one.")),
    plugin:checkbox("no_context_compaction", _("Keep the whole conversation (no tidying)"),
      _("On: KOShell never drops older turns to make room, and your original request "
        .. "survives every trim and every pickup word for word. The AI service's own "
        .. "context window is still a fact of life — when it says the chat is too long "
        .. "for it, the session keeps your request and the newest turns and carries on — "
        .. "and a 4 MB backstop keeps this reader's memory safe, so a runaway session "
        .. "cannot crash it.")),
    {
      text = _("Long-run: give it the prompt and leave"),
      checked_func = function() return Settings.values().long_run end,
      callback = function()
        Settings.set("long_run", not Settings.values().long_run)
      end,
      help_text = _("For tasks of 150+ steps that you want to leave working. One task "
        .. "may use up to the long-run rounds limit, low-risk steps run without "
        .. "stopping for approval, the reader is kept awake while it works, and a "
        .. "sleep pauses the session and resumes it on wake. High-risk commands and "
        .. "deletions still wait for you, and the Safety switches above still hold."),
    },
    {
      text = _("Long-run: rounds limit"),
      help_text = _("How many rounds of tool calls one long-run task may use. "
        .. "150 is a solid working session; the hard memory limit on the reader "
        .. "is the conversation size, not this number."),
      keep_menu_open = true,
      callback = function()
        plugin:edit_number("long_max_rounds", {
          title = _("Long-run rounds"), min = 25, max = 1000, step = 25,
          hold_step = 50, default = 200,
        })
      end,
    },
    plugin:checkbox("long_auto_reads", _("Long-run: let read-only steps run"),
      _("On by default in long-run mode: looking at files, folders and the web "
        .. "runs without asking, since nobody is there to answer.")),
    plugin:checkbox("long_auto_writes", _("Long-run: let file changes run"),
      _("Off by default: commands and edits that change the machine still wait "
        .. "for you. Turn on only for a task you would have approved step by step.")),
    plugin:checkbox("keep_awake_while_running", _("Long-run: keep the reader awake"),
      _("On by default: while a long-run session is working, KOReader's own sleep "
        .. "timers are held off, so it cannot doze off mid-request. The cover sensor "
        .. "is handled separately, above, and applies to every session. A power button "
        .. "still sleeps the device — the session then pauses and continues on wake.")),
    plugin:checkbox("open_live_window", _("Open the live window when a task starts"),
      _("On by default: a window opens with the task and shows the whole run as "
        .. "it happens — thinking, every command, every result, each one a tap "
        .. "away — like a chat with the machine. Switch it off to read in "
        .. "peace; the one-line popups and Peek still show progress, and the "
        .. "window stays one tap away in the menu.")),
    plugin:checkbox("save_sessions_remote", _("Keep the saved sessions on the machine"),
      _("On by default: finished sessions are stored on the machine behind the "
        .. "bridge and re-read from there, so this e-reader never decodes a "
        .. "transcript to show you a chat — opening one is a single small page. "
        .. "A local copy is kept as the fallback for when the machine cannot "
        .. "be reached.")),
    plugin:checkbox("save_sessions", _("Keep a record of finished sessions"),
      _("Saved next to KOReader's settings, so you can read what was done later.")),
    plugin:checkbox("debug", _("Debug logging"),
      _("Adds KOShell's own lines to KOReader's log.")),
  }
end

--- The three-way "commands run on" choice. Device-only and bridge-only are
--- enforced before the model ever sees the tool, so a command cannot quietly
--- run on the machine the reader did not pick.
function KOShell:run_target_items()
  local plugin = self
  local choices = {
    { id = "chat", text = _("Chat & web"), help = _("Chat and reader-side web search.") },
    {
      id = "device",
      text = _("This e-reader (KOReader device)"),
      help = _("Every terminal command runs here: KOReader files, plugins, builds, "
        .. "battery and storage. The machine behind the bridge is not used for "
        .. "commands. Running commands here must also be allowed above."),
    },
    {
      id = "bridge",
      text = _("Raspberry Pi (the machine behind the bridge)"),
      help = _("Every terminal command runs on that machine. The bridge's own "
        .. "policy and working directory still apply."),
    },
    {
      id = "both",
      text = _("Both — the AI chooses for each command"),
      help = _("The model names the place with target=\"device\" or "
        .. "target=\"bridge\" for each command. A command that does not say runs "
        .. "on the machine behind the bridge."),
    },
  }
  local items = {}
  for _, choice in ipairs(choices) do
    items[#items + 1] = {
      text = choice.text,
      help_text = choice.help,
      radio = true,
      checked_func = function()
        return Settings.run_target(Settings.values()) == choice.id
      end,
      callback = function()
        plugin:set_run_target(choice.id)
        plugin:refresh_menu()
      end,
    }
  end
  return items
end

function KOShell:show_safety_settings()
  if self._shell_enabled then return App.show_switches(self, "permissions") end
  self:show_items_menu(_("Safety settings"), self:safety_settings_items())
end

function KOShell:show_about()
  local values = Settings.values()
  local lines = {
    _("KOShell works on a machine of yours through two connections:"),
    "",
    _("AI provider: ") .. Settings.describe(values) .. " / " .. Settings.model(values),
    -- Only worth a line when there is one: it is a second provider, and this
    -- screen is where the reader checks what is wired where.
    (Settings.backup(values) and (_("Backup provider: ")
      .. Settings.describe_backup(values) .. " / "
      .. Settings.model(Settings.backup_values(values)))
      or _("Backup provider: off")),
    _("Bridge: ") .. tostring(values.bridge_url),
    "",
    _("Terminal commands run where Safety settings says: on this reader, on the "
      .. "machine behind the bridge, or wherever the AI chooses when both are "
      .. "allowed. File tools always work on the machine behind the bridge."),
    "",
    _("Every command and every file change passes the approval dialog first, and the "
      .. "bridge has its own rules on top."),
    "",
    _("While a task runs, KOReader's own sleep and a cover sensor (where there is one) "
      .. "are held off, so putting the device down does not end the run; the cover is "
      .. "put back exactly as it was afterwards. The one-line progress popups can be "
      .. "switched off in Safety settings — Peek then shows the same line on demand."),
    "",
    _("The address of the bridge is a secret worth keeping: whoever has it and the token "
      .. "can run commands on that machine."),
    "",
    _("Sessions are kept in ") .. Settings.settings_path,
    _("The local log is ") .. Audit.path,
  }
  -- What the cover sensor is doing, on a device that has one: the hardware's own
  -- state right now, not what the settings say it would like to be. It goes right
  -- after the Bridge line, wherever that line is now (the provider lines above it
  -- come and go with the settings).
  local cover_line = Cover.describe()
  if cover_line then
    local after_bridge = 1
    for index, line in ipairs(lines) do
      if line:find(_("Bridge: "), 1, true) == 1 then after_bridge = index end
    end
    table.insert(lines, after_bridge + 1, _("Cover sensor: ") .. cover_line)
  end
  Viewer.show{ plugin = self,
    title = _("About KOShell"),
    text = table.concat(lines, "\n"),
    buttons = {
      { text = _("Bridge settings"), callback = function() self:show_bridge_settings() end },
      { text = _("AI settings"), callback = function() self:show_ai_settings() end },
      { text = _("Safety settings"), callback = function() self:show_safety_settings() end },
      { text = _("Remote machine"), callback = function() self:show_remote_status() end },
    },
  }
end

function KOShell:addToMainMenu(menu_items)
  require("koshell.ui.navigation").register(self, menu_items)
end

return KOShell
