local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)")
local H = dofile(here .. "native_ui.lua")
local Runner = require("runner")
local function plugin()
  return { ui = {}, run_task = function() end, stop_session = function() end,
    current_session = function(self) return self.session end }
end
local function session()
  return {
    state = "thinking", status_phase = "thinking", status_plain = "Waiting for a response",
    transcript = { { kind = "user", text = "Check my storage" } }, started_at = 100,
    is_over = function(self) return self.state == "done" end,
    transcript_text = function() return "full transcript" end,
    follow_up = function() return true end,
  }
end
local opts = { now = function() return H.stubs.clock + 100 end }

Runner.group("Native KOReader: input, keyboard, window stack and hitboxes")

Runner.test("an ordinary dialog stays above the chat during live updates", function(t)
  H.reset()
  local p, s = plugin(), session()
  H.App.show(p, s, opts)
  local page = p._chat_page
  local dialog = require("ui/widget/container/inputcontainer"):new{}
  H.UIManager:show(dialog)
  t:eq(H.UIManager._window_stack[2].widget, dialog, "the old modal flag hid this dialog below the chat")
  s.state = "done"
  s.on_update(s)
  t:eq(H.UIManager._window_stack[2].widget, dialog, "a final answer cannot move the chat above an input dialog")
  t:eq(p._chat_page, page)
  H.UIManager:close(dialog)
  H.App.close(p)
end)

