-- Manual commands on the computer or this reader. Each runs in a fresh shell,
-- with bounded output and the same job/timeout handling as the agent. Native
-- input controls stay responsive; leaving a result stops its local watcher.

local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local Audit = require("koshell.core.audit")
local Log = require("koshell.core.logger")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Client = require("koshell.bridge.client")
local Dialogs = require("koshell.ui.dialogs")
local Viewer = require("koshell.ui.viewer")

local Terminal = {}
Terminal.__index = Terminal

Terminal.POLL_SECONDS = 1.0

--- A short line for a moment the reader should notice but not be stopped by.
local function toast(dialogs, text)
  if dialogs.toast then return dialogs.toast(text) end
  UIManager:show(InfoMessage:new{ text = text, timeout = 3, dismissable = true })
end

--- opts (all optional, injectable for tests): values, client, dialogs,
--- schedule, viewer (a show function).
function Terminal.new(plugin, opts)
  opts = opts or {}
  local terminal = setmetatable({}, Terminal)
  terminal.plugin = plugin
  terminal.back = plugin and plugin._ui_route
  terminal.values = opts.values or Settings.values()
  terminal.client = opts.client or Client
  terminal.device_exec = opts.device_exec or require("koshell.device.exec")
  terminal.dialogs = opts.dialogs or Dialogs
  terminal.schedule = opts.schedule or function(delay, fn)
    UIManager:scheduleIn(delay, fn)
  end
  terminal.defer = opts.defer or function(fn) UIManager:nextTick(fn) end
  -- Dialogs.view keeps the status line from repainting over the log while it is
  -- open; the tests inject their own viewer.
  terminal.show = opts.viewer or Dialogs.view
  terminal.log = {}
  terminal.history = {}
  terminal.job = nil
  terminal.host = nil
  terminal.cwd = nil
  terminal.busy = false
  -- Whether the reader has closed the terminal's window. A closed terminal
  -- stops watching and stops painting status lines; a command it started is
  -- *not* killed — it belongs to the machine, and "Leave the terminal" says so.
  terminal.closed = false
  -- Where typed commands run: "bridge" (default) or "device" (this e-reader).
  terminal.target = (opts.target or terminal.values.run_target) == "device" and "device" or "bridge"
  return terminal
end

