return function(H, Runner, make_plugin, make_session, options)
  local Panels = require("koshell.ui.panels")
  local Dialogs = require("koshell.ui.dialogs")
  local Settings = require("koshell.core.settings")
  local Refresh = require("koshell.ui.refresh")
  local function drain() H.stubs.drain(nil, { horizon = H.stubs.clock }) end
  local function click(page, text) H.paint() H.tap(H.button(page, text)) drain() H.paint() end
  local function start()
    H.reset()
    H.width, H.height, H.scale = 600, 800, 1
    local p = make_plugin()
    H.App.show(p, nil, options)
    return p
  end

  Runner.group("Unified pages: clipboard, decisions, navigation and e-ink")

  Runner.test("a secret can be pasted, revealed, hidden and saved without extra windows", function(t)
    local p = start()
    local clipboard = "  replacement-test-key\n"
    local old_get, old_set = H.Device.input.getClipboardText, H.Device.input.setClipboardText
    H.Device.input.getClipboardText = function() return clipboard end
    H.Device.input.setClipboardText = function(text) clipboard = text end
    local saved
    local page = Panels.editor(p, { title = "API key", input = "old-test-key", secret = true,
      on_submit = function(text) saved = text return true end })
    H.paint()
    t:eq(#H.UIManager._window_stack, 2, "only one page plus its own keyboard")
    click(page, "Paste")
    t:eq(page:getInputText(), "replacement-test-key")
    t:eq(page._composer.input.text_type, "password")
    t:check(not tostring(page._notice):find("test-key", 1, true), "notices never echo a key")
    click(page, "Show")
    t:eq(page._composer.input.text_type, "text")
    click(page, "Hide")
    t:eq(page._composer.input.text_type, "password")
    local keyboard = page._composer.input.keyboard
    click(page, "Save")
    t:eq(saved, "replacement-test-key")
    t:eq(p._chat_mode, "chat")
    t:eq(#H.UIManager._window_stack, 1, "Save returns to the parent and removes the keyboard")
    t:eq(keyboard:isVisible(), false)
    t:eq(Panels.copy("café 日本語"), true)
    t:eq(Panels.clipboard(), "café 日本語", "native clipboard functions receive the text, not a self argument")
    H.App.close(p)
    H.Device.input.getClipboardText, H.Device.input.setClipboardText = old_get, old_set
  end)

  Runner.test("editors keep exits and Save above the keyboard at different screen sizes", function(t)
    for _, size in ipairs({ {480,640,1}, {600,800,1}, {800,600,1}, {1236,1648,2} }) do
      local p = start()
      H.width, H.height, H.scale = unpack(size)
      local page = Panels.editor(p, {title="API key", secret=true, description="Paste your key, then save.", on_submit=function() return true end})
      H.paint()
      local keyboard_y = H.height - page._composer:keyboard_height()
      for _, name in ipairs({"Back","Close","Paste","Save"}) do
        local d = H.button(page,name).dimen
        t:check(d.x >= 0 and d.x + d.w <= H.width, name .. " stays inside the screen")
        t:check(d.y >= 0 and d.y + d.h <= keyboard_y, name .. " stays above the keyboard")
      end
      click(page, "Close")
      t:eq(#H.UIManager._window_stack, 0)
    end
  end)

  Runner.test("rejected edits and duplicate Save taps preserve exactly-once submission", function(t)
    local p, calls = start(), 0
    local page = Panels.editor(p, {title="A setting", input="keep this", on_submit=function()
      calls = calls + 1 return false, "Could not save"
    end})
    H.paint()
    local save = H.button(page,"Save")
    H.tap(save) H.tap(save) drain() H.paint()
    t:eq(calls, 1)
    t:eq(page:getInputText(), "keep this")
    t:eq(p._chat_page, page)
    t:eq(page._notice, "Could not save")
    click(page,"Back")
    t:eq(p._chat_mode,"chat")
    t:eq(#H.UIManager._window_stack,1)
    H.App.close(p)
  end)

  Runner.test("numbers use real decimal units and reject invalid input in place", function(t)
    local p, saved = start(), nil
    local page = Panels.number(p, { title="Temperature", value=20, min=0,max=200,scale=100,
      on_submit=function(value) saved=value return true end })
    t:eq(page:getInputText(),"0.2")
    page:setInputText("3")
    click(page,"Save")
    t:eq(saved,nil)
    t:eq(p._chat_page,page)
    page:setInputText("0.29")
    click(page,"Save")
    t:check(math.abs(saved - 29) < 0.00001)
    H.App.close(p)
  end)

  Runner.test("required prompts resolve once and Close never leaves the agent waiting", function(t)
    local p, runs, stops = start(), 0, 0
    local page = Dialogs.approve({summary="This reader: uname -m",detail="uname -m",risk="low"}, {
      run=function() runs=runs+1 end, stop=function() stops=stops+1 end,
    },p)
    H.paint()
    H.tap(H.button(page,"Run")) H.tap(H.button(page,"Run")) drain()
    t:eq(runs,1) t:eq(stops,0)
    t:eq(#H.UIManager._window_stack,1)
    page = Dialogs.approve({summary="Review",detail="pwd"}, {stop=function() stops=stops+1 end},p)
    click(page,"Close")
    t:eq(stops,1) t:eq(#H.UIManager._window_stack,0)
    local deferred = Dialogs.approve({summary="Pending step",detail="pwd"}, {run=function() runs=runs+1 end},p)
    t:eq(deferred,nil)
    t:eq(#H.UIManager._window_stack,0,"a background question never reopens a closed app")
    H.App.show(p,nil,options)
    t:eq(p._chat_mode,"viewer")
    click(p._chat_page,"Run")
    t:eq(runs,2)
    H.App.close(p)
  end)

  Runner.test("typed answers can return to the choices and confirmations honor dismissal", function(t)
    local p, answers, declined = start(), {}, 0
    local page = Dialogs.ask_choice({question="Where should these notes go?",options={"Reading","Projects"}}, {
      answer=function(value) answers[#answers+1]=value end,
      typed=function(value) answers[#answers+1]=value end,
      closed=function() declined=declined+1 end,
    },p)
    click(page,"Type an answer")
    t:eq(p._chat_mode,"editor")
    click(p._chat_page,"Back")
    t:eq(declined,0,"Back from typing returns to the unanswered choices")
    click(p._chat_page,"Reading")
    t:eq(answers[1],"Reading")
    t:eq(declined,0)
    local yes,no=0,0
    page=Dialogs.confirm("Delete this test record?",function()yes=yes+1 end,function()no=no+1 end)
    click(page,"Back")
    t:eq(yes,0) t:eq(no,1)
    H.App.close(p)
  end)

  Runner.test("notices and background completion stay in the page the reader chose", function(t)
    local p = start()
    local s=make_session() s.plugin=p p.session=s
    H.App.show_menu(p)
    local page=p._chat_page
    H.paint()
    Dialogs.toast("Saved.")
    t:eq(page._notice,"Saved.") t:eq(#H.UIManager._window_stack,1)
    s.state="done"
    Dialogs.finished(s,{})
    t:eq(p._chat_page,page)
    H.App.close(p)
    Dialogs.failed(s,"A harmless simulated error",{})
    t:eq(#H.UIManager._window_stack,0)
  end)

  Runner.test("status-only updates refresh a small region and periodic cleaning is bounded", function(t)
    local p=start()
    local s=make_session() s.plugin=p p.session=s
    H.App.show(p,s,options) H.paint()
    local old = p._chat_scroll[1]
    H.dirty={}
    s.status_plain="Waiting for more output"
    H.stubs.clock=3
    s.on_update(s)
    t:eq(p._chat_scroll[1],old,"status keeps transcript bitmaps")
    local call=H.dirty[#H.dirty]
    t:check(call and call.region and call.region.h < H.height/3,"only the status strip requests an e-ink refresh")
    p._ui_page_changes=0 H.dirty={}
    for index=1,Refresh.CLEAN_EVERY do Refresh.page(p,p._chat_page) end
    local cleans=0
    for _,value in ipairs(H.dirty) do if value.kind=="flashui" then cleans=cleans+1 end end
    t:eq(cleans,1)
    Refresh.clean(p)
    t:eq(H.dirty[#H.dirty].kind,"flashui")
    H.App.close(p)
  end)
end
