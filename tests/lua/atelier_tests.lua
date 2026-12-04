-- Native integration checks for context, focus and honest progress disclosure.
-- Run from KOREADER_SOURCE with KOSHELL_PLUGIN_DIR pointing to the candidate.
local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)")
local H = dofile(here .. "native_ui.lua")
local Runner = require("runner")
local Workspace = require("koshell.ui.workspace")
local Process = require("koshell.ui.process")
local options = { now = function() return 100 + H.stubs.clock end }

local function plugin()
  return { ui = {}, run_task = function() return true end, stop_session = function() end,
    current_session = function(self) return self.session end }
end

local function session(state)
  return {
    state = state or "done", status_phase = state or "done", started_at = 100,
    prompt = "Help with my reading notes", transcript = {
      { kind = "user", text = "Help with my reading notes" },
      { kind = "assistant", text = "Here is a useful place to begin." },
    },
    is_over = function(self)
      return self.state == "done" or self.state == "failed" or self.state == "cancelled"
    end,
    follow_up = function() return true end,
    transcript_text = function() return "A saved conversation" end,
  }
end

local function start(s, size)
  H.reset()
  size = size or { 600, 800, 1 }
  H.width, H.height, H.scale = unpack(size)
  local p = plugin()
  p.session = s
  assert(H.App.show(p, s, options))
  H.paint()
  return p
end

local function drain()
  H.stubs.drain(nil, { horizon = H.stubs.clock })
end

local function click(p, label)
  H.paint()
  H.tap(H.button(p._chat_page, label))
  drain()
  return H.paint()
end

