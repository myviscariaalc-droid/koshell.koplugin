-- Regressions for the unified menu, complete exports and responsive terminal.
local Runner = require("runner")
local stubs = require("stubs")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Export = require("koshell.ui.export")
local Viewer = require("koshell.ui.viewer")
local Terminal = require("koshell.ui.terminal")

Runner.group("Menu, exports and terminal reliability")

Runner.test("settings categories cover every editable field once", function(t)
  local Preferences = require("koshell.ui.preferences")
  local App = require("koshell.ui.app")
  local counts = {}
  for _, keys in pairs(Preferences.category_keys) do
    for _, key in ipairs(keys) do counts[key] = (counts[key] or 0) + 1 end
  end
  for key in pairs(Preferences.metadata(App)) do
    t:eq(counts[key], 1, key .. " has one home in Settings")
  end
end)

Runner.test("rejected sends, resumes and slash commands leave the draft editable", function(t)
  local App = require("koshell.ui.app")
  for _, mode in ipairs({ "send", "resume", "command" }) do
    stubs.reset_ui()
    local plugin = { run_task = function() return false end,
      resume_session = function() return false end }
    local session = mode == "resume" and { interrupted = true,
      state = "interrupted", transcript = {}, is_over = function() return false end } or nil
    App.show(plugin, session, {})
    local text = mode == "command" and "/not-a-command" or "Keep this draft"
    plugin._chat_composer:set_text(text)
    plugin._chat_page:onSendMessage()
    stubs.drain(nil, { horizon = 0 })
    t:eq(plugin._chat_composer:text(), text, mode .. " retains editable input")
    t:eq(plugin._chat_draft, text)
    App.close(plugin)
  end
end)

Runner.test("the grouped API key editor uses and updates the chosen provider's own key", function(t)
  stubs.reset_ui()
  local App = require("koshell.ui.app")
  local original = Settings.values()
  local plugin = {}
  local edited
  plugin.edit_text = function(self, key, options) edited = options end
  local ok, err = pcall(function()
    Settings.set("provider", "openai")
    Settings.set("api_key", "")
    Settings.set("provider_keys", { openai = "old-test-key", deepseek = "keep-test-key" })
    App.show_switches(plugin, "ai")
    local function find(widget)
      if widget.text == "API key" and widget.callback then return widget end
      for _, child in ipairs(widget) do local result = find(child) if result then return result end end
    end
    assert(find(plugin._chat_page)).callback()
    stubs.drain(nil, { horizon = 0 })
    t:eq(edited.input, "old-test-key", "the editor reflects the effective saved key")
    edited.save("replacement-test-key")
    local values = Settings.values()
    t:eq(Settings.api_key(values), "replacement-test-key")
    t:eq(values.provider_keys.deepseek, "keep-test-key", "other providers keep their own keys")
    t:eq(values.api_key, "", "a generic key cannot shadow provider-specific values")
  end)
  App.close(plugin)
  for _, key in ipairs({ "provider", "api_key", "provider_keys" }) do Settings.set(key, original[key]) end
  assert(ok, err)
end)

