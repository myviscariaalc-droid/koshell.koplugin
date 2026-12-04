-- The Send callback must not crash KOReader, lose text, or fire twice.
local Runner = require("runner")
local stubs = require("stubs")
local Dialogs = require("koshell.ui.dialogs")

local function reset()
  stubs.reset_ui()
  Dialogs.hide_status()
  Dialogs._quiet = false
end

local function send(dialog)
  dialog.buttons[1][2].callback()
end

Runner.group("Send button lifecycle")

Runner.test("task input and keyboard are shown exactly once", function(t)
  reset()
  local InputDialog = require("ui/widget/inputdialog")
  local previous = InputDialog.onShowKeyboard
  local keyboards = 0
  InputDialog.onShowKeyboard = function() keyboards = keyboards + 1 end
  local ok, dialog = pcall(Dialogs.ask, { input = "test", on_submit = function() end })
  InputDialog.onShowKeyboard = previous
  t:eq(ok, true)
  local shows = 0
  for _, widget in ipairs(stubs.shown) do
    if widget == dialog then shows = shows + 1 end
  end
  t:eq(shows, 1, "input_sheet owns the show lifecycle")
  t:eq(keyboards, 1, "the keyboard is not opened twice")
  dialog.buttons[1][1].callback()
end)

Runner.test("Send snapshots input before closing and starts exactly once on the next tick", function(t)
  reset()
  local calls, reads, received = 0, 0, nil
  local dialog = Dialogs.ask{
    input = "  hello Kindle  ",
    on_submit = function(text) calls = calls + 1 received = text end,
  }
  dialog.getInputText = function(self)
    assert(not self._closed, "a closed native buffer was read")
    reads = reads + 1
    return self.input
  end
  send(dialog)
  t:eq(dialog._closed, true)
  t:eq(calls, 0, "session startup is outside the button's paint callback")
  send(dialog)
  t:eq(reads, 1, "a duplicate tap never reads a freed input widget")
  stubs.drain(nil, { horizon = 1 })
  t:eq(calls, 1)
  t:eq(received, "hello Kindle")
end)

Runner.test("a failed submission is contained and keeps the typed message", function(t)
  reset()
  local calls = 0
  local dialog = Dialogs.ask{
    title = "Continue the chat", multiline = true, input = "do not lose these words",
    on_submit = function() calls = calls + 1 error("test startup failure") end,
  }
  send(dialog)
  local ok = pcall(stubs.drain, nil, { horizon = 1 })
  t:eq(ok, true, "submission errors do not escape into KOReader's UI loop")
  t:eq(calls, 1, "the failed task is not automatically retried")
  local recovered = stubs.last_widget_of("inputdialog")
  t:check(recovered ~= dialog, "a fresh input widget replaces the closed one")
  t:eq(recovered.input, "do not lose these words")
  t:eq(recovered.title, "Continue the chat")
  t:contains(stubs.last_widget_of("infomessage").text, "could not send")
  recovered.buttons[1][1].callback()
end)

Runner.test("empty messages stay editable, but an empty resume can still be sent", function(t)
  reset()
  local calls = 0
  local dialog = Dialogs.ask{ input = "   ", on_submit = function() calls = calls + 1 end }
  send(dialog)
  t:eq(dialog._closed, nil)
  t:eq(calls, 0)
  t:eq(#stubs.pending, 0)
  dialog.buttons[1][1].callback()
  local resumed
  local resume = Dialogs.ask{ input = "   ", allow_empty = true,
    on_submit = function(text) resumed = text end }
  send(resume)
  stubs.drain(nil, { horizon = 1 })
  t:eq(resumed, "")
end)

Runner.test("Send after Cancel cannot read or submit the closed dialog", function(t)
  reset()
  local calls = 0
  local dialog = Dialogs.ask{ input = "test", on_submit = function() calls = calls + 1 end }
  dialog.buttons[1][1].callback()
  dialog.getInputText = function() error("this closed widget must not be read") end
  t:eq(pcall(send, dialog), true)
  stubs.drain(nil, { horizon = 1 })
  t:eq(calls, 0)
end)

Runner.test("an unreadable input widget reports an error instead of crashing", function(t)
  reset()
  local calls = 0
  local dialog = Dialogs.ask{ input = "test", on_submit = function() calls = calls + 1 end }
  dialog.getInputText = function() error("test invalid native input buffer") end
  t:eq(pcall(send, dialog), true)
  t:eq(calls, 0)
  t:contains(stubs.last_widget_of("infomessage").text, "could not read")
  dialog.buttons[1][1].callback()
end)

reset()
