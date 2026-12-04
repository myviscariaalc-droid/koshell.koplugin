local Runner = require("runner")
local stubs = require("stubs")
local App = require("koshell.ui.app")
local Screen = require("device").screen

local function plugin()
  return { run_task = function() end, stop_session = function() end }
end
local function find(widget, text)
  if widget.text == text and widget.callback then return widget end
  for _, child in ipairs(widget) do
    local found = find(child, text)
    if found then return found end
  end
end

Runner.group("Composer: typing, closing and message delivery")

Runner.test("typing repaints the actual shown window immediately", function(t)
  stubs.reset_ui()
  local p = plugin()
  App.show(p, nil, {})
  local input = p._chat_composer.input
  t:eq(input.parent, p._chat_page)
  input:addChars("Hello Kindle\nSecond line")
  t:eq(input:getText(), "Hello Kindle\nSecond line")
  t:eq(p._chat_draft, input:getText())
  local dirty = stubs.dirty_calls[#stubs.dirty_calls]
  t:eq(dirty.widget, p._chat_page)
  t:eq(dirty.is_shown, true, "the text field's parent is registered with UIManager")
  t:eq(p._chat_page.modal, false, "ordinary dialogs must appear above this window")
  App.close(p)
end)

Runner.test("live updates preserve the input, draft and visible keyboard", function(t)
  stubs.reset_ui()
  local p = plugin()
  local s = {
    state = "thinking", transcript = {}, started_at = 100,
    is_over = function() return false end,
  }
  local opts = { now = function() return stubs.clock + 100 end }
  App.show(p, s, opts)
  local page, composer, input = p._chat_page, p._chat_composer, p._chat_composer.input
  input:addChars("Please keep this draft")
  composer:show_keyboard()
  t:eq(page.is_always_active, true)
  s.status_plain = "Reading another file"
  s.on_update(s)
  stubs.drain(nil, { horizon = 2 })
  t:eq(p._chat_page, page)
  t:eq(p._chat_composer, composer)
  t:eq(p._chat_composer.input, input)
  t:eq(input:getText(), "Please keep this draft")
  t:eq(input:isKeyboardVisible(), true)
  App.close(p)
end)

Runner.test("Close removes the keyboard and preserves a draft for reopening", function(t)
  stubs.reset_ui()
  local p = plugin()
  App.show(p, nil, {})
  local composer = p._chat_composer
  composer:set_text("A message I have not sent")
  composer:show_keyboard()
  find(p._chat_page, "Close").callback()
  t:eq(p._chat_page, nil)
  t:eq(composer.input:isKeyboardVisible(), false)
  t:eq(p._chat_draft, "A message I have not sent")
  App.show(p, nil, {})
  t:eq(p._chat_composer:text(), "A message I have not sent")
  t:eq(p._chat_composer:is_keyboard_visible(), false)
  App.close(p)
end)

Runner.test("Send defers submission and ignores a queued second tap", function(t)
  stubs.reset_ui()
  local p = plugin()
  local calls, sent = 0
  p.run_task = function(_, text) calls, sent = calls + 1, text end
  App.show(p, nil, {})
  p._chat_composer:set_text("  Please check storage  ")
  local send = find(p._chat_page, "Send")
  send.callback()
  send.callback()
  t:eq(calls, 0, "the native tap finishes before a session starts")
  stubs.drain(nil, { horizon = 0 })
  t:eq(calls, 1)
  t:eq(sent, "Please check storage")
  t:eq(p._chat_draft, "")
  App.close(p)
end)

Runner.test("a send exception leaves the message editable in the same window", function(t)
  stubs.reset_ui()
  local p = plugin()
  p.run_task = function() error("test send failure") end
  App.show(p, nil, {})
  local page = p._chat_page
  p._chat_composer:set_text("Keep this if sending fails")
  find(page, "Send").callback()
  stubs.drain(nil, { horizon = 0 })
  t:eq(p._chat_page, page)
  t:eq(p._chat_composer:text(), "Keep this if sending fails")
  t:eq(p._chat_draft, "Keep this if sending fails")
  t:eq(page._notice, "Could not send. Your message is still here.")
  App.close(p)
end)

Runner.test("Close and Send remain above the keyboard on narrow screens", function(t)
  local width, height = Screen.getWidth, Screen.getHeight
  local ok, err = pcall(function()
    for _, size in ipairs({ { 320, 480 }, { 600, 800 }, { 800, 480 } }) do
      Screen.getWidth = function() return size[1] end
      Screen.getHeight = function() return size[2] end
      stubs.reset_ui()
      local p = plugin()
      App.show(p, nil, {})
      p._chat_composer:show_keyboard()
      local layout = p._chat_page[1]:getSize()
      t:check(layout.w <= size[1], "no horizontal overflow at " .. size[1])
      t:check(layout.h <= size[2] - p._chat_composer:keyboard_height(),
        "both controls stay above the keyboard at " .. size[1])
      t:check(find(p._chat_page, "Close") ~= nil)
      t:check(find(p._chat_page, "Send") ~= nil)
      App.close(p)
    end
  end)
  Screen.getWidth, Screen.getHeight = width, height
  if not ok then error(err) end
end)

stubs.reset_ui()