Runner.test("long exports preserve paragraphs, code, Unicode and both same-second files", function(t)
  local answer = string.rep("Read this entire paragraph. café 日本語 🌿\n\n", 100)
    .. "```sh\nprintf '%s\\n' complete\n```\nThe final sentence."
  local session = { prompt = "export reliability", transcript = {
    { kind = "user", text = "Keep all of it." },
    { kind = "assistant", text = answer },
  } }
  local original_date = os.date
  os.date = function() return "20990101-000000" end
  local paths = {}
  local ok, err = pcall(function()
    for index = 1, 2 do
      local path, failure = Export.to_file(session, "/tmp")
      assert(path, failure)
      paths[#paths + 1] = path
      local file = assert(io.open(path, "rb"))
      local text = file:read("*a")
      file:close()
      t:contains(text, answer, "every stored byte survived export")
    end
    t:check(paths[1] ~= paths[2], "two exports never overwrite each other")
  end)
  os.date = original_date
  for _, path in ipairs(paths) do os.remove(path) end
  assert(ok, err)
end)

Runner.test("export reports a final flush failure and removes the incomplete file", function(t)
  local original_open, original_remove = io.open, os.remove
  local removed
  io.open = function(path, mode)
    if mode == "rb" then return nil end
    return { write = function(self) return self end,
      close = function() return nil, "disk full on flush" end }
  end
  os.remove = function(path) removed = path return true end
  local ok, err = pcall(function()
    local path, message = Export.to_file({ transcript = { { kind = "assistant", text = "full answer" } } }, "/tmp")
    t:eq(path, nil)
    t:contains(message, "disk full on flush")
    t:check(removed ~= nil)
  end)
  io.open, os.remove = original_open, original_remove
  assert(ok, err)
end)

local function valid_utf8(text)
  local chars = {}
  for char in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do chars[#chars + 1] = char end
  return table.concat(chars) == text
end

Runner.test("viewer previews keep complete UTF-8 edges and the requested end", function(t)
  local text = "Beginning\n" .. string.rep("café 日本語 🌿\n", 20) .. "Newest ending"
  for limit = 1, 65 do
    local head = Viewer.preview(text, limit, false)
    local tail = Viewer.preview(text, limit, true)
    t:check(valid_utf8(head), "complete first edge at " .. limit)
    t:check(valid_utf8(tail), "complete last edge at " .. limit)
  end
  t:contains(Viewer.preview(text, 80), "Beginning")
  t:contains(Viewer.preview(text, 80, true), "Newest ending")
end)

Runner.test("nested viewer controls work and distinguish an action from leaving", function(t)
  stubs.reset_ui()
  local called, reason = 0, nil
  local dialog = require("koshell.ui.dialogs").view{ text = "test", buttons = { {
    { text = "Next", callback = function() called = called + 1 end },
    { text = "Close", is_close = true },
  } }, on_close = function(value) reason = value end }
  t:eq(#dialog.buttons_table, 1, "no duplicate Close or missing nested buttons")
  dialog.buttons_table[1][1].callback()
  -- The lightweight manager only records closes; deliver native teardown.
  dialog:onCloseWidget()
  t:eq(called, 1)
  t:eq(reason, "action", "Another command must not mark a terminal closed")
  stubs.reset_ui()
end)

local function terminal(opts)
  stubs.reset_ui()
  return Terminal.new({}, Util.merge({
    values = Util.merge(Settings.defaults, { run_target = "device", device_work_dir = "/tmp" }),
    client = { health = function() error("device terminal contacted the bridge") end },
    dialogs = { status = function() end, hide_status = function() end, toast = function() end },
    viewer = function(spec) return spec end,
  }, opts or {}))
end

Runner.test("device terminal opens offline and repeated Run callbacks execute once", function(t)
  local calls, sent = 0, nil
  local term = terminal{ device_exec = {
    run = function(command, callback)
      calls, sent = calls + 1, command
      callback(true, { status = "done", exit_code = 0, stdout = "whole output" })
    end,
  } }
  term:start()
  local box = stubs.last_widget_of("inputdialog")
  t:check(box ~= nil, "no bridge needed to open the device terminal")
  box.input = "  df -h  "
  local run = box.buttons[1][3].callback
  run()
  run()
  t:eq(calls, 0, "execution starts after native gesture dispatch")
  stubs.drain(nil, { horizon = 0 })
  t:eq(calls, 1)
  t:eq(sent, "df -h")
  t:eq(term.closed, false, "running a command did not leave the terminal")
  term:prompt()
  box = stubs.last_widget_of("inputdialog")
  box.buttons[2][1].callback()
  t:eq(box:getInputText(), "df -h", "last command can be edited before rerunning")
  box.buttons[1][1].callback()
  t:eq(term.closed, true)
  run()
  stubs.drain(nil, { horizon = 0 })
  t:eq(calls, 1, "a stale control cannot start another command")
end)

Runner.test("switching terminal target keeps an unsent command", function(t)
  local term = terminal{ device_exec = {} }
  term:start()
  local box = stubs.last_widget_of("inputdialog")
  box.input = "echo café"
  box.buttons[1][2].callback()
  stubs.drain(nil, { horizon = 0 })
  box = stubs.last_widget_of("inputdialog")
  t:eq(term.target, "bridge")
  t:eq(box:getInputText(), "echo café")
  box.buttons[1][1].callback()
end)

Runner.test("device jobs use configured folder, bounded streaming and device Stop", function(t)
  local poll_callback, killed, spec = nil, 0, nil
  local term = terminal{ device_exec = {
    start = function(values, args, callback)
      t:eq(values.device_work_dir, "/tmp")
      t:eq(values.device_command_timeout, Settings.defaults.device_command_timeout)
      callback(true, { job_id = "device:test" })
    end,
    poll = function(values, id, offsets, callback) poll_callback = callback end,
    kill = function(values, id, callback)
      killed = killed + 1
      t:eq(id, "device:test")
      callback(true, {})
    end,
  }, viewer = function(value) spec = value return value end }
  term:run("sleep 30")
  t:check(spec and spec.buttons[2].text == "Stop this command", "a running device job has an exit and a Stop control")
  local job = term.job
  for index = 1, 100 do term:_append_output(job, "stdout", string.rep("x", 2000)) end
  t:check(#table.concat(job.stdout) <= term.values.max_result_chars + 100, "streamed output stays bounded before completion")
  t:eq(job.output_cut, true)
  term:stop_running()
  t:eq(killed, 1)
  t:eq(term.busy, false)
  local log = term:log_text()
  poll_callback(true, { running = true, stdout = "late response" })
  t:eq(term:log_text(), log, "late polls cannot resurrect a stopped job")
end)

Runner.test("a failed Stop keeps the job available to check or stop again", function(t)
  local term = terminal{ values = Util.merge(Settings.defaults, { run_target = "bridge" }),
    client = {
      exec = function(values, args, callback) callback(true, { job_id = "bridge:test" }) end,
      job = function() end,
      kill = function(values, id, callback) callback(false, nil, "connection lost") end,
    } }
  term:run("sleep 30")
  term:stop_running()
  t:eq(term.busy, true)
  t:eq(term.job.id, "bridge:test")
  t:contains(term:log_text(), "connection lost")
  t:not_contains(term:log_text(), "stopped by the reader")
end)


Runner.group("Reader destination: real executor contract and existing chats")

Runner.test("the terminal polls the string id returned by the reader executor", function(t)
  local polls, bridge_calls = 0, 0
  local term = terminal{ device_exec = {
    start = function(values, options, callback) callback(true, "device:actual-contract") end,
    poll = function(values, id, offsets, callback)
      polls = polls + 1
      t:eq(id, "device:actual-contract")
      callback(true, { running=false, status="done", exit_code=0, stdout="Kindle output", stdout_offset=13 })
    end,
  }, client={ exec=function() bridge_calls=bridge_calls+1 end } }
  t:eq(term:run("uname -m"), true)
  t:eq(polls, 1)
  t:eq(bridge_calls, 0)
  t:eq(term.busy, false)
  t:eq(term.job, nil)
  t:contains(term:log_text(), "Kindle output")
end)

Runner.test("a malformed start response cannot leave the terminal permanently busy", function(t)
  for _, reply in ipairs({{}, {job_id=""}, false}) do
    local term = terminal{device_exec={ start=function(values, options, callback) callback(true,reply) end,
      poll=function() error("an invalid id reached the poller") end }}
    term:run("pwd")
    t:eq(term.busy,false)
    t:eq(term.job,nil)
    t:contains(term:log_text(), "did not return a job id")
  end
end)

Runner.test("reader-only sessions do not expose or call Pi filesystem tools", function(t)
  local Tools = require("koshell.agent.tools")
  local values = Util.merge(Settings.defaults,{run_target="device"})
  local offered={}
  for _, spec in ipairs(Tools.for_api(values)) do offered[spec["function"].name]=true end
  t:eq(offered.run_shell,true)
  for name in pairs(Tools.BRIDGE_FILES) do
    t:eq(offered[name],nil,name .. " would operate on the wrong filesystem")
    local replied
    Tools.run(values,{name=name,args={path="/tmp/example"}},function(ok,data,err)
      replied=true t:eq(ok,false) t:contains(err,"This reader is selected")
    end)
    t:eq(replied,true)
  end
  t:eq(offered.web_search,true,"reader commands retain web search")
  t:eq(offered.fetch_page,true,"reader commands retain page reading")
  t:eq(Settings.run_target({run_target="typo"}),"bridge","an unknown choice never grants both machines")
  local prompt=require("koshell.agent.prompt").system(values,{host="pi",cwd="/home/pi"},{})
  t:contains(prompt,"Selected machine: this e-reader itself")
  t:check(not prompt:find("Machine: pi",1,true))
end)

Runner.test("reader-only startup skips the bridge and existing chats adopt changed destinations", function(t)
  local Loop=require("koshell.agent.loop")
  local began
  local s=Loop.new({}, {values=Util.merge(Settings.defaults,{run_target="device"}),
    client={health=function() error("reader startup contacted the bridge") end},
    dialogs={status=function() end}, schedule=function() end})
  s._begin=function(_,text) began=text end
  s:_load_machine("check this reader")
  t:eq(began,"check this reader")
  s.values.run_target="bridge"
  s.remembered={old_approval=true} s.round_allow=true s.log_built=9
  s:apply_settings(Util.merge(s.values,{run_target="device"}))
  t:eq(s.values.run_target,"device")
  t:eq(s.remembered.old_approval,nil)
  t:eq(s.round_allow,nil)
  t:eq(s.log_built,nil)
  local decision=require("koshell.agent.policy").evaluate({name="run_shell",args={command="pwd",target="bridge"}},s.values,{})
  t:eq(decision.run_target,"device")
  local refused
  s.can_act=function() return true end
  s._answer_call=function(_,call,ok,data,err) refused=err t:eq(ok,false) end
  s:_run_call({name="run_shell",args={command="pwd",target="bridge"}},{run_target="bridge"})
  t:contains(refused,"destination changed")
end)

Runner.test("poll failures retain the device job and duplicate checks do not overlap", function(t)
  local callback, polls, shown = nil, 0, nil
  local term = terminal{ device_exec = {
    start = function(values, options, done) done(true, "device:retry") end,
    poll = function(values, id, offsets, done) polls=polls+1 callback=done end,
  }, viewer=function(spec) shown=spec return spec end }
  term:run("uname -m")
  term:_poll() term:_poll()
  t:eq(polls,1)
  callback(false,nil,"temporary poll failure")
  t:eq(term.busy,true)
  t:eq(term.job.id,"device:retry")
  term:_poll()
  t:eq(polls,2)
  callback(true,{running=true,stdout="live output",stdout_next=11})
  t:contains(shown.text,"live output")
  t:eq(require("koshell.device.exec").default_cwd({device_work_dir="/"}),"/")
end)

return true
