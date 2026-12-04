-- Chat regressions: native font/layout contracts and lossless live updates.
local Runner = require("runner")
local stubs = require("stubs")
require("ui_stubs").install()
local App = require("koshell.ui.app")
local Chat = require("koshell.ui.chat")
local Loop = require("koshell.agent.loop")
local Screen = require("device").screen

local function session()
  return {
    state = "thinking", status_phase = "thinking", status_plain = "Waiting for the AI",
    started_at = 100, transcript = {}, messages = {}, usage = {},
    is_over = function(self)
      return self.state == "done" or self.state == "failed" or self.state == "cancelled"
    end,
    is_continuable = function() return true end,
    transcript_text = function() return "full transcript" end,
  }
end

local function plugin()
  return {
    ask_task = function() end, ask_follow_up = function() end,
    stop_session = function() end,
    current_session = function(self) return self.session end,
  }
end

local function options()
  return { now = function() return 100 + stubs.clock end }
end

local function find(widget, predicate)
  if predicate(widget) then return widget end
  for _, child in ipairs(widget) do
    local found = find(child, predicate)
    if found then return found end
  end
end

local function open()
  stubs.reset_ui()
  local p, s, opts = plugin(), session(), options()
  p.session = s
  assert(App.show(p, s, opts))
  return p, s, opts
end

Runner.group("Chat window: readability and live refresh")

