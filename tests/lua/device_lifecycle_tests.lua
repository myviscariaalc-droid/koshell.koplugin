local Runner = require("runner")
local stubs = require("stubs")
local Exec = require("koshell.device.exec")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")

local function read(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local text = file:read(4096)
  file:close()
  return text
end

local function alive(pid)
  local stat = read("/proc/" .. tostring(pid) .. "/stat")
  local state = stat and stat:match("%) (%a) ")
  return state ~= nil and state ~= "Z" and state ~= "X"
end

Runner.group("Device jobs: recovery and child process cancellation")

local function recovered_job(t)
  local values = Util.merge(Settings.defaults, {
    device_work_dir = stubs.settings_dir, device_command_timeout = 15,
  })
  local pid_path = stubs.settings_dir .. "/resistant-child.pid"
  local id, child, sweep
  local ok, err = pcall(function()
    Exec.start(values, { command = "sh -c 'trap \"\" TERM; while :; do sleep 1; done' &\n"
      .. "echo $! > " .. Util.shell_quote(pid_path) .. "\nwait" }, function(started, job_id, start_err)
      assert(started, start_err)
      id = job_id
    end)
    os.execute("sleep 0.3")
    child = assert(tonumber(read(pid_path)), "the controlled child did not start")
    t:eq(alive(child), true)
    Exec.reset()
    local result
    Exec.poll(values, id, {}, function(polled, data, poll_err)
      assert(polled, poll_err)
      result = data
    end)
    t:eq(result.running, true)
    t:eq(result.cwd, stubs.settings_dir, "recovery preserves the original directory")
    Exec.reset()
    Exec.kill(values, id, function(killed, data, kill_err)
      assert(killed, kill_err)
      t:eq(data.stopped, true)
    end, function(delay, callback)
      t:eq(delay, 3)
      sweep = callback
    end)
    os.execute("sleep 0.2")
    assert(sweep, "Stop did not arrange its child-process sweep")()
    os.execute("sleep 0.2")
    t:eq(alive(child), false, "the child is stopped even after its parent exited")
    Exec.poll(values, id, {}, function(polled, data)
      t:eq(polled, true)
      t:eq(data.running, false)
      t:eq(data.status, "stopped")
    end)
  end)
  if sweep then pcall(sweep) end
  if child and alive(child) then os.execute("kill -KILL " .. tostring(child) .. " 2>/dev/null") end
  os.remove(pid_path)
  assert(ok, err)
end

if jit.os == "Linux" then
  Runner.test("a recovered device job keeps its directory and Stop kills a TERM-resistant child", recovered_job)
end

Runner.test("device recovery rejects paths outside the plugin's job id format", function(t)
  for _, id in ipairs({ "device:../../other", "device:1-2/other", "../pid", "device:-1-2" }) do
    Exec.poll({}, id, {}, function(ok) t:eq(ok, false) end)
    Exec.kill({}, id, function(ok) t:eq(ok, false) end)
  end
end)