--- One line into the session log, and into the local audit log.
--- Bounded: at most 200 log entries, each truncated to 12000 bytes, and at
--- most 50 remembered commands — a runaway `yes` or `cat bigfile` must not
--- grow this without limit on an e-reader.
Terminal.LOG_LIMIT = 200
Terminal.LOG_ENTRY_LIMIT = 12000
Terminal.OUTPUT_LIMIT = 60000
Terminal.HISTORY_LIMIT = 50
function Terminal:record(kind, text)
  text = tostring(text or "")
  if #text > Terminal.LOG_ENTRY_LIMIT then
    text = Viewer.preview(text, Terminal.LOG_ENTRY_LIMIT)
  end
  self.log[#self.log + 1] = { kind = kind, text = text }
  if #self.log > Terminal.LOG_LIMIT then
    local dropped = #self.log - Terminal.LOG_LIMIT
    local keep = {}
    for index = dropped + 1, #self.log do keep[#keep + 1] = self.log[index] end
    self.log = keep
  end
  if kind == "you" then
    self.history[#self.history + 1] = text
    if #self.history > Terminal.HISTORY_LIMIT then
      table.remove(self.history, 1)
    end
  end
  Audit.record({
    kind = "terminal",
    tool = "manual",
    detail = kind .. ": " .. Util.one_line(text, 160),
  })
end

--- The whole session so far, the way a transcript reads: "$ command", then what
--- it printed, refusals marked with "!". Bounded to ~60KB: it is rebuilt for a
--- TextViewer on every refresh.
function Terminal:log_text()
  -- Newest first, then reversed: fills the ~60KB window with the tail (what
  -- the reader is looking at), not the oldest lines, and never shifts a long
  -- chunk with table.remove.
  local pieces = {}
  local bytes = 0
  local cut = false
  local total = #self.log
  for index = total, 1, -1 do
    local entry = self.log[index]
    local text = tostring(entry.text or "")
    local piece
    if entry.kind == "you" then
      piece = "$ " .. text
    elseif entry.kind == "refused" then
      piece = "! " .. text
    elseif entry.kind == "note" then
      piece = "(" .. text .. ")"
    else
      piece = text
    end
    if bytes + #piece > 60000 then
      cut = true
      break
    end
    pieces[#pieces + 1] = piece
    bytes = bytes + #piece
  end
  local lines = {}
  if cut then
    lines[#lines + 1] = "[... showing the newest part; older output cut for display ...]"
  end
  for index = #pieces, 1, -1 do lines[#lines + 1] = pieces[index] end
  if #lines == 0 then
    return "Nothing has been typed yet."
  end
  return table.concat(lines, "\n")
end

--- Open the terminal: find out which machine this is (for the prompt), then ask
--- for the first command.
function Terminal:start()
  if self.closed then return false end
  if self.target == "device" then
    self:record("note", "terminal on this reader, in " .. self:device_cwd())
    return self:prompt()
  end
  local terminal = self
  self.dialogs.status(nil, _("KOShell: asking the bridge what this machine is..."))
  self.client.health(self.values, function(ok, health, err)
    if terminal.closed then return end
    terminal.dialogs.hide_status()
    if not ok then
      terminal:record("refused", tostring(err))
      terminal:_refresh(false)
      return
    end
    terminal.host = tostring(health.host or "?")
    terminal.cwd = tostring(health.cwd or "?")
    terminal.user = tostring(health.user or "?")
    terminal:record("note", "terminal on " .. terminal.host .. " as " .. terminal.user
      .. ", in " .. terminal.cwd)
    terminal:prompt()
  end)
end

function Terminal:device_cwd()
  if self.device_exec.default_cwd then return self.device_exec.default_cwd(self.values) end
  return self.values.device_work_dir or "KOReader settings"
end

--- The input dialog for the next command. "Run" rather than "Save": this is a
--- command line. The sheet itself comes from Dialogs.input_sheet, which asks for
--- the keyboard *after* the box is on screen (so it cannot land on top of the
--- button row) and, just as important, keeps the nav bar off a one-line box: the
--- nav bar is fullscreen-only inside KOReader's InputDialog, and asking for it
--- here is the nil-index crash that used to take KOReader down the moment the
--- reader tried to type a command.
function Terminal:prompt(input)
  if self.closed then return false end
  if self.busy then
    toast(self.dialogs, _("A command is still running. Stop it first, or wait for it."))
    return
  end
  local terminal = self
  local where
  if self.target == "device" then
    where = T(_("This reader · %1\nEach command starts in a fresh shell."), self:device_cwd())
  else
    where = _("On") .. " " .. (self.host or "the machine")
      .. " as " .. (self.user or "?")
      .. ", in " .. (self.cwd or "?")
      .. ".\n" .. _("Each command starts in a fresh shell. Bridge rules apply.")
  end
  local dialog, settled
  local function close_and(action)
    if settled or terminal.closed or terminal._prompt ~= dialog then return end
    settled = true
    UIManager:close(dialog)
    terminal._prompt = nil
    if action then terminal.defer(function() if not terminal.closed then action() end end)
    else terminal:_viewer_closed() end
  end
  local function run()
    local command = Util.trim(tostring(dialog:getInputText() or ""))
    if command == "" then
      toast(self.dialogs, _("Type a command, or close this to leave the terminal."))
      return
    end
    close_and(function() terminal:run(command) end)
  end
  local function toggle_target()
    if settled then return end
    local draft = tostring(dialog:getInputText() or "")
    terminal.target = (terminal.target == "device") and "bridge" or "device"
    close_and(function() terminal:prompt(draft) end)
  end

  local buttons = { {
    { text = _("Close"), id = "close", callback = function() close_and() end },
    { text = (self.target == "device") and _("On device") or _("On computer"),
      id = "target", callback = toggle_target },
    { text = _("Run"), id = "run", is_enter_default = true, callback = run },
  } }
  if #self.history > 0 then
    buttons[#buttons + 1] = { { text = _("Use last command"), id = "last",
      callback = function()
        if settled then return end
        local command = terminal.history[#terminal.history]
        if dialog.setInputText then dialog:setInputText(command, true, false)
        else dialog.input = command end
        UIManager:setDirty(dialog, "ui")
      end,
    } }
  end

  -- The shared builder, unless the caller injected its own dialogs module.
  local build = (self.dialogs and self.dialogs.input_sheet) or Dialogs.input_sheet
  dialog = build{
    title = _("Terminal"),
    plugin = self.plugin, back = self.back,
    description = where,
    input = input or "",
    input_hint = _("Command, for example df -h"),
    buttons = buttons,
  }
  if not dialog then
    -- No box to type in: say so in the session log rather than leaving a tap
    -- that did nothing (the builder logs the widget's own complaint).
    self:record("refused", "the input box could not be opened on this reader")
    self:_refresh(false)
    return false
  end
  self._prompt = dialog
  local original = dialog.onCloseWidget
  dialog.onCloseWidget = function(widget)
    if original then original(widget) end
    if not settled then
      settled = true
      if terminal._prompt == widget then terminal._prompt = nil end
      terminal:_viewer_closed()
    end
  end
  return true
end

--- Run one command the reader typed: start it, watch it, then show what came of
--- it with a button for the next one.
function Terminal:run(command)
  command = Util.trim(tostring(command or ""))
  if self.closed or self.busy or command == "" then return false end
  local terminal = self
  local token = {}
  self._run_token = token
  self:record("you", command)
  self.busy = true
  self.dialogs.status(nil, _("KOShell: running ") .. Util.shorten_command(command, 40))

  if self.target == "device" and not self.device_exec.start then
    -- Compatibility for older executors and injected single-call handlers.
    self.device_exec.run(command, function(ok, data, err)
      if terminal._run_token ~= token then return end
      terminal.busy = false
      if not ok then
        terminal:record("refused", tostring(err))
        terminal:_refresh(false)
        return
      end
      terminal:record("note", tostring(data.status or "done")
        .. (data.exit_code ~= nil and (", exit " .. tostring(data.exit_code)) or ""))
      if data.stdout and data.stdout ~= "" then terminal:record("out", data.stdout) end
      terminal:_refresh(false)
    end)
    return true
  end

  local start = self.target == "device" and self.device_exec.start or self.client.exec
  local target = self.target
  start(self.values, {
    command = command,
    purpose = "typed in the terminal",
  }, function(ok, job, err)
    if terminal._run_token ~= token then return end
    if not ok then
      -- The bridge refused it before starting anything; its own sentence is
      -- what to show.
      terminal.busy = false
      terminal:record("refused", tostring(err))
      terminal:_refresh(false)
      return
    end

    -- DeviceExec returns its id directly; the bridge returns { job_id = ... }.
    -- Normalize at the boundary so a local command always reaches its poller.
    local id = type(job) == "table" and job.job_id or job
    if (type(id) ~= "string" and type(id) ~= "number") or tostring(id) == "" then
      terminal.busy = false
      terminal:record("refused", "The command did not return a job id.")
      terminal:_refresh(false)
      return
    end
    terminal.job = {
      id = tostring(id),
      target = target,
      command = command,
      started = os.time(),
      stdout_offset = 0,
      stderr_offset = 0,
      stdout = {},
      stderr = {},
    }
    terminal:_poll()
    if terminal.job and terminal.busy and not terminal.closed then terminal:_refresh(true) end
  end, self.schedule)
  return true
end

-- A streamed command must stay bounded before it finishes, too.
function Terminal:_append_output(job, key, text)
  text = tostring(text or "")
  local byte_key = key .. "_bytes"
  local used = job[byte_key] or 0
  local limit = math.max(2000, math.min(Terminal.OUTPUT_LIMIT,
    tonumber(self.values.max_result_chars) or Terminal.LOG_ENTRY_LIMIT))
  local room = math.max(0, limit - used)
  if #text > room then job.output_cut = true end
  if room > 0 and text ~= "" then
    local chunk = #text > room and Viewer.preview(text, room) or text
    job[key][#job[key] + 1] = chunk
    job[byte_key] = used + math.min(#text, room)
  end
end

function Terminal:_poll()
  local terminal = self
  if self.closed then return end  -- the reader left; nothing left to watch
  local job = self.job
  if not job then return end  -- stopped in the meantime; nothing left to watch
  if job.poll_pending then return end
  job.poll_generation = (job.poll_generation or 0) + 1
  job.poll_pending = true
  local poll = job.target == "device" and self.device_exec.poll or self.client.job
  poll(self.values, job.id,
    { stdout = job.stdout_offset, stderr = job.stderr_offset },
    function(ok, data, err)
      if terminal.closed or terminal.job ~= job then return end
      job.poll_pending = false
      if not ok then
        terminal:record("refused", tostring(err))
        terminal:_refresh(true)
        return
      end
      terminal:_append_output(job, "stdout", data.stdout)
      terminal:_append_output(job, "stderr", data.stderr)
      job.stdout_offset = data.stdout_next or job.stdout_offset
      job.stderr_offset = data.stderr_next or job.stderr_offset

      if data.running then
        local waited = os.time() - job.started
        local budget = tonumber(terminal.values.job_wait_seconds) or 120
        if waited < budget then
          -- The status line is repainted at the ticker's cadence (5s), not
          -- every poll (1s): an e-ink screen repaints whenever the line
          -- changes, and a once-a-second counter was a flicker the reader
          -- could not stop. The elapsed number still stays live, because
          -- each new line is new text — so the line's own 25s lifetime is
          -- never what takes it down while the reader is watching.
          local now = os.time()
          if not job.last_status_at or (now - job.last_status_at) >= 5 then
            job.last_status_at = now
            terminal.dialogs.status(nil, _("KOShell: running ")
              .. Util.shorten_command(job.command, 36)
              .. " (" .. Util.format_seconds(waited) .. ")")
          end
          if (data.stdout and data.stdout ~= "" or data.stderr and data.stderr ~= "")
              and (not job.last_view_at or now - job.last_view_at >= 2) then
            job.last_view_at = now
            terminal:_refresh(true)
          end
          local generation = job.poll_generation
          terminal.schedule(Terminal.POLL_SECONDS, function()
            if terminal.job == job and job.poll_generation == generation then terminal:_poll() end
          end)
          return
        end
        -- Still going after the wait: say so honestly, offer to stop it. The
        -- job stays live: Check it again goes on watching, Stop ends it.
        terminal:_record_result(job, data, true)
        terminal:_refresh(true)
        return
      end

      terminal.busy = false
      terminal.job = nil
      terminal:_record_result(job, data, false)
      terminal:_refresh(false)
    end, self.schedule)
end

--- Stop the running command (from the Stop button).
function Terminal:stop_running()
  local terminal = self
  local job = self.job
  if not job then return end
  local kill = job.target == "device" and self.device_exec.kill or self.client.kill
  kill(self.values, job.id, function(ok, data, err)
    if terminal.closed or terminal.job ~= job then return end
    Log.dbg("terminal kill:", tostring(ok), tostring(err))
    if not ok then
      terminal:record("refused", tostring(err))
      terminal:_refresh(true)
      return
    end
    terminal:record("note", "stopped by the reader")
    terminal.busy = false
    terminal.job = nil
    terminal:_refresh(false)
  end, self.schedule)
end

--- Put a finished (or still-running) command's result into the log. The output
--- comes from the job's accumulated chunks, not from this one poll's answer,
--- because a long command's text arrives piece by piece.
function Terminal:_record_result(job, data, still_running)
  local out = table.concat(job.stdout)
  local errors = table.concat(job.stderr)
  local head = tostring(data.status or "")
  if data.exit_code ~= nil then head = head .. ", exit " .. tostring(data.exit_code) end
  if data.duration then head = head .. ", " .. Util.format_seconds(data.duration) end
  if head ~= "" then self:record("note", head) end
  if out ~= "" then self:record("out", out) end
  if errors ~= "" then self:record("err", errors) end
  job.stdout, job.stderr = {}, {}
  if (data.stdout_truncated or data.stderr_truncated or job.output_cut) and not job.cut_noted then
    self:record("note", "output was cut at its size limit")
    job.cut_noted = true
  end
  if still_running then
    self:record("note", "still running after "
      .. Util.format_seconds(os.time() - job.started))
  end
end

--- The reader closed the terminal's window. A command may still be running on
--- the machine: it is *not* killed, but this side stops watching and the
--- status line goes away at once. The job ID stays in the terminal's audit
--- record so it can be checked separately.
function Terminal:_viewer_closed()
  if self.closed then return end
  self.closed = true
  self.dialogs.hide_status()
  if self.job then
    local location = self.job.target == "device" and _("this reader") or _("the computer")
    self:record("note", "you closed the terminal; the command keeps running "
      .. "on " .. location .. " (job " .. tostring(self.job.id) .. ")")
    toast(self.dialogs, T(_("Command is still running on %1 (job %2)."), location, tostring(self.job.id)))
  end
end

function Terminal:_refresh(still_running)
  local terminal = self
  -- The reader closed the window: nothing re-opens it from the background,
  -- whatever the poll finds (a long command ending, a wait running out).
  if self.closed then return end
  local update_viewer = self._viewer and self._viewer.set_content
  if self._viewer and UIManager.isWidgetShown and UIManager:isWidgetShown(self._viewer) then
    if UIManager.getTopmostVisibleWidget and UIManager:getTopmostVisibleWidget() ~= self._viewer then
      -- Let the reader finish Find, selection or a nested dialog first.
      return
    end
    if not update_viewer then
      self._replacing_viewer = true
      UIManager:close(self._viewer)
      self._replacing_viewer = nil
      self._viewer = nil
    end
  end
  local buttons = {
    {
      text = still_running and _("Check it again") or _("Another command"),
      callback = function()
        if still_running and terminal.job then
          terminal:_poll()
          if not terminal.busy then terminal:_refresh(false) end
        else
          terminal:prompt()
        end
      end,
    },
  }
  if still_running then
    buttons[#buttons + 1] = {
      text = _("Stop this command"),
      callback = function() terminal:stop_running() end,
    }
  end
  buttons[#buttons + 1] = { text = _("Close"), is_close = true }

  local spec = {
    plugin = self.plugin, back = self.back,
    title = T(_("Terminal — %1"), self.target == "device" and _("This reader") or self.host or _("Computer")),
    text = (still_running and _("Command is running.\n\n") or "") .. self:log_text()
      .. (still_running and self.job and ("\n" .. table.concat(self.job.stdout) .. table.concat(self.job.stderr)) or ""),
    monospace = true,
    pin_end = true,
    buttons = buttons,
    on_close = function(reason)
      if terminal._replacing_viewer then return end
      terminal._viewer = nil
      if reason ~= "action" then terminal:_viewer_closed() end
    end,
  }
  if update_viewer then self._viewer:set_content(spec.text, spec.buttons)
  else self._viewer = self.show(spec) end
end

return Terminal