Runner.test("the chat keeps the newest 60 events in chronological order", function(t)
  local s = session()
  for index = 1, 90 do
    s.transcript[index] = { kind = "assistant", text = "answer " .. index }
  end
  local cards = Chat.cards(s)
  t:eq(#cards, Chat.CARD_LIMIT, "not silently limited by the 24-event activity feed")
  t:eq(cards[1].body, "answer 31")
  t:eq(cards[#cards].body, "answer 90")
  t:eq(#Chat.cards(nil), 0)
end)

Runner.test("blank events do not displace readable chat turns", function(t)
  local s = session()
  s.transcript = {
    { kind = "user", text = "hello" }, { kind = "note", text = "   " },
    { kind = "assistant", text = "hi" },
  }
  local cards = Chat.cards(s)
  t:eq(#cards, 2)
  t:eq(cards[1].kind, "you")
  t:eq(cards[2].kind, "answer")
end)

Runner.test("long messages wrap using resolved font objects", function(t)
  local p, s = plugin(), session()
  local answer = "A readable paragraph with enough words to wrap across the screen.\n\n"
    .. "- First point\n- Second point\n\nAnother paragraph."
  s.transcript = {
    { kind = "user", text = string.rep("a longer question ", 12) },
    { kind = "assistant", text = answer },
  }
  t:eq(App.show(p, s, options()), true)
  local response = find(p._chat_page, function(w) return w.source_text == answer end)
  t:check(response ~= nil, "the original response is retained behind its styled preview")
  local body = find(response, function(w)
    return w._kind == "textboxwidget" and w.text:find("A readable paragraph", 1, true)
  end)
  t:check(body ~= nil, "the answer is a multiline widget, not a single-line label")
  t:check(body:getSize().h > 22, "paragraphs and line breaks occupy real height")
  t:eq(type(body.face), "table")
  t:check(body.width < p._chat_scroll.dimen.w, "space is reserved for the scrollbar")
  t:eq(p._chat_page._kind, "inputcontainer")
  t:eq(p._chat_page.cropping_widget, p._chat_scroll)
  t:eq(p._chat_page[1][1].align, "left", "full-width frames must not be centered by measured size")
  t:eq(p._chat_scroll[1].align, "left", "assistant headings align with their message text")
  App.close(p)
end)

Runner.test("message taps use the native gesture dispatcher", function(t)
  local p, s = plugin(), session()
  s.transcript = { { kind = "assistant", text = "Tap this response" } }
  local shown
  local opts = options()
  opts.viewer = { show = function(spec) shown = spec end }
  t:eq(App.show(p, s, opts), true)
  local turn = p._chat_scroll[1][1]
  t:eq(turn._kind, "inputcontainer")
  t:eq(turn:onGesture{ ges = "tap" }, true)
  t:eq(shown.text, "Tap this response")
  App.close(p)
end)

Runner.test("newline-heavy answers have a bounded bitmap and a full-text disclosure", function(t)
  local p, s = plugin(), session()
  local answer = string.rep("a line\n", 400)
  s.transcript = { { kind = "assistant", text = answer } }
  t:eq(App.show(p, s, options()), true)
  local response = find(p._chat_page, function(w) return w.source_text == answer end)
  local body = find(response, function(w) return w._kind == "textboxwidget" end)
  t:check(body:getSize().h <= Screen:getHeight() / 2,
    "a pathological newline count cannot allocate a huge off-screen bitmap")
  t:eq(body.height_adjust, true, "short messages shrink to their actual height")
  t:check(find(p._chat_page, function(w)
    return w.text == "Tap to read the full message"
  end) ~= nil, "a bounded preview says how to read the rest")
  t:eq(response.source_text, answer, "only the rendering is capped, not the message text")
  App.close(p)
end)

Runner.test("progress is integrated instead of popping up over the live chat", function(t)
  local Dialogs = require("koshell.ui.dialogs")
  local Settings = require("koshell.core.settings")
  local previous = Settings.values().show_progress_popups
  local previous_quiet = Dialogs._quiet
  Dialogs._quiet = false
  Settings.set("show_progress_popups", true)
  local p, s = open()
  s.plugin = p
  Dialogs.status(s, "Working in the chat", "busy")
  t:eq(Dialogs._status_widget, nil, "the live window already shows the status")
  App.close(p)
  Dialogs.status(s, "Working over the book", "busy")
  t:eq(Dialogs._status_widget, nil, "closing the app does not summon a background popup")
  Dialogs.hide_status()
  Dialogs._quiet = previous_quiet
  Settings.set("show_progress_popups", previous)
end)

Runner.test("Back closes the welcome page without starting a task", function(t)
  local p = plugin()
  t:eq(App.show(p, nil, options()), true)
  local page = p._chat_page
  t:eq(page:onKeyPress("Back"), true)
  t:eq(p._chat_page, nil)
  t:eq(page._closed, true)
end)

Runner.test("a burst has one trailing refresh even without another update", function(t)
  local p, s = open()
  local original = p._chat_page
  local original_refreshes = #stubs.dirty_calls
  s.status_plain = "Reading the first file"
  s.on_update(s)
  s.status_plain = "Reading the second file"
  s.on_update(s)
  t:eq(p._chat_page, original, "ordinary updates are still throttled")
  t:eq(#stubs.pending, 1, "only one repaint is queued")
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_page, original, "the event owner stays in the window stack")
  t:check(#stubs.dirty_calls > original_refreshes, "the trailing update requests a repaint")
  t:eq(p._chat_stamp, App._stamp(s), "the newest state, not the first burst event, is painted")
  t:eq(#stubs.pending, 0)
  App.close(p)
end)

Runner.test("completion is visible immediately inside the throttle window", function(t)
  local p, s = open()
  local original = p._chat_scroll
  s.status_plain = "Waiting"
  s.on_update(s)
  s.state = "done"
  s.transcript[1] = { kind = "assistant", text = "The final answer" }
  s.on_update(s)
  t:check(p._chat_scroll ~= original)
  t:eq(p._chat_stamp, App._stamp(s))
  t:eq(p._chat_refresh_pending, nil)
  local finished_page = p._chat_page
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_page, finished_page, "a cancelled trailing callback cannot repaint again")
  App.close(p)
end)

Runner.test("failures, approvals and parked runs bypass refresh throttling", function(t)
  for _, state in ipairs({ "failed", "cancelled", "confirming", "asking", "interrupted" }) do
    local p, s = open()
    local original_refreshes = #stubs.dirty_calls
    if state == "interrupted" then s.interrupted = true else s.state = state end
    s.on_update(s)
    t:check(#stubs.dirty_calls > original_refreshes and p._chat_stamp == App._stamp(s),
      state .. " must be visible immediately")
    App.close(p)
  end
end)

Runner.test("unchanged ticks do not repaint", function(t)
  local p, s = open()
  local original = p._chat_page
  stubs.clock = 3
  s.on_update(s)
  t:eq(p._chat_page, original)
  t:eq(#stubs.pending, 0)
  App.close(p)
end)

Runner.test("transcript revisions refresh after the count cap is reached", function(t)
  local p = plugin()
  local s = Loop.new(p, { schedule = function() end, values = {} })
  s.state = "thinking"
  for index = 1, Loop.TRANSCRIPT_LIMIT do
    s.transcript[index] = { kind = "note", text = "line " .. index }
  end
  stubs.reset_ui()
  t:eq(App.show(p, s, options()), true)
  local before = p._chat_stamp
  s:note("assistant", "A new answer beyond the transcript cap")
  t:eq(#s.transcript, Loop.TRANSCRIPT_LIMIT)
  t:eq(s.transcript_version, 1)
  t:check(App._stamp(s) ~= before, "equal entry counts are not equal transcripts")
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_stamp, App._stamp(s))
  App.close(p)
end)

Runner.test("usage and job changes are part of the refresh stamp", function(t)
  local s = session()
  local before = App._stamp(s)
  s.usage = { prompt = 100, completion = 20, turns = 1, cost = 0.0001 }
  t:check(App._stamp(s) ~= before)
  s.job = { id = "first" }
  before = App._stamp(s)
  s.job.id = "second"
  t:check(App._stamp(s) ~= before)
end)

Runner.test("settings stay open while the session continues", function(t)
  local p, s = open()
  s.status_plain = "Queued refresh"
  s.on_update(s)
  local old_watcher = s.on_update
  t:eq(App.show_switches(p), true)
  local settings_page = p._chat_page
  t:eq(p._chat_mode, "settings")
  t:eq(p._chat_refresh_pending, nil)
  t:eq(s.on_update, nil)
  s.status_plain = "Another tool completed"
  old_watcher(s)
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_page, settings_page, "neither stale hooks nor queued callbacks replace settings")
  local back = find(settings_page, function(w) return w.text == "Back" end)
  t:check(back ~= nil)
  back.callback()
  stubs.drain(nil, { horizon = stubs.clock })
  t:eq(p._chat_mode, "menu")
  find(p._chat_page, function(w) return w.text == "Chat" end).callback()
  stubs.drain(nil, { horizon = stubs.clock })
  t:eq(p._chat_session, s)
  t:eq(p._chat_mode, "chat")
  App.close(p)
end)

Runner.test("closed windows are never reopened by a pending refresh", function(t)
  local p, s = open()
  s.status_plain = "Queued refresh"
  s.on_update(s)
  local old_watcher = s.on_update
  App.close(p)
  old_watcher(s)
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_page, nil)
  t:eq(s.on_update, nil)
  t:eq(p._chat_refresh_pending, nil)
end)

Runner.test("reading a message is not interrupted by live updates", function(t)
  local p, s = plugin(), session()
  s.transcript = { { kind = "assistant", text = "Read this in peace" } }
  stubs.reset_ui()
  local shown
  local opts = options()
  opts.viewer = { show = function(spec) shown = spec end }
  App.show(p, s, opts)
  local chat_page = p._chat_page
  local chat_scroll = p._chat_scroll
  p._chat_scroll[1][1]:onGesture{ ges = "tap" }
  t:check(shown ~= nil)
  s.state = "done"
  s.status_plain = "Finished while the viewer was open"
  s.on_update(s)
  t:eq(p._chat_page, chat_page, "the viewer stays in front even on completion")
  shown.on_close()
  t:eq(p._chat_page, chat_page, "closing a viewer keeps the same event owner")
  t:check(p._chat_scroll ~= chat_scroll, "the chat catches up when reading is finished")
  t:eq(p._chat_overlay, nil)
  App.close(p)
  shown.on_close()
  t:eq(p._chat_page, nil, "a stale viewer close cannot reopen the workspace")
end)

Runner.test("switching sessions preserves unrelated update hooks", function(t)
  local p, s = open()
  App.close(p)
  local calls = 0
  local existing = function() calls = calls + 1 end
  s.on_update = existing
  t:eq(App.show(p, s, options()), true)
  s.on_update(s)
  t:eq(calls, 1)
  local other = session()
  t:eq(App.show(p, other, options()), true)
  t:eq(s.on_update, existing, "the previous session regains its own hook")
  local replacement = function() end
  other.on_update = replacement
  App.close(p)
  t:eq(other.on_update, replacement, "closing only removes the hook this window owns")
end)

Runner.test("finished chats remain watchable when a follow-up revives them", function(t)
  local p, s = open()
  s.state = "done"
  s.on_update(s)
  local done_scroll = p._chat_scroll
  s.state = "thinking"
  s.status_plain = "Working on the follow-up"
  s.on_update(s)
  stubs.drain(nil, { horizon = 2 })
  t:check(p._chat_scroll ~= done_scroll)
  t:eq(p._chat_stamp, App._stamp(s))
  App.close(p)
end)

Runner.test("the live window holds the reader's scroll position", function(t)
  local p, s = plugin(), session()
  for index = 1, 20 do
    s.transcript[index] = { kind = "assistant", text = string.rep("readable words ", 20) }
  end
  stubs.reset_ui()
  App.show(p, s, options())
  p._chat_scroll:initState()
  p._chat_scroll._scroll_offset_y = 100
  s.status_plain = "Another step"
  s.on_update(s)
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_follow, false)
  t:eq(p._chat_scroll._scroll_offset_y, 100)
  t:eq(App._follow_target(false, -20, 100), 0)
  t:eq(App._follow_target(true, 0, -20), 0)
  App.close(p)
end)

Runner.test("the header, status, canvas and composer fit narrow screens", function(t)
  local get_width, get_height = Screen.getWidth, Screen.getHeight
  local ok, err = pcall(function()
    for _, size in ipairs({ { 320, 480 }, { 600, 800 }, { 800, 480 } }) do
      Screen.getWidth = function() return size[1] end
      Screen.getHeight = function() return size[2] end
      local p, s = open()
      s.status_plain = string.rep("running a useful command ", 10)
      s.transcript = {
        { kind = "user", text = "Check my notes" },
        { kind = "tool", text = string.rep("a tool step ", 10) },
      }
      s.usage = { prompt = 12345, completion = 567, turns = 10, cost = 0.01 }
      App.show(p, s, options())
      local layout = p._chat_page[1]:getSize()
      t:check(layout.w <= size[1], "no horizontal overflow at " .. size[1])
      t:check(layout.h <= size[2], "the composer remains on-screen at " .. size[2])
      App.close(p)
    end
  end)
  Screen.getWidth, Screen.getHeight = get_width, get_height
  if not ok then error(err) end
end)

stubs.reset_ui()
