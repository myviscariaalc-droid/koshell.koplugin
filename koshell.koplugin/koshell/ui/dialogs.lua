--[[--
Everything the reader sees while a session runs: the live status line, the
approval dialog for a command or a file change, the task input, and the result.

The approval dialog is the important one. It shows the exact command, says what
the command does when the reader's own rules classify it as risky, and offers
Skip / Always allow / Stop rather than only "yes or no" - a session is a
conversation, so being able to decline one step and keep going is what makes it
usable.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")
local Phase = require("koshell.ui.phase")
local Viewer = require("koshell.ui.viewer")

local Dialogs = {}

--- How long a busy status line may stay on the screen unchanged before it
--- clears itself. The ticker refreshes a live line every ~5s, so 25s is never
--- reached by a working session — it is there for the line nothing replaces
--- any more (the "running command X that no tap could dismiss" bug): such a
--- line now disappears on its own instead of sitting on the page forever.
Dialogs.BUSY_LINE_LIFETIME = 25

--- ------------------------------------------------------------ status line

--- The status is replaced, not stacked: an InfoMessage cannot be edited in
--- place, so the old one is closed and a new one is shown. Identical text is
--- skipped, which keeps the screen from flickering while a command runs.
---
--- While a viewer is open (Dialogs.view) the text is remembered but not drawn: a
--- status line that kept repainting would otherwise pop up over the transcript the
--- reader is in the middle of reading. It comes back when the viewer closes.
---
--- The reader can also switch the popups off for good ("Show progress popups
--- while it works" in Safety settings). With them off, a running session's lines
--- are still remembered — the transcript has them anyway, and Peek shows the
--- newest one — but the screen is left alone: the whole point of the switch is
--- to read while the machine works. A line with no session behind it (a menu
--- action saying what it is doing) is always drawn: the reader just tapped
--- something and expects an answer.
function Dialogs.status(session, text, kind)
  local App = require("koshell.ui.app")
  local plugin = session and session.plugin or App.context()
  if plugin and plugin._shell_enabled then
    Dialogs._status_text, Dialogs._status_kind = text, kind
    if plugin._chat_mode ~= "chat" or not session then App.notice(plugin, { text = text }) end
    return
  end
  -- Identical text is skipped only while the line it painted is still on the
  -- screen: one that timed out is repainted by the next tick, so a live
  -- session never loses its status line to its own lifetime cap.
  if Dialogs._status_text == text and Dialogs._status_alive then return end
  Dialogs._status_text = text
  Dialogs._status_kind = kind or "busy"
  Dialogs.hide_status(true)
  if Dialogs._quiet then return end
  if not text or text == "" then return end
  -- The live workspace already paints this status. Do not put a second,
  -- ticking InfoMessage over its conversation or composer.
  local plugin = session and session.plugin
  if plugin and plugin._chat_mode == "chat" and plugin._chat_session == session then
    return
  end
  if session and Settings.values().show_progress_popups == false then return end
  Dialogs.draw_status()
end

--- Draw the remembered status line, if there is one.
function Dialogs.draw_status()
  local owner = require("koshell.ui.app").context()
  if owner and owner._shell_enabled then return end
  if Dialogs._quiet or not Dialogs._status_text or Dialogs._status_text == "" then return end
  local is_error = Dialogs._status_kind == "error"
  -- A busy line always has a lifetime; an error line never does (it stays
  -- until it is tapped away). Written as an if, not an and/or pair: the
  -- and/or idiom turns a nil "true branch" into the other value, which is
  -- exactly how an error line came to carry the busy lifetime.
  local timeout = Dialogs.BUSY_LINE_LIFETIME
  if is_error then timeout = nil end
  local message = InfoMessage:new{
    text = Dialogs._status_text,
    -- No icon on the ticking lines. They sit over whatever the reader is doing,
    -- and one plain line is all they need to say; an error keeps its warning
    -- sign, because an error is the one of these worth noticing.
    show_icon = is_error,
    icon = is_error and "notice-warning" or nil,
    -- Busy lines still never eat a tap (page turns must fall through to the
    -- page), but they now always have a lifetime: the ticker replaces a live
    -- line every ~5s, so the cap is invisible while anything is working —
    -- and the one line nothing replaces any more (a lost poll, a dead
    -- watcher) clears itself instead of sitting on the screen forever.
    -- Errors are the exception: they are worth a tap and stay until closed.
    dismissable = is_error,
    modal = false,
    timeout = timeout,
  }
  Dialogs._status_alive = true
  local original_on_close_widget = message.onCloseWidget
  message.onCloseWidget = function(widget)
    if original_on_close_widget then original_on_close_widget(widget) end
    if Dialogs._status_widget == widget then
      Dialogs._status_widget = nil
      Dialogs._status_alive = false
    end
  end
  Dialogs._status_widget = message
  UIManager:show(message)
end

--- Close the drawn status line. `keep_text` remembers what it said, so it can be
--- drawn again (used while a full-screen viewer is in the way).
function Dialogs.hide_status(keep_text)
  local App = require("koshell.ui.app")
  local owner = App.context()
  if not keep_text and owner and owner._ui_notice == Dialogs._status_text then App.notice(owner, { text = "" }) end
  if Dialogs._status_widget then
    UIManager:close(Dialogs._status_widget)
    Dialogs._status_widget = nil
  end
  Dialogs._status_alive = false
  if not keep_text then
    Dialogs._status_text = nil
  end
end

--- Show something full-screen without the status line fighting it for the screen:
--- the status is held back while the viewer is open and drawn again afterwards, so
--- a long answer or a running session can be read in peace.
function Dialogs.view(opts)
  opts = opts or {}
  local requested_close = opts.on_close
  Dialogs._quiet = true
  Dialogs.hide_status(true)
  opts.on_close = function(reason)
    Dialogs._quiet = false
    if requested_close then requested_close(reason) end
    Dialogs.draw_status()
  end
  local page = Viewer.show(opts)
  if not page then Dialogs._quiet = false end
  return page
end

--- --------------------------------------------------------------- approval

local RISK_NOTE = {
  high = "!! This is the kind of command that can damage the machine.",
  medium = "This changes something on the machine.",
  low = "",
  none = "",
}

--- Show one tool call and wait for the reader.
--- handlers: run, always, skip, stop
function Dialogs.approve(decision, handlers, plugin)
  local owner = require("koshell.ui.panels").owner(plugin)
  if owner then return require("koshell.ui.prompts").approve(owner, decision, handlers) end
  Dialogs.hide_status()

  local title_parts = { decision.summary }
  local risk = RISK_NOTE[decision.risk or "low"]
  if risk and risk ~= "" then
    title_parts[#title_parts + 1] = ""
    title_parts[#title_parts + 1] = risk
  end
  if decision.reason and decision.reason ~= "" then
    title_parts[#title_parts + 1] = "(" .. decision.reason .. ")"
  end
  title_parts[#title_parts + 1] = ""
  local short_detail = decision.detail or ""
  if #short_detail > 400 then
    short_detail = short_detail:sub(1, 400) .. "\n... (Details shows the rest)"
  end
  title_parts[#title_parts + 1] = short_detail

  local dialog
  local function close_and(action)
    return function()
      UIManager:close(dialog)
      action()
    end
  end

  local first_row = {
    { text = _("Run"), callback = close_and(handlers.run) },
  }
  if #(decision.detail or "") > 400 then
    first_row[#first_row + 1] = {
      text = _("Details"),
      callback = function()
        Viewer.show{
          title = decision.summary,
          text = decision.detail,
          monospace = true,
          on_close = function() UIManager:show(dialog) end,
        }
        UIManager:close(dialog)
      end,
    }
  end

  dialog = ButtonDialog:new{
    title = table.concat(title_parts, "\n"),
    buttons = {
      first_row,
      {
        { text = _("Always allow this"), callback = close_and(handlers.always) },
        { text = _("Skip this step"), callback = close_and(handlers.skip) },
      },
      {
        { text = _("Stop the session"), callback = close_and(handlers.stop) },
      },
    },
  }
  UIManager:show(dialog)
  return dialog
end

--- --------------------------------------------------------------- asking you

--- A question from the model, answered by tapping. This is the one dialog where
--- the reader is not being asked to approve something but to *decide* something,
--- so it is built around the choices: one row per option (two side by side when
--- they are short enough), each a complete answer as it would be said out loud.
---
--- Two escapes, always: "Type an answer" (a free-text box, because the model's
--- options are guesses) and "Stop the session" — a reader who does not want to
--- answer either of them must not have to pick one anyway.
---
--- `opts`: question (string), options (list of strings), context (optional line).
--- `handlers`: answer(text), typed(text), stop(), closed(reason).
function Dialogs.ask_choice(opts, handlers, plugin)
  local owner = require("koshell.ui.panels").owner(plugin)
  if owner then return require("koshell.ui.prompts").choice(owner, opts or {}, handlers or {}) end
  opts = opts or {}
  handlers = handlers or {}

  local question = Util.trim(tostring(opts.question or ""))
  if question == "" then question = _("KOShell needs to know something.") end
  local options = {}
  for _, option in ipairs(opts.options or {}) do
    local text = Util.trim(tostring(option or ""))
    if text ~= "" then options[#options + 1] = text end
  end
  if #options > 6 then
    -- Six is what fits on an e-ink screen with a readable tap target. Extra
    -- options are dropped rather than shrunk into unreadable buttons, and the
    -- reader can always type the one that is missing.
    local kept = {}
    for index = 1, 6 do kept[index] = options[index] end
    options = kept
  end

  Dialogs.hide_status()

  local title_parts = { Phase.line("question", question) }
  if not Util.is_empty(opts.context) then
    title_parts[#title_parts + 1] = ""
    title_parts[#title_parts + 1] = tostring(opts.context)
  end

  local dialog
  local answer_given = false
  local function close_and(action)
    return function()
      if answer_given then return end
      answer_given = true
      UIManager:close(dialog)
      if action then action() end
    end
  end

  local rows = {}
  -- Short options sit two to a row; long ones get a row each, because a button
  -- whose text is cut off is not an option the reader can judge.
  local short = true
  for _, option in ipairs(options) do
    if #option > 22 then short = false end
  end
  local row = {}
  for _, option in ipairs(options) do
    row[#row + 1] = { text = option, callback = close_and(function()
      if handlers.answer then handlers.answer(option) end
    end) }
    if not short or #row == 2 then
      rows[#rows + 1] = row
      row = {}
    end
  end
  if #row > 0 then rows[#rows + 1] = row end

  rows[#rows + 1] = {
    {
      text = _("Type an answer"),
      callback = function()
        UIManager:close(dialog)
        local typed = Dialogs.ask{
          title = _("Your answer"),
          description = question,
          multiline = true,
          allow_empty = false,
          on_submit = function(text)
            answer_given = true
            if handlers.typed then handlers.typed(text) end
          end,
        }
        if not typed and not answer_given then
          -- The box could not open: put the question back rather than leaving
          -- the model waiting for an answer nobody was asked for.
          UIManager:show(dialog)
        end
      end,
    },
    { text = _("Stop the session"), callback = close_and(function()
      if handlers.stop then handlers.stop() end
    end) },
  }

  dialog = ButtonDialog:new{
    title = table.concat(title_parts, "\n"),
    buttons = rows,
  }

  -- A tap outside, a back gesture, the Home button: the model is waiting, so it
  -- is told rather than left hanging, and the session carries on with what the
  -- reader's silence means.
  local original_on_close_widget = dialog.onCloseWidget
  dialog.onCloseWidget = function(self)
    if original_on_close_widget then original_on_close_widget(self) end
    if answer_given then return end
    answer_given = true
    if handlers.closed then handlers.closed("you closed the question") end
  end

  UIManager:show(dialog)
  return dialog
end

--- Hold the ticking status line back while one of our own screens is in the way.
--- The status line is drawn over everything, so a line that landed on top of a
--- dialog would swallow the taps meant for its buttons. Returns a function that
--- puts it back; calling that more than once is harmless, which matters because
--- a widget can be closed in several ways.
local function hold_status()
  Dialogs._quiet = true
  Dialogs.hide_status(true)
  local restored = false
  return function()
    if restored then return end
    restored = true
    Dialogs._quiet = false
    Dialogs.draw_status()
  end
end

--- ---------------------------------------------------------------- asking

--- A short-lived line that does not disturb the running status: used for "sent"
--- and "that did nothing" moments, where a full screen would be too much.
function Dialogs.toast(text, icon)
  local owner = require("koshell.ui.panels").owner()
  if owner then return require("koshell.ui.app").notice(owner, { text = text }) end
  UIManager:show(InfoMessage:new{
    text = text,
    icon = icon,
    timeout = 3,
    dismissable = true,
  })
end

--- Build and show an input sheet. Every box the reader types into goes through
--- here, so the details that are easy to get wrong are in one place:
---
--- * the keyboard has to be asked for with onShowKeyboard() *after* the widget is
---   shown. Merely laying the dialog out with keyboard_visible leaves the picture
---   drawn for a keyboard that has not appeared yet, and when it does appear it
---   covers the button bar (which is where Send and the paging buttons live).
--- * the dialog must be allowed the space left above the keyboard
---   (use_available_height), or a fullscreen box decides its own height without
---   accounting for a keyboard at all.
--- * **the nav bar is fullscreen-only, and asking for it anywhere else is a
---   crash.** KOReader's InputDialog:init ends by looking its "go" button up and
---   calling setText on it, and that button is only ever built for a fullscreen
---   dialog — so `add_nav_bar = true` on a one-line sheet dies with "attempt to
---   index a nil value" inside InputDialog:new{}, before the sheet is shown at
---   all. Steer and the terminal are both one-line sheets, and both used to ask
---   for the nav bar: that is exactly what "it crashes when I steer it or type a
---   command" was. KOReader's own comment on the code path agrees — "We do not
---   currently have !fullscreen add_nav_bar callers...".
---
--- `opts` are InputDialog options (title, description, input, input_hint,
--- buttons, fullscreen, allow_newline, condensed). Returns the dialog, or nil
--- when even the plainest sheet would not open — the caller says so rather than
--- crashing, because a widget that will not lay out must never take KOReader
--- down with it.
function Dialogs.input_sheet(opts)
  opts = opts or {}
  local owner = require("koshell.ui.panels").owner(opts.plugin)
  if owner then return require("koshell.ui.panels").editor(owner, opts) end
  local buttons = opts.buttons
  local fullscreen = opts.fullscreen and true or false
  local sheet = {
    title = opts.title,
    description = opts.description,
    input = opts.input or "",
    input_hint = opts.input_hint,
    fullscreen = fullscreen,
    allow_newline = opts.allow_newline and true or false,
    condensed = opts.condensed and true or false,
    use_available_height = true,
    -- nil, not false: the field is simply not there, which is what a dialog
    -- without a nav bar looks like.
    add_nav_bar = fullscreen and true or nil,
    keyboard_visible = true,
    buttons = buttons,
  }

  local dialog
  local built, result = pcall(InputDialog.new, InputDialog, sheet)
  if built then dialog = result end
  if dialog then
    local shown, err = pcall(UIManager.show, UIManager, dialog)
    if not shown then
      Log.warn("the input box would not open:", tostring(err))
      UIManager:close(dialog)
      dialog = nil
    end
  else
    Log.warn("the input box would not build:", tostring(result))
  end

  if not dialog then
    -- The barest sheet there is: the handful of options every KOReader build
    -- has had, and the caller's own buttons. A reader who wanted to type
    -- something gets a box to type it in, even if this build dislikes the rest.
    local plain_ok, plain = pcall(InputDialog.new, InputDialog, {
      title = sheet.title,
      description = sheet.description,
      input = sheet.input,
      input_hint = sheet.input_hint,
      allow_newline = sheet.allow_newline,
      buttons = buttons,
    })
    if not plain_ok then
      Log.err("no input box could be built:", tostring(plain))
      return nil
    end
    dialog = plain
    local shown, err = pcall(UIManager.show, UIManager, dialog)
    if not shown then
      Log.err("no input box could be shown:", tostring(err))
      return nil
    end
  end

  if dialog.onShowKeyboard then
    pcall(dialog.onShowKeyboard, dialog)
  end
  return dialog
end

--- Ask for a task (or a follow-up). `multiline` suits a longer request typed on
--- an e-reader: the box is fullscreen, the △ ▽ buttons in its own bar page through
--- a request that outgrows the screen, and the primary button reads "Send".
function Dialogs.ask(opts)
  local owner = require("koshell.ui.panels").owner(opts and opts.plugin)
  if owner then
    local options = Util.shallow_copy(opts)
    options.submit_text = opts.submit_text or _("Send")
    options.allow_empty = opts.allow_empty == true
    options.on_close = function(reason)
      if (reason == "close" or reason == "back") and opts.on_cancel then opts.on_cancel() end
    end
    return require("koshell.ui.panels").editor(owner, options)
  end
  opts = opts or {}
  local dialog
  local closed = false
  -- The box the reader is typing into is the one screen the ticking status line
  -- must never land on: it would swallow the taps meant for these buttons.
  local restore_status = hold_status()
  local function close_and(action, recover_text)
    if closed then return end
    closed = true
    UIManager:close(dialog)
    restore_status()
    if not action then return end
    -- Let the button's tap/paint finish before starting a session or replacing
    -- the workspace. An exception here must not escape KOReader's input loop.
    UIManager:nextTick(function()
      local ok, err = pcall(action)
      if ok then return end
      Log.err("the input action failed:", tostring(err))
      Dialogs.toast(_("KOShell could not send the message. Your text has been kept."),
        "notice-warning")
      if recover_text ~= nil then
        local retry = Util.shallow_copy(opts)
        retry.input = recover_text
        Dialogs.ask(retry)
      end
    end)
  end
  local function send()
    -- A second queued tap can still reach this callback after the dialog's
    -- native text buffer was freed. Do not read or submit that widget again.
    if closed then return end
    local read, value = pcall(dialog.getInputText, dialog)
    if not read then
      Log.err("the message could not be read:", tostring(value))
      Dialogs.toast(_("KOShell could not read the message. Please reopen the input box."),
        "notice-warning")
      return
    end
    value = Util.trim(tostring(value or ""))
    -- `allow_empty` is for the boxes where saying nothing is a real answer: a
    -- parked run picked up with one tap needs no words ("carry on"), and refusing
    -- an empty box there would trap the reader in a dialog.
    if value == "" and not opts.allow_empty then
      Dialogs.toast(_("Type what you want done first."), "notice-warning")
      return
    end
    close_and(function() opts.on_submit(value) end, value)
  end

  local multiline = opts.multiline and true or false
  dialog = Dialogs.input_sheet{
    title = opts.title or _("What should KOShell do?"),
    description = opts.description,
    input = opts.input or "",
    input_hint = opts.hint or _("for example: check the disk usage and tell me what is big"),
    fullscreen = multiline,
    allow_newline = multiline,
    condensed = multiline,
    -- Our own buttons rather than save_callback: the same dialog is used to change
    -- settings elsewhere, where "Save" is the right word, but a request is sent.
    buttons = { {
      {
        text = _("Cancel"),
        id = "close",
        callback = function() close_and(opts.on_cancel) end,
      },
      {
        text = opts.submit_text or _("Send"),
        id = "send",
        is_enter_default = true,
        callback = send,
      },
    } },
  }
  if not dialog then
    -- Nothing to type in: say so instead of leaving the reader with a tap that
    -- did nothing. The reason is in the plugin log (Dialogs.input_sheet logs it).
    restore_status()
    Dialogs.toast(_("The input box could not be opened on this reader."), "notice-warning")
    return nil
  end
  -- A back gesture, a tap outside, the keyboard's own close button: the status
  -- line comes back whichever way the box goes away. onClose and onCloseWidget
  -- are both wrapped and guarded, so a widget that fires both restores once.
  local original_on_close = dialog.onClose
  local original_on_close_widget = dialog.onCloseWidget
  dialog.onClose = function(self)
    closed = true
    if original_on_close then original_on_close(self) end
    restore_status()
  end
  dialog.onCloseWidget = function(self)
    closed = true
    if original_on_close_widget then original_on_close_widget(self) end
    restore_status()
  end

  -- input_sheet already showed the dialog and its keyboard. Showing them
  -- twice duplicates the input lifecycle and needlessly retains native buffers.
  return dialog
end

--- ------------------------------------------------------------ peeking

--- A peek at a session, on demand: the state, the step, how long it has been
--- going and the command it is on right now — three short lines, then the two
--- things worth doing about a run (steer, stop).
---
--- This is deliberately not the transcript. The transcript is a page of text; it
--- is one tap away when the session finishes ("Transcript") and under "Continue
--- the last session", and its place is not on top of the book the reader is in
--- the middle of. What a reader wants mid-run is a glance, so nothing here is
--- redrawn and nothing here is long.
---
--- handlers: steer, stop
function Dialogs.peek(session, handlers)
  local owner = require("koshell.ui.panels").owner(session and session.plugin)
  if owner then return require("koshell.ui.app").show(owner, session, {}) end
  if not session then
    UIManager:show(InfoMessage:new{ text = _("Nothing has run yet.") })
    return
  end
  handlers = handlers or {}
  local values = Settings.values()
  local state_names = {
    preflight = "asking the bridge what the machine is",
    thinking = "thinking",
    tools = "choosing what to do next",
    confirming = "waiting for your approval",
    asking = "waiting for your answer",
    starting = "starting a command",
    poll = "a command is running",
    running = "using one of its tools",
    done = "finished",
    failed = "stopped by an error",
    cancelled = "stopped",
    -- The state a run is in when the reader moved away from the screen it was
    -- on (or KOReader restarted): nothing is working, nothing is lost, and it
    -- is waiting for one tap.
    interrupted = "stopped when this screen went away — waiting to be picked up",
  }

  local steps, thinkings = 0, 0
  for _, entry in ipairs(session.transcript or {}) do
    if entry.kind == "tool" then steps = steps + 1 end
    if entry.kind == "thinking" then thinkings = thinkings + 1 end
  end
  local allowed = tonumber(values.max_rounds) or 12
  if values.long_run then
    allowed = math.max(allowed, tonumber(values.long_max_rounds) or allowed)
  end

  local lines = {
    T(_("State: %1"), state_names[session.state] or tostring(session.state)),
    T(_("Step %1 of %2    running %3"), math.min(steps + 1, allowed), allowed,
      Util.format_seconds(os.time() - (session.started_at or os.time()))),
  }
  if thinkings > 0 then
    lines[#lines + 1] = T(_("Reasoning lines so far: %1"), thinkings)
  end
  -- An approval on screen is where the reader's attention belongs, and Steer is
  -- not offered while one is waiting (two dialogs at once is one too many), so
  -- the peek says why the button is missing instead of leaving it a mystery. The
  -- same goes for a question the model has asked: the answer is the thing to give.
  if session.state == "confirming" then
    lines[#lines + 1] = _("Steering is off until that approval is answered.")
  elseif session.state == "asking" then
    lines[#lines + 1] = _("It is waiting for your answer to a question.")
  end
  -- The live line, without its repeated "KOShell: " prefix: it is the freshest
  -- thing the session can say, and the state line above is the shape of it. A
  -- session that has finished has nothing to add — its answer is a whole screen
  -- of its own, and repeating the last word of it here would be noise. A parked
  -- session is not finished, so it still gets its line (and its "now: picking
  -- the run up" reads exactly right).
  local over = session.state == "done"
    or session.state == "failed" or session.state == "cancelled"
  if session.cancelled and not session.interrupted then over = true end
  local live = tostring(session.status_text or ""):gsub("^KOShell:%s*", "")
  if not over and live ~= "" and live ~= tostring(state_names[session.state] or "") then
    lines[#lines + 1] = T(_("Now: %1"), live)
  elseif not over and session.job then
    lines[#lines + 1] = T(_("Command: %1"), Util.one_line(
      session.job.call and session.job.call.args.command or "?", 60))
  end
  if session.interrupted then
    lines[#lines + 1] = _("Nothing was lost: what it did is in the log, and the "
      .. "machine kept working.")
  end

  local dialog
  local restore_status = hold_status()
  -- Returns the callback, it does not run it: a button's callback is what the
  -- widget calls when the reader taps it.
  local function close_and(action)
    return function()
      UIManager:close(dialog)
      restore_status()
      if action then action() end
    end
  end
  local rows = {}
  if handlers.resume or handlers.steer or handlers.stop then
    local row = {}
    -- Picking a parked run up is the first thing worth offering, and the only
    -- one that applies when nothing is working.
    if handlers.resume then
      row[#row + 1] = { text = _("Pick it up"), callback = close_and(handlers.resume) }
    end
    if handlers.steer then
      row[#row + 1] = { text = _("Steer it"), callback = close_and(handlers.steer) }
    end
    if handlers.stop then
      row[#row + 1] = { text = _("Stop"), callback = close_and(handlers.stop) }
    end
    rows[#rows + 1] = row
  end
  rows[#rows + 1] = { { text = _("Close"), callback = close_and(nil) } }

  dialog = ButtonDialog:new{
    title = table.concat(lines, "\n"),
    buttons = rows,
  }
  -- Tapping outside the box closes it: put the status line back then too.
  local original_on_close_widget = dialog.onCloseWidget
  dialog.onCloseWidget = function(self)
    if original_on_close_widget then original_on_close_widget(self) end
    restore_status()
  end
  UIManager:show(dialog)
  return dialog
end

--- A plain yes/no, for the destructive housekeeping actions.
--- A plain yes/no, for the destructive housekeeping actions. `on_no` also
--- fires when the dialog is dismissed without a button (back, tap outside), so
--- a caller that needs an answer never hangs waiting for one.
function Dialogs.confirm(text, on_yes, on_no)
  local owner = require("koshell.ui.panels").owner()
  if owner then return require("koshell.ui.prompts").confirm(owner, text, on_yes, on_no) end
  local dialog
  local decided = false
  local function close_and(fn)
    return function()
      decided = true
      UIManager:close(dialog)
      if fn then fn() end
    end
  end
  dialog = ButtonDialog:new{
    title = text,
    buttons = {
      {
        { text = _("Yes"), callback = close_and(on_yes) },
        { text = _("No"), callback = close_and(on_no) },
      },
    },
  }
  local original_on_close_widget = dialog.onCloseWidget
  dialog.onCloseWidget = function(self)
    if original_on_close_widget then original_on_close_widget(self) end
    -- Dismissed, not answered: treat it as a No, only if no button ran first
    -- (a button's UIManager:close fires this hook too).
    if not decided and on_no then
      decided = true
      on_no()
    end
  end
  UIManager:show(dialog)
  return dialog
end

--- ---------------------------------------------------------------- results

--- The answer, with the transcript one button away. `on_continue` and
--- `on_new_task` are wired by main.lua to the plugin's session handling.
function Dialogs.finished(session, handlers)
  local App = require("koshell.ui.app")
  local owner = require("koshell.ui.panels").owner(session and session.plugin)
  if owner then
    Dialogs.hide_status()
    App.refresh(owner, session)
    if owner._chat_mode ~= "chat" then App.notice(owner, { text = _("Response ready. Open Chat to read it.") }) end
    return
  end
  Dialogs.hide_status()
  handlers = handlers or {}
  local answer = session.answer
  if Util.is_empty(answer) then
    answer = "(this session ended without a text answer; the transcript shows what happened)"
  end

  local steps = 0
  for _, entry in ipairs(session.transcript) do
    if entry.kind == "tool" then steps = steps + 1 end
  end

  local buttons = {
    { text = _("Continue"), callback = handlers.continue_callback },
    { text = _("The chat"), callback = function()
        Viewer.show{
          title = _("The chat"),
          text = session:transcript_text(),
          on_close = function() Dialogs.finished(session, handlers) end,
        }
      end },
  }
  if session.book_source and session.plugin and session.plugin.save_book_note then
    buttons[#buttons + 1] = { text = _("Save answer as a note"), callback = function()
      session.plugin:save_book_note(session.book_source, session.answer)
    end }
  end
  if handlers.export_callback then
    buttons[#buttons + 1] = {
      text = _("Export this chat"),
      callback = handlers.export_callback,
    }
  end
  -- What the session spent, when the provider said: tokens in and out, and a
  -- cost if the provider priced the turn. Zero means "not reported", never a
  -- guess.
  local usage = session.usage
  if usage and ((usage.prompt or 0) > 0 or (usage.completion or 0) > 0) then
    local line = "\n\n" .. _("Tokens this session: ")
      .. tostring(usage.prompt or 0) .. " in, " .. tostring(usage.completion or 0) .. " out"
    if (usage.cost or 0) > 0 then
      line = line .. string.format("  (about $%.4f)", usage.cost)
    end
    answer = answer .. line
  end
  if steps > 0 then
    buttons[#buttons + 1] = { text = T(_("New task (%1 steps)"), steps),
      callback = handlers.new_task_callback }
  else
    buttons[#buttons + 1] = { text = _("New task"), callback = handlers.new_task_callback }
  end

  return Viewer.show{
    title = T(_("KOShell (%1 steps)"),
      steps),
    text = answer,
    buttons = buttons,
  }
end

function Dialogs.failed(session, message, handlers)
  local App = require("koshell.ui.app")
  local owner = require("koshell.ui.panels").owner(session and session.plugin)
  if owner then
    Dialogs.hide_status()
    App.refresh(owner, session)
    App.notice(owner, { text = _("The task stopped. Open the chat for details.") })
    return
  end
  Dialogs.hide_status()
  handlers = handlers or {}
  return Viewer.show{
    title = _("KOShell stopped"),
    text = message .. "\n\nWhat happened before this is in the chat.",
    buttons = {
      { text = _("Try again"), callback = handlers.retry_callback },
      { text = _("Ask something else"), callback = handlers.continue_callback },
      { text = _("The chat"), callback = function()
          Viewer.show{ title = _("The chat"), text = session:transcript_text() }
        end },
      { text = _("Settings"), callback = handlers.settings_callback },
    },
  }
end

return Dialogs