Runner.test("the native settings page keeps Close visible while scrolling", function(t)
  H.reset()
  local p, s = plugin(), session()
  p.session = s
  H.App.show(p, s, opts)
  H.paint()
  H.tap(H.button(p._chat_page, "Menu"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  H.tap(H.button(p._chat_page, "Settings"))
  H.stubs.drain(nil, { horizon = 0 })
  t:eq(p._chat_mode, "settings")
  H.paint()
  local close = H.button(p._chat_page, "Close")
  local before_y = close.dimen.y
  p._chat_scroll._scroll_offset_y = 1000
  H.paint()
  t:eq(close.dimen.y, before_y, "the exit control is outside the scrolling settings")
  t:eq(p._chat_page.modal, false)
  H.tap(close)
  t:eq(#H.UIManager._window_stack, 0)
  t:eq(p._chat_page, nil)
end)

Runner.test("native virtual key taps add characters and repaint the shown parent", function(t)
  H.reset()
  local p = plugin()
  H.App.show(p, nil, opts)
  H.paint()
  local composer = p._chat_composer
  H.tap(composer.input)
  H.paint()
  local keyboard = composer.input.keyboard
  t:eq(H.UIManager._window_stack[2].widget, keyboard)
  for _, letter in ipairs({ "h", "i" }) do
    local key = H.find(keyboard, function(w) return w.key == letter and w.callback end)
    t:check(key ~= nil, "the real keyboard exposes " .. letter)
    H.tap(key)
  end
  t:eq(composer:text(), "hi")
  t:eq(p._chat_draft, "hi")
  local dirty = H.dirty[#H.dirty]
  t:eq(dirty.widget, p._chat_page)
  t:eq(dirty.shown, true)
  H.paint()
  H.App.close(p)
end)

Runner.test("Unicode typing and the caret survive native transcript refreshes", function(t)
  H.reset()
  local p, s = plugin(), session()
  H.App.show(p, s, opts)
  H.paint()
  local page, composer = p._chat_page, p._chat_composer
  H.tap(composer.input)
  H.paint()
  local input, keyboard = composer.input, composer.input.keyboard
  H.UIManager:sendEvent(H.Event:new("TextInput", "Hello café\nNext line"))
  local position = input.charpos
  local flow = p._chat_scroll[1]
  s.status_plain = "Reading another file"
  s.on_update(s)
  H.stubs.drain(nil, { horizon = 2 })
  H.paint()
  t:eq(p._chat_scroll[1], flow, "progress updates reuse the reading bitmaps")
  s.transcript[#s.transcript + 1] = { kind = "assistant", text = "A new response while you type." }
  s.on_update(s)
  H.stubs.drain(nil, { horizon = 2 })
  H.paint()
  t:eq(p._chat_page, page)
  t:eq(p._chat_composer.input, input)
  t:eq(input.charpos, position)
  t:eq(input:getText(), "Hello café\nNext line")
  t:eq(input.keyboard, keyboard)
  t:eq(keyboard:isVisible(), true)
  t:eq(H.UIManager._window_stack[2].widget, keyboard)
  H.App.close(p)
end)

Runner.test("a physical keyboard can type immediately and send with Ctrl-Enter", function(t)
  H.reset()
  local p = plugin()
  local saved_keyboard, saved_input = H.Device.hasKeyboard, H.Device.hasKeyboardTextInput
  H.Device.hasKeyboard = function() return true end
  H.Device.hasKeyboardTextInput = function() return true end
  local sent
  p.run_task = function(_, text) sent = text end
  H.App.show(p, nil, opts)
  H.UIManager:sendEvent(H.Event:new("TextInput", "Typed on a physical keyboard"))
  t:eq(p._chat_composer:text(), "Typed on a physical keyboard")
  t:eq(p._chat_composer:is_keyboard_visible(), false)
  H.key("Enter", { Ctrl = true })
  H.stubs.drain(nil, { horizon = 0 })
  t:eq(sent, "Typed on a physical keyboard")
  H.App.close(p)
  H.Device.hasKeyboard, H.Device.hasKeyboardTextInput = saved_keyboard, saved_input
end)

Runner.test("structured answers render natively within one bounded preview", function(t)
  H.reset()
  local p, s = plugin(), session()
  s.state = "done"
  local text = "## Storage check\n\nYour device has room for more books.\n\n- Clear old downloads\n- Keep your notes\n\n> Back up anything you need.\n\n```sh\ndf -h\n```\n\n---\n\n"
    .. string.rep("Another paragraph that should remain in the full answer.\n\n", 100)
  s.transcript[#s.transcript + 1] = { kind = "assistant", text = text }
  H.App.show(p, s, opts)
  H.paint()
  local response = H.find(p._chat_page, function(w) return w.source_text == text end)
  t:check(response ~= nil)
  t:eq(response.truncated, true)
  t:check(response:getSize().h <= H.height / 2 + 30, "message bitmaps are bounded even with many paragraphs")
  t:eq(#H.UIManager._window_stack, 1, "formatting does not open an HTML viewer or popup")
  H.App.close(p)
end)

Runner.test("Close is tappable through a native keyboard and leaves no window behind", function(t)
  H.reset()
  local p = plugin()
  H.App.show(p, nil, opts)
  H.paint()
  local composer = p._chat_composer
  H.tap(composer.input)
  H.UIManager:sendEvent(H.Event:new("TextInput", "Keep this draft"))
  H.paint()
  H.tap(H.button(p._chat_page, "Close"))
  t:eq(p._chat_page, nil)
  t:eq(#H.UIManager._window_stack, 0)
  t:eq(composer.input.keyboard:isVisible(), false)
  t:eq(p._chat_draft, "Keep this draft")
  t:eq(H.text_input_active, false)
  H.App.show(p, nil, opts)
  H.paint()
  t:eq(p._chat_composer:text(), "Keep this draft")
  H.App.close(p)
end)

Runner.test("Back hides the keyboard, then closes the chat", function(t)
  H.reset()
  local p = plugin()
  H.App.show(p, nil, opts)
  H.paint()
  H.tap(p._chat_composer.input)
  H.paint()
  H.key("Back")
  t:eq(#H.UIManager._window_stack, 1)
  t:eq(p._chat_composer:is_keyboard_visible(), false)
  H.paint()
  H.key("Back")
  t:eq(#H.UIManager._window_stack, 0)
  t:eq(p._chat_page, nil)
end)

Runner.test("Send is tappable above the native keyboard and submits once", function(t)
  H.reset()
  local p = plugin()
  local sent, calls
  calls = 0
  p.run_task = function(_, text) sent, calls = text, calls + 1 end
  H.App.show(p, nil, opts)
  H.paint()
  H.tap(p._chat_composer.input)
  H.UIManager:sendEvent(H.Event:new("TextInput", "  Check my device  "))
  H.paint()
  local send = H.button(p._chat_page, "Send")
  H.tap(send)
  H.tap(send)
  t:eq(calls, 0)
  H.stubs.drain(nil, { horizon = 0 })
  t:eq(calls, 1)
  t:eq(sent, "Check my device")
  t:eq(p._chat_composer:text(), "")
  t:eq(p._chat_composer:is_keyboard_visible(), false)
  t:eq(#H.UIManager._window_stack, 1)
  H.paint()
  H.App.close(p)
end)

Runner.test("native CloseWidget saves the draft before freeing InputText", function(t)
  H.reset()
  local p = plugin()
  H.App.show(p, nil, opts)
  p._chat_composer:set_text("Before native cleanup")
  p._chat_composer:show_keyboard()
  H.UIManager:close(p._chat_page)
  t:eq(#H.UIManager._window_stack, 0)
  t:eq(p._chat_draft, "Before native cleanup")
  t:eq(p._chat_page, nil)
end)

Runner.test("a newly started session receives a fresh, empty composer", function(t)
  H.reset()
  local p = plugin()
  p.run_task = function(_, text)
    local next_session = session()
    next_session.transcript = { { kind = "user", text = text } }
    H.App.show(p, next_session, opts)
  end
  H.App.show(p, nil, opts)
  p._chat_composer:set_text("Start something new")
  H.paint()
  H.tap(H.button(p._chat_page, "Send"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(p._chat_composer:text(), "")
  t:eq(p._chat_draft, "")
  t:eq(#H.UIManager._window_stack, 1)
  H.App.close(p)
end)

Runner.test("native Close, Stop and Send hitboxes fit with the keyboard open", function(t)
  for _, size in ipairs({ { 320, 480, 1 }, { 600, 800, 1 }, { 800, 480, 1 }, { 1264, 1680, 2 } }) do
    H.reset()
    H.width, H.height, H.scale = size[1], size[2], size[3]
    local p, s = plugin(), session()
    H.App.show(p, s, opts)
    H.paint()
    H.tap(p._chat_composer.input)
    H.paint()
    local keyboard = p._chat_composer.input.keyboard
    local stop = H.button(p._chat_page, "Stop")
    t:check(stop.dimen.y + stop.dimen.h <= keyboard.dimen.y, "Stop is reachable with no draft")
    H.UIManager:sendEvent(H.Event:new("TextInput", "A follow-up"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    for _, label in ipairs({ "Close", "New chat", "Stop", "Send" }) do
      local button = H.button(p._chat_page, label)
      local d = button.dimen
      t:check(d.y >= 0 and d.y + d.h <= keyboard.dimen.y,
        label .. " stays above native keys at " .. size[1] .. "x" .. size[2])
      t:check(d.x >= 0 and d.x + d.w <= size[1], label .. " fits horizontally")
    end
    H.App.close(p)
  end
  H.width, H.height, H.scale = 600, 800, 1
end)

Runner.test("New chat is tappable during a run with the native keyboard open", function(t)
  H.reset()
  local p, s = plugin(), session()
  p.session = s
  local resets = 0
  p.reset_chat = function(self)
    resets = resets + 1
    self.session = nil
    s.cancelled = true
  end
  H.App.show(p, s, opts)
  p._chat_composer:set_text("An unsent reply to the previous chat")
  H.paint()
  H.tap(p._chat_composer.input)
  H.paint()
  local page, input = p._chat_page, p._chat_composer.input
  H.tap(H.button(page, "New chat"))
  t:eq(resets, 0)
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(resets, 1)
  t:eq(p.session, nil)
  t:eq(p._chat_session, nil)
  t:check(p._chat_page ~= page)
  t:eq(p._chat_composer:text(), "")
  t:eq(input:isKeyboardVisible(), false)
  t:eq(#H.UIManager._window_stack, 1)
  H.App.close(p)
end)

Runner.test("the composer grows for wrapped drafts and keeps its caret, width and keyboard", function(t)
  for _, size in ipairs({ { 320, 480, 1 }, { 600, 800, 1 }, { 800, 480, 1 }, { 1236, 1648, 2.08 } }) do
    H.reset()
    H.width, H.height, H.scale = unpack(size)
    local p = plugin()
    H.App.show(p, nil, opts)
    H.paint()
    local c, page = p._chat_composer, p._chat_page
    local field_width = c.field:getSize().w
    t:check(field_width >= math.min(H.width * 0.9, H.Screen:scaleBySize(660)), "the field uses available width")
    H.tap(c.input)
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    local input, keyboard, height = c.input, c.input.keyboard, c.input.height
    local text = string.rep("A longer café question with several wrapped lines. ", 20)
    H.UIManager:sendEvent(H.Event:new("TextInput", text))
    local caret = input.charpos
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    t:eq(p._chat_page, page)
    t:eq(p._chat_composer.input, input)
    t:eq(input.keyboard, keyboard)
    t:eq(c:text(), text)
    t:eq(input.charpos, caret, "reflow retains the Unicode insertion point")
    t:eq(c.field:getSize().w, field_width, "opening the keyboard cannot change composer width")
    if keyboard.dimen.y >= H.Screen:scaleBySize(280) then
      t:check(input.height > height, "long drafts expand when the screen has room")
    end
    t:check(c.field.dimen.y + c.field:getSize().h <= keyboard.dimen.y, "long drafts stay above the keys")
    local send = H.button(page, "Send").dimen
    t:check(send.x + send.w <= c.field.dimen.x + field_width, "Send remains inside the outline")
    c:set_text("Short again")
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    t:eq(input.height, height, "shortening a draft gives the space back to the chat")
    t:eq(#H.UIManager._window_stack, 2)
    H.App.close(p)
  end
  H.width, H.height, H.scale = 600, 800, 1
end)

Runner.test("Stop and Send follow draft edits while a response is running", function(t)
  H.reset()
  local p, s = plugin(), session()
  local stops = 0
  p.stop_session = function() stops = stops + 1 end
  H.App.show(p, s, opts)
  H.paint()
  local c = p._chat_composer
  H.tap(c.input)
  H.UIManager:sendEvent(H.Event:new("TextInput", "A follow-up café question"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:check(H.button(p._chat_page, "Send") ~= nil)
  t:check(H.button(p._chat_page, "Stop") ~= nil)
  c:set_text("")
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(H.find(p._chat_page, function(w) return w.text == "Send" and w.callback end), nil)
  H.tap(H.button(p._chat_page, "Stop"))
  H.stubs.drain(nil, { horizon = 0 })
  t:eq(stops, 1)
  H.App.close(p)
end)

Runner.test("narrow layouts keep the destination selector reachable through Tools", function(t)
  H.reset()
  H.width, H.height, H.scale = 320, 480, 1
  local p = plugin()
  H.App.show(p, nil, opts)
  p._chat_composer:set_text("Keep my draft")
  for _, name in ipairs({ "Menu", "Tools", "Commands run on" }) do
    H.paint()
    H.tap(H.button(p._chat_page, name))
    H.stubs.drain(nil, { horizon = 0 })
  end
  H.paint()
  t:check(H.button(p._chat_page, "This reader") ~= nil)
  t:check(H.button(p._chat_page, "Computer") ~= nil)
  t:eq(p._chat_draft, "Keep my draft")
  H.App.close(p)
  H.width, H.height, H.scale = 600, 800, 1
end)

Runner.test("composer mode, destination and model selections retain the draft", function(t)
  local Settings = require("koshell.core.settings")
  local before = Settings.values()
  local ok, err = pcall(function()
    H.reset()
    Settings.set("plan_mode", false)
    Settings.set("long_run", false)
    Settings.set("run_target", "bridge")
    Settings.set("model", "initial-test-model")
    local p, s = plugin(), session()
    p.session = s
    p.model_items = function()
      return { { text = "Second model", callback = function() Settings.set("model", "second-test-model") end } }
    end
    H.App.show(p, s, opts)
    p._chat_composer:set_text("Keep my draft while choosing")
    H.paint()
    H.tap(H.button(p._chat_page, "Agent"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    H.tap(H.button(p._chat_page, "Plan"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    t:eq(Settings.values().plan_mode, true)
    t:eq(p._chat_composer:text(), "Keep my draft while choosing")
    H.tap(H.button(p._chat_page, "Computer"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    H.tap(H.button(p._chat_page, "This reader"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    t:eq(Settings.run_target(Settings.values()), "device")
    t:eq(p._chat_composer:text(), "Keep my draft while choosing")
    H.tap(H.button(p._chat_page, "initial-test-model"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    H.tap(H.button(p._chat_page, "Second model"))
    H.stubs.drain(nil, { horizon = 0 })
    H.paint()
    t:eq(Settings.model(Settings.values()), "second-test-model")
    t:eq(p._chat_mode, "chat")
    t:eq(p._chat_composer:text(), "Keep my draft while choosing")
    H.App.close(p)
  end)
  for _, key in ipairs({ "plan_mode", "long_run", "run_target", "model" }) do Settings.set(key, before[key]) end
  if not ok then error(err) end
end)

Runner.test("Copy beneath an answer copies its text without opening the message", function(t)
  H.reset()
  local clipboard = H.Device.input.setClipboardText
  local copied
  H.Device.input.setClipboardText = function(text) copied = text end
  local ok, err = pcall(function()
    local p, s = plugin(), session()
    s.state = "done"
    s.transcript = { { kind = "assistant", text = "A complete café answer." } }
    H.App.show(p, s, opts)
    p._chat_composer:set_text("My next question")
    H.paint()
    H.tap(H.button(p._chat_page, "Copy"))
    H.paint()
    t:eq(copied, "A complete café answer.")
    t:eq(p._chat_mode, "chat")
    t:eq(p._chat_composer:text(), "My next question")
    H.App.close(p)
  end)
  H.Device.input.setClipboardText = clipboard
  if not ok then error(err) end
end)

Runner.test("recent chats open by identity and drawer controls stay visible while scrolling", function(t)
  H.reset()
  local Sessions = require("koshell.core.sessions")
  local saved = Sessions.list
  Sessions.list = function()
    local result = {}
    for index = 1, 12 do result[index] = { id = "chat-" .. index, title = "Conversation " .. index } end
    return result
  end
  local ok, err = pcall(function()
    local p = plugin()
    local opened
    p.open_saved_chat = function(_, record) opened = record.id end
    H.App.show_menu(p)
    H.paint()
    H.tap(H.button(p._chat_page, "Conversation 1"))
    H.stubs.drain(nil, { horizon = 0 })
    t:eq(opened, "chat-1")
    local settings = H.button(p._chat_page, "Settings")
    local y = settings.dimen.y
    t:check(y + settings.dimen.h <= H.height)
    p._chat_scroll._scroll_offset_y = p._chat_scroll._max_scroll_offset_y
    H.paint()
    t:eq(settings.dimen.y, y)
    H.tap(settings)
    H.stubs.drain(nil, { horizon = 0 })
    t:eq(p._chat_mode, "settings")
    H.App.close(p)
  end)
  Sessions.list = saved
  if not ok then error(err) end
end)

Runner.test("every settings category paints within narrow, landscape and Kindle screens", function(t)
  local Preferences = require("koshell.ui.preferences")
  for _, size in ipairs({ { 320, 480, 1 }, { 600, 800, 1 }, { 800, 480, 1 }, { 1236, 1648, 1.875 } }) do
    H.reset()
    H.width, H.height, H.scale = size[1], size[2], size[3]
    local p = plugin()
    for _, category in ipairs(Preferences.categories) do
      t:eq(H.App.show_switches(p, category.id), true, category.id .. " opens")
      H.paint()
      local scroll = p._chat_scroll
      t:eq(scroll._max_scroll_offset_x, 0, category.id .. " fits without horizontal scrolling")
      for _, name in ipairs({ "Back", "Close" }) do
        local d = H.button(p._chat_page, name).dimen
        t:check(d.x >= 0 and d.x + d.w <= H.width and d.y >= 0 and d.y + d.h <= H.height,
          name .. " fits " .. category.id .. " at " .. H.width .. "x" .. H.height)
      end
      H.tap(H.button(p._chat_page, "Close"))
      t:eq(#H.UIManager._window_stack, 0, "category close releases every native widget")
    end
  end
end)

Runner.test("native toggle and its row each flip once and retain scroll position", function(t)
  H.reset()
  H.width, H.height, H.scale = 600, 800, 1
  local Settings = require("koshell.core.settings")
  local previous = Settings.values().confirm_commands
  Settings.set("confirm_commands", true)
  local p = plugin()
  H.App.show_switches(p, "permissions")
  H.paint()
  local row = H.button(p._chat_page, "Ask before every command")
  local toggle = assert(H.find(row, function(w) return w.ges_events and w.ges_events.Flip end))
  H.tap(toggle)
  t:eq(Settings.values().confirm_commands, true, "a native control is not freed inside its tap")
  H.stubs.drain(nil, { horizon = 0 })
  t:eq(Settings.values().confirm_commands, false)
  H.paint()
  row = H.button(p._chat_page, "Ask before every command")
  H.tap(row)
  H.stubs.drain(nil, { horizon = 0 })
  t:eq(Settings.values().confirm_commands, true, "the label is also a large touch target")
  H.App.show_switches(p, "behavior")
  H.paint()
  local key = "save_sessions_remote"
  local original = Settings.values()[key]
  row = H.button(p._chat_page, "Keep the saved sessions on the machine")
  local scroll = p._chat_scroll
  local offset = math.min(scroll._max_scroll_offset_y, math.max(0, row.dimen.y - scroll.dimen.y - 20))
  scroll._scroll_offset_y = offset
  H.paint()
  H.tap(row)
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(Settings.values()[key], not original, "a scrolled native row changes the intended field")
  t:eq(p._chat_scroll._scroll_offset_y, offset, "changing a setting does not jump to the beginning")
  H.App.close(p)
  Settings.set("confirm_commands", previous)
  Settings.set(key, original)
end)

Runner.test("native navigation returns to the same chat with the draft intact", function(t)
  H.reset()
  H.width, H.height, H.scale = 600, 800, 1
  local p, s = plugin(), session()
  p.session = s
  H.App.show(p, s, opts)
  p._chat_composer:set_text("Keep my café draft")
  H.paint()
  H.tap(p._chat_composer.input)
  H.paint()
  H.tap(H.button(p._chat_page, "Menu"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(#H.UIManager._window_stack, 1, "the menu closes the outgoing keyboard")
  H.tap(H.button(p._chat_page, "Settings"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  H.tap(H.button(p._chat_page, "AI & models"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(p._chat_mode, "settings")
  H.key("Back")
  H.paint()
  t:check(H.button(p._chat_page, "AI & models") ~= nil, "Back returns to category selection")
  H.key("Back")
  H.paint()
  t:eq(p._chat_mode, "menu")
  H.tap(H.button(p._chat_page, "Chat"))
  H.stubs.drain(nil, { horizon = 0 })
  H.paint()
  t:eq(p._chat_session, s)
  t:eq(p._chat_composer:text(), "Keep my café draft")
  H.key("Esc")
  t:eq(#H.UIManager._window_stack, 0)
end)

Runner.group("Native viewport and teardown memory regressions")

Runner.test("progress retains one viewport and layout changes release its native buffer", function(t)
  H.reset()
  local p, s = plugin(), session()
  s.transcript = {}
  for index = 1, 8 do
    s.transcript[index] = { kind = "assistant", text = ("Harmless rendering fixture.\n"):rep(24) }
  end
  H.App.show(p, s, opts)
  H.paint()
  local scroll, buffer = p._chat_scroll, p._chat_scroll._bb
  t:check(buffer ~= nil, "a native scroll viewport must be allocated")
  for index = 1, 20 do
    H.stubs.clock = H.stubs.clock + 3
    s.status_plain = "Progress " .. index
    s.on_update(s)
    H.paint()
    t:eq(p._chat_scroll, scroll, "status reuses the viewport")
    t:eq(p._chat_scroll._bb, buffer, "status reuses its screen buffer")
  end
  s.transcript[#s.transcript + 1] = { kind = "assistant", text = "A new answer" }
  H.stubs.clock = H.stubs.clock + 3
  s.on_update(s)
  t:eq(scroll._bb, nil, "a retired viewport is freed before Lua GC")
  H.paint()
  scroll = p._chat_scroll
  H.tap(p._chat_composer.input)
  t:eq(scroll._bb, nil, "opening the keyboard releases the outgoing viewport")
  H.paint()
  scroll = p._chat_scroll
  H.App.close(p)
  t:eq(scroll._bb, nil, "Close releases the visible viewport")
  t:eq(#H.UIManager._window_stack, 0)
end)

Runner.test("closing a keyboard never builds another chat or editor viewport", function(t)
  local Panels = require("koshell.ui.panels")
  local Scrollable = require("ui/widget/container/scrollablecontainer")
  local ScrollText = require("ui/widget/scrolltextwidget")
  for _, editing in ipairs({ false, true }) do
    H.reset()
    local p = plugin()
    H.App.show(p, nil, opts)
    if editing then Panels.editor(p, { title = "Test editor", input = "Keep my draft", keyboard = false }) end
    H.paint()
    local composer = p._chat_composer
    H.tap(composer.input)
    H.paint()
    local original_scroll, original_text = Scrollable.new, ScrollText.new
    local builds = 0
    Scrollable.new = function(self, fields) builds = builds + 1 return original_scroll(self, fields) end
    ScrollText.new = function(self, fields) builds = builds + 1 return original_text(self, fields) end
    local original_close = composer.input.onCloseKeyboard
    composer.input.onCloseKeyboard = function(input)
      t:eq(composer.closed, true, "the composer is closed before callbacks can reenter")
      return original_close(input)
    end
    H.App.close(p)
    Scrollable.new, ScrollText.new = original_scroll, original_text
    t:eq(builds, 0, "keyboard dismissal cannot rebuild a closing page")
    t:eq(#H.UIManager._window_stack, 0)
    t:eq(composer:is_keyboard_visible(), false)
  end
end)

dofile(here .. "unified_ui_tests.lua")(H, Runner, plugin, session, opts)
dofile(here .. "feature_ui_tests.lua")(H, Runner, opts)
dofile(here .. "title_ui_tests.lua")(H, Runner, opts)
os.exit(Runner.report())