local function rendered_text(operations)
  local text = {}
  for _, operation in ipairs(operations or H.paint()) do
    if operation.kind == "text" then text[#text + 1] = operation.text end
  end
  return table.concat(text, "\n")
end

Runner.group("Atelier: native context, focus and response process")

Runner.test("new chat shortcuts fit the screen and open a draft without starting work", function(t)
  for _, size in ipairs({ { 320, 480, 1 }, { 600, 800, 1 }, { 800, 480, 1 }, { 1264, 1680, 2 } }) do
    local p = start(nil, size)
    local starts = 0
    p.run_task = function() starts = starts + 1 return true end
    local labels = { "Ask a question", "Check storage", "Find a file", "Write a script" }
    for _, label in ipairs(labels) do
      local control = H.button(p._chat_page, label)
      local d = control.dimen
      t:check(d.x >= 0 and d.x + d.w <= H.width, label .. " fits horizontally")
      t:check(d.y >= p._chat_composer.input.dimen.y and d.y + d.h <= H.height,
        label .. " fits below the field and above the screen edge")
    end
    local text = rendered_text()
    t:contains(text, "New chat")
    t:not_contains(text, "at your pace")
    click(p, "Check storage")
    t:contains(p._chat_composer:text(), "Check storage usage")
    t:eq(p._chat_composer:is_keyboard_visible(), true)
    t:eq(starts, 0, "a shortcut only prepares a draft")
    H.paint()
    local keyboard_top = H.height - p._chat_composer:keyboard_height()
    for _, label in ipairs({ "Close", "Send" }) do
      local d = H.button(p._chat_page, label).dimen
      t:check(d.y >= 0 and d.y + d.h <= keyboard_top,
        label .. " remains above the keyboard")
    end
    H.App.close(p)
    t:eq(#H.UIManager._window_stack, 0)
  end
  H.width, H.height, H.scale = 600, 800, 1
end)

Runner.test("slash commands still dispatch locally when a follow-up has context", function(t)
  local p, s = plugin(), session()
  local stopped, followed = 0, 0
  p.stop_session = function() stopped = stopped + 1 end
  s.follow_up = function() followed = followed + 1 return true end
  t:eq(Workspace.submit(p, s, "/stop", false, "An attached passage"), true)
  t:eq(stopped, 1, "an attachment cannot turn Stop into a model message")
  t:eq(followed, 0)
end)

Runner.test("Focus hides the keyboard and restores the same message field and draft", function(t)
  local p = start(session())
  p._chat_composer:set_text("Draft while reading")
  p._chat_composer:show_keyboard()
  local input = p._chat_composer.input
  click(p, "Focus")
  t:eq(p._chat_focus, true)
  t:eq(p._chat_composer:is_keyboard_visible(), false)
  t:eq(p._chat_composer:text(), "Draft while reading")
  t:eq(p._chat_context, nil)
  t:eq(H.find(p._chat_page, function(w) return w == input end), nil)
  t:contains(rendered_text(), "Focus mode")
  click(p, "Focus")
  t:eq(p._chat_focus, false)
  t:eq(p._chat_composer.input, input)
  t:eq(H.find(p._chat_page, function(w) return w == input end), input)
  t:eq(p._chat_composer:text(), "Draft while reading")
  H.App.close(p)
end)

Runner.test("closing in Focus frees the hidden field's native text buffer", function(t)
  local p = start(session())
  p._chat_composer:set_text("Remember this focused draft")
  click(p, "Focus")
  local input = p._chat_composer.input
  local text_buffer = input.text_widget
  t:eq(text_buffer._freed, nil)
  click(p, "Close")
  t:eq(text_buffer._freed, true, "the hidden field must receive native cleanup too")
  t:eq(p._chat_draft, "Remember this focused draft")
  t:eq(#H.UIManager._window_stack, 0)
end)

Runner.test("navigation and New chat free a focused field and reset conversation attachments", function(t)
  for _, destination in ipairs({ "menu", "new" }) do
    local p = start(session())
    p._chat_context = "A passage belonging to the old chat"
    p._chat_composer:set_text("An old focused draft")
    click(p, "Focus")
    local input = p._chat_composer.input
    local text_buffer = input.text_widget
    if destination == "menu" then click(p, "Menu")
    else click(p, "New chat") end
    t:eq(text_buffer._freed, true, destination .. " frees the detached composer")
    t:eq(input:isKeyboardVisible(), false)
    t:eq(#H.UIManager._window_stack, 1)
    if destination == "new" then
      t:eq(p._chat_focus, false)
      t:eq(p._chat_context, nil)
      t:eq(p._chat_context_open, false)
      t:eq(p._chat_composer:text(), "")
    else t:eq(p._chat_draft, "An old focused draft") end
    H.App.close(p)
  end
end)

Runner.test("physical shortcuts toggle Focus and start an independent chat above the keyboard", function(t)
  local p = start(session())
  p._chat_composer:set_text("Old draft")
  H.key("F", { Ctrl = true, Shift = true })
  t:eq(p._chat_focus, true)
  H.key("F", { Ctrl = true, Shift = true })
  t:eq(p._chat_focus, false)
  local resets = 0
  p.reset_chat = function(self) resets = resets + 1 self.session = nil end
  p._chat_composer:show_keyboard()
  H.key("N", { Ctrl = true })
  drain()
  t:eq(resets, 1)
  t:eq(p._chat_session, nil)
  t:eq(p._chat_composer:text(), "")
  t:eq(#H.UIManager._window_stack, 1)
  H.App.close(p)
end)

Runner.test("expanded process shows completed actions and excludes private model text", function(t)
  local s = session("thinking")
  s.status_plain = "PRIVATE_PROVIDER_STATUS_SENTINEL"
  s.transcript = {
    { kind = "user", text = "Read my notes" },
    { kind = "thinking", text = "PRIVATE_REASONING_SENTINEL" },
    { kind = "tool", text = "done -- Read notes.txt" },
    { kind = "reasoning", text = "PRIVATE_REASONING_SECOND_SENTINEL" },
  }
  local p = start(s)
  local input = p._chat_composer.input
  t:not_contains(rendered_text(), "PRIVATE_")
  click(p, "+")
  t:eq(p._chat_process_expanded, true)
  t:contains(rendered_text(), "Read notes.txt")
  t:not_contains(rendered_text(), "PRIVATE_")
  t:eq(p._chat_composer.input, input)
  t:eq(#H.UIManager._window_stack, 1)
  s.state, s.status_phase = "done", "done"
  s.on_update(s)
  H.stubs.clock = H.stubs.clock + 3
  drain()
  t:contains(rendered_text(), "Activity")
  click(p, "−")
  t:eq(p._chat_process_expanded, false)
  H.App.close(p)
end)

Runner.test("process completion counts only recorded tool outcomes since the latest question", function(t)
  local s = session()
  s.transcript = {
    { kind = "user", text = "Old question" },
    { kind = "tool", text = "done -- Old completed action" },
    { kind = "user", text = "New question" },
    { kind = "tool", text = "A planned action that has not finished" },
    { kind = "thinking", text = "done -- A private sentence that is not an action" },
    { kind = "assistant", text = "A response with no completed tool actions." },
  }
  local summary = Process.summary(s)
  t:eq(summary.count, 0)
  t:eq(#summary.actions, 0)
  local p = start(s)
  local toggle = H.find(p._chat_page, function(widget) return widget.text == "+" and widget.callback end)
  t:eq(toggle, nil, "a finished text response needs no empty activity bar")
  t:contains(rendered_text(), "A response with no completed tool actions.")
  t:not_contains(rendered_text(), "✓")
  H.App.close(p)
end)

os.exit(Runner.report())
