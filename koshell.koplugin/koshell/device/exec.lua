--[[--
Run a shell command on the e-reader itself (the device), as opposed to on the
machine behind the bridge. This is how the AI can inspect the reader it is
running on — battery, storage, KOReader files, the KOReader source tree itself —
without needing the bridge at all.

A device command is a *job*, not a blocking call. The old implementation ran a
synchronous `Trapper:dismissablePopen` and handed one blob back when it
finished: perfect for `df -h`, fatal for `make`, because the UI loop cannot be
held for a build, and once output starts KOReader's popen cannot be cancelled
until the command ends. That shape is exactly what a long reader-side project
used to crash on.

So this module is deliberately shaped like the bridge's client:

  DeviceExec.start(values, options, on_started)  -> job id, immediately
  DeviceExec.poll(values, job_id, offsets)       -> what is new, running or not
  DeviceExec.kill(values, job_id)                -> stop it

The command runs in a background shell writing to files under KOShell's own
settings directory, so polling is cheap, cancellation is real, and a crashed
KOReader leaves a readable record behind. Nothing here spends a token.
]]--

local DataStorage = require("datastorage")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi or type(ffi) ~= "table" then ffi = nil end
if ffi then
  -- Signals are a POSIX C call. pcall so a build without libc symbols still
  -- loads; pid checks then fall back to /bin/kill.
  pcall(ffi.cdef, [[
    int kill(int pid, int signal);
  ]])
end

local DeviceExec = {}

--- Device job ids are recognisable from their shape, so a local poll or kill
--- never goes to the bridge by mistake.
DeviceExec.JOB_PREFIX = "device:"

--- Defaults a device command runs with when the reader has not chosen a
--- working directory. KOReader's settings directory always exists and is
--- writable; it is not the answer for a build (set "Working directory on this
--- reader" for that), it is only a safe place rather than "/".
DeviceExec.DEFAULT_TIMEOUT = 900

--- Per-stream output budget on the device. This is a memory guard, not a
--- presentation cap: the model's own max_result_chars comes second, but a
--- compiler that prints 200 MB must not be able to accumulate in RAM on an
--- e-reader. Beyond this the poll says what it dropped; `head`, `tail` and
--- `grep` are how a command asks for less.
DeviceExec.OUTPUT_CAP = 256 * 1024

--- How long a finished job's files are kept for check_job/kill_job after the
--- session stopped polling it. Device jobs are local, so leaving them forever
--- would slowly fill the reader's flash.
DeviceExec.KEEP_SECONDS = 24 * 60 * 60

--- How many job states stay in memory. A job state is a handful of strings, but
--- A long run can start hundreds of steps; there is no reason to retain them all.
DeviceExec.MAX_JOB_STATES = 24

--- How long a job whose process has vanished but which has not written its
--- marker is still treated as running. The launcher writes the pid and the job
--- writes the marker, so there is a moment where neither is quite true; without
--- this grace period a job that was about to run would be reported as stopped.
DeviceExec.VANISH_GRACE_SECONDS = 5

-- The absolute settings directory. On a Kindle DataStorage:getDataDir() returns
-- the *relative* "." (so getSettingsDir() is "./settings"), and a device command
-- starts by `cd`-ing into the work dir — so a relative jobs_dir or cwd would be
-- resolved against the *shell's* new directory, and the shell's `> <dir>/pid`
-- redirect would fail with "can't create ... nonexistent directory". Resolve to
-- an absolute path up front (getFullDataDir() expands "." to the process cwd,
-- which matches where "./settings" lives in the Lua process), so every job path
-- used here and inside the launcher shell is absolute and immune to any cd.
local function absolute_settings_dir()
  if type(DataStorage.getFullDataDir) == "function" then
    local full = DataStorage:getFullDataDir()
    if full and full ~= "" and full ~= "." then
      return full .. "/settings"
    end
  end
  return DataStorage:getSettingsDir()
end

DeviceExec.jobs_dir = absolute_settings_dir() .. "/koshell_device_jobs"

local jobs = {}

-- Pruning walks the job folder and can remove old directories, so it is
-- deliberately throttled: starting hundreds of device commands in one long
-- project must not pay for housekeeping on every step.
local last_prune = 0

--- Forget the in-memory job table. Tests use this; KOReader never does.
function DeviceExec.reset()
  jobs = {}
end

--- Quote for shells. Kept on Util for others; re-exported because this module's
--- test surface is its own quoting and path handling.
DeviceExec.quote = Util.shell_quote

--- True for a device job id. Tool callers use this to route check_job and
--- kill_job back here instead of to the bridge.
function DeviceExec.is_device_job(job_id)
  return Util.starts_with(tostring(job_id or ""), DeviceExec.JOB_PREFIX)
end

--- Where a device command starts by default: the reader's chosen directory, or
--- a safe one beside KOReader's settings. Both resolve as absolute paths so the
--- shell's `cd` lands on a real directory (see absolute_settings_dir above).
function DeviceExec.default_cwd(values)
  local chosen = Util.trim(tostring((values or {}).device_work_dir or ""))
  if chosen ~= "/" then chosen = chosen:gsub("/+$", "") end
  if chosen ~= "" then return chosen end
  return absolute_settings_dir()
end

--- The per-command timeout: the call's own request, then the reader's setting.
function DeviceExec.timeout_for(values, seconds)
  local requested = tonumber(seconds)
  if requested and requested > 0 then
    return math.max(5, math.min(24 * 60 * 60, math.floor(requested)))
  end
  local fallback = tonumber((values or {}).device_command_timeout)
    or DeviceExec.DEFAULT_TIMEOUT
  return math.max(5, math.min(24 * 60 * 60, math.floor(fallback)))
end

local function path(dir, name)
  return dir .. "/" .. name
end

local function read_file(name, limit)
  local handle = io.open(name, "r")
  if not handle then return nil end
  local text = handle:read(limit or "*all") or ""
  handle:close()
  return text
end

local function exists(name)
  local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
  if not lfs_ok or not lfs or type(lfs.attributes) ~= "function" then
    return read_file(name) ~= nil
  end
  return lfs.attributes(name) ~= nil
end

--- Remove a KOShell-created job directory. Only ever called with a path under
--- DeviceExec.jobs_dir, and the quote keeps a stray path a single string.
local function remove_job_dir(dir)
  if not Util.starts_with(dir, DeviceExec.jobs_dir .. "/") then return end
  os.execute("rm -rf " .. DeviceExec.quote(dir) .. " 2>/dev/null")
end

--- Is this process still alive? `kill(pid, 0)` answers without a subprocess;
--- where ffi is unavailable, one tiny `kill -0` shell is the fallback.
local function pid_alive(pid)
  pid = tonumber(pid)
  if not pid or pid <= 0 then return false end
  if ffi and ffi.cdef then
    local ok, alive = pcall(function() return ffi.C.kill(pid, 0) == 0 end)
    if ok then return alive end
  end
  local pipe = io.popen("kill -0 " .. tostring(pid) .. " 2>/dev/null && echo alive", "r")
  if not pipe then return false end
  local text = pipe:read("*all") or ""
  pipe:close()
  return text:find("alive", 1, true) ~= nil
end

local function signal_pid(pid, signal)
  pid = tonumber(pid)
  -- Negative pids address the job's process group. Reject the special 0/-1
  -- targets, but do not discard the very signal that stops child processes.
  if not pid or math.abs(pid) <= 1 or pid ~= math.floor(pid) then return false end
  if ffi and ffi.cdef then
    local ok, sent = pcall(function() return ffi.C.kill(pid, signal) == 0 end)
    if ok then return sent end
  end
  local pipe = io.popen("kill -" .. tostring(signal) .. " " .. tostring(pid)
    .. " 2>/dev/null && echo sent", "r")
  if not pipe then return false end
  local text = pipe:read("*all") or ""
  pipe:close()
  return text:find("sent", 1, true) ~= nil
end

local function process_start(pid)
  local text = read_file("/proc/" .. tostring(pid) .. "/stat", 4096)
  local fields = text and text:match("^%d+ %b() (.*)$")
  if not fields then return nil end
  local index = 0
  for field in fields:gmatch("%S+") do
    index = index + 1
    if index == 20 then return field end -- /proc stat field 22: start ticks.
  end
end

-- Recover only KOShell-created jobs, with bounded reads. KOReader may have
-- restarted, or the small in-memory job cache may have evicted this entry.
local function load_job(job_id)
  local id = tostring(job_id or "")
  if not id:match("^device:%d+%-%d+$") then return nil end
  if jobs[id] then return jobs[id] end
  local dir = DeviceExec.jobs_dir .. "/" .. id:gsub(":", "-")
  if not exists(path(dir, "job.sh")) then return nil end
  local pid = tonumber(Util.trim(read_file(path(dir, "pid"), 64) or ""))
  if not pid or pid <= 1 or pid ~= math.floor(pid) then return nil end
  local details = {}
  local encoded = read_file(path(dir, "details.json"), 16384)
  if encoded then
    local ok, decoded = pcall(function() return require("json").decode(encoded) end)
    if ok and type(decoded) == "table" then details = decoded end
  end
  local job = {
    id = id, dir = dir, pid = pid,
    command = type(details.command) == "string" and details.command or read_file(path(dir, "job.sh"), 4000) or "",
    cwd = type(details.cwd) == "string" and details.cwd or nil,
    timeout = tonumber(details.timeout) or 24 * 60 * 60,
    started_at = tonumber(details.started_at) or tonumber(id:match("^device:(%d+)")) or os.time(),
    pid_start = type(details.pid_start) == "string" and details.pid_start or nil,
  }
  jobs[id] = job
  return job
end

--- Stop a device job and its children. Each job is started through `setsid`
--- where it exists, so the negative pid reaches the whole group; the plain
--- positive pid is the fallback where setsid is missing (BusyBox).
local function stop_job(dir, pid, signal, expected_start)
  local current_start = process_start(pid)
  -- Finished job ids remain available for a day; a reused pid must never
  -- let an old Stop button signal a different command.
  if expected_start and current_start and expected_start ~= current_start then return false end
  if not expected_start and exists(path(dir, "done")) then return false end
  if not expected_start and current_start then
    local command = read_file("/proc/" .. tostring(pid) .. "/cmdline", 16384) or ""
    if not command:find(dir, 1, true) then return false end
  end
  local killed = false
  if signal_pid(-pid, signal) then killed = true end
  if signal_pid(pid, signal) then killed = true end
  if killed and not exists(path(dir, "done")) then
    -- Mark it done here too: a poll racing the signal should see a finish, not
    -- a job whose process vanished without a reason.
    local handle = io.open(path(dir, "done"), "w")
    if handle then handle:close() end
    if not read_file(path(dir, "exit_code")) then
      local code = io.open(path(dir, "exit_code"), "w")
      if code then code:write("143"); code:close() end
    end
    local marker = io.open(path(dir, "killed"), "w")
    if marker then marker:close() end
  end
  return killed
end

--- Read one output stream from `offset` up to OUTPUT_CAP, and say whether the
--- file has more that will not be given. Never reads a huge file into memory:
--- the seek/read length is min(cap - offset, size).
local function read_output(dir, name, offset)
  offset = tonumber(offset) or 0
  local full = path(dir, name)
  local size = 0
  local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
  if lfs_ok and lfs and type(lfs.attributes) == "function" then
    local attributes = lfs.attributes(full)
    if attributes then size = tonumber(attributes.size) or 0 end
  else
    local text = read_file(full)
    size = text and #text or 0
  end

  if offset >= DeviceExec.OUTPUT_CAP or offset >= size then
    local truncated = size > DeviceExec.OUTPUT_CAP
    return "", math.min(offset, DeviceExec.OUTPUT_CAP), truncated
  end

  local wanted = math.min(DeviceExec.OUTPUT_CAP - offset, size - offset)
  local handle = io.open(full, "r")
  if not handle then return "", offset, false end
  handle:seek("set", offset)
  local text = handle:read(wanted) or ""
  handle:close()
  return text, offset + #text, size > DeviceExec.OUTPUT_CAP
end

local function prune(now)
  -- Trim old job directories (files) and job states (memory). Never touches a
  -- job that is still running, and never deletes anything not created here.
  local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
  if not lfs_ok or not lfs or type(lfs.dir) ~= "function" then return end
  -- The job folder does not exist until the first command's start() makes it.
  -- On-device this lfs build raised "cannot open ... No such file or
  -- directory" on a missing dir (confirmed: exec.lua:234 -> prune -> start),
  -- so pcall the whole block; a separate nil-guard is not reliable because the
  -- iterator can also fail one step into the loop.
  local ok_prune = pcall(function()
    for name in lfs.dir(DeviceExec.jobs_dir) do
      if name ~= "." and name ~= ".." then
        local dir = DeviceExec.jobs_dir .. "/" .. name
        local attributes = lfs.attributes(dir)
        local age = attributes and attributes.modification
          and (now - attributes.modification) or 0
        local pid = tonumber(Util.trim(read_file(path(dir, "pid"), 64) or ""))
        if age > DeviceExec.KEEP_SECONDS and not pid_alive(pid) then remove_job_dir(dir) end
      end
    end
  end)
  if not ok_prune then return end

  local done_ids = {}
  for id, job in pairs(jobs) do
    if job.finished_at and now - job.finished_at > DeviceExec.KEEP_SECONDS then
      done_ids[#done_ids + 1] = id
    end
  end
  for _, id in ipairs(done_ids) do jobs[id] = nil end

  -- And if a run somehow kept a job in flight past the keep window, drop the
  -- state so the table cannot grow without end; the job files were removed
  -- above already.
  if Util.count(jobs) > DeviceExec.MAX_JOB_STATES then
    local oldest
    for id, job in pairs(jobs) do
      if not oldest or (job.started_at or 0) < (jobs[oldest].started_at or 0) then
        oldest = id
      end
    end
    if oldest then jobs[oldest] = nil end
  end
end

--- Start a command on the device. Returns immediately once the shell has
--- launched it; `on_started(ok, job_id_or_nil, err)` is called on the caller's
-- loop (never inside a long-running call).
function DeviceExec.start(values, options, on_started)
  options = options or {}
  local command = tostring(options.command or "")
  if Util.is_empty(command) then
    on_started(false, nil, "no command was given to run on the device")
    return function() end
  end

  local lfs_ok, lfs = pcall(require, "libs/libkoreader-lfs")
  if not lfs_ok or not lfs or type(lfs.mkdir) ~= "function" then
    on_started(false, nil, "this reader has no LuaFileSystem, so KOShell cannot "
      .. "run a command on it")
    return function() end
  end

  local now = os.time()
  if now - last_prune >= 60 then
    prune(now)
    last_prune = now
  end

  if not exists(DeviceExec.jobs_dir) then lfs.mkdir(DeviceExec.jobs_dir) end
  -- A colliding id would share another job's files; keep drawing until
  -- mkdir actually creates a fresh folder.
  local id, dir
  for _ = 1, 20 do
    id = DeviceExec.JOB_PREFIX .. tostring(now)
      .. "-" .. tostring(math.random(100000, 999999))
    dir = DeviceExec.jobs_dir .. "/" .. tostring(id):gsub(":", "-")
    if lfs.mkdir(dir) then break end
    id, dir = nil, nil
  end
  if not dir or not exists(dir) then
    on_started(false, nil, "could not create the device job folder")
    return function() end
  end

  local cwd = Util.trim(tostring(options.cwd or ""))
  if cwd ~= "/" then cwd = cwd:gsub("/+$", "") end
  if cwd == "" then cwd = DeviceExec.default_cwd(values) end
  local cwd_attributes = lfs.attributes(cwd)
  if not cwd_attributes or cwd_attributes.mode ~= "directory" then
    remove_job_dir(dir)
    on_started(false, nil, "the device working directory does not exist: " .. cwd
      .. ". Set it in KOShell settings")
    return function() end
  end

  local timeout = DeviceExec.timeout_for(values, options.timeout)
  -- The command runs as a script *file*, not as inline sh text. A command is
  -- model- or reader-supplied text, and dropping it raw into an sh line could
  -- swallow the trailer: an embedded newline (a here-doc), a trailing `#`
  -- comment, or a stray quote would consume the `code=$?` and `done` marker
  -- that the whole poll lifecycle depends on. Written to a file and run with
  -- `sh <file>`, the command's own weirdness cannot touch the trailer, and its
  -- exit code still lands whether it succeeds or fails. Bytes are written
  -- directly by Lua, so there is no shell-quoting of the command at all.
  local script_path = path(dir, "job.sh")
  local script_handle, script_err = io.open(script_path, "wb")
  if not script_handle then
    remove_job_dir(dir)
    on_started(false, nil, "could not write the command to " .. script_path
      .. " (" .. tostring(script_err or "write failed") .. ")")
    return function() end
  end
  script_handle:write(command, "\n")
  script_handle:close()

  -- The script the user's command runs as. It runs in a subshell so a command
  -- that ends with `exit` still reports its code, and it writes the code and a
  -- done marker itself, so a poll always has an answer even when the job was
  -- killed by the watchdog.
  local job_script = table.concat({
    "( sh " .. DeviceExec.quote(script_path) .. " )",
    "code=$?",
    "echo \"$code\" > " .. DeviceExec.quote(path(dir, "exit_code")),
    "touch " .. DeviceExec.quote(path(dir, "done")),
  }, "\n")
  -- The launcher the parent waits for. It starts the command detached, records
  -- its pid, and starts a watchdog that stops it after the timeout. Both of
  -- those are backgrounded and redirected so the parent's pipe closes at once.
  --
  -- The watchdog watches the job's marker, not only the clock, and leaves as
  -- soon as the job is over. A plain `sleep <timeout>` would stay asleep on the
  -- reader for the whole timeout after every finished command — a reader that
  -- ran a dozen commands in an afternoon would carry a dozen sleeping
  -- watchdogs, and the test suite would leave one behind for every job it
  -- started.
  local done_marker = DeviceExec.quote(path(dir, "done"))
  local launcher = table.concat({
    "cd " .. DeviceExec.quote(cwd) .. " || exit 3",
    "if command -v setsid >/dev/null 2>&1; then runner='setsid'; else runner=''; fi",
    "nohup $runner sh -c " .. DeviceExec.quote(job_script)
      .. " > " .. DeviceExec.quote(path(dir, "stdout"))
      .. " 2> " .. DeviceExec.quote(path(dir, "stderr"))
      .. " < /dev/null &",
    "job_pid=$!",
    "echo \"$job_pid\" > " .. DeviceExec.quote(path(dir, "pid")),
    "( i=0; while [ $i -lt " .. tostring(timeout) .. " ]; do"
      .. " [ -f " .. done_marker .. " ] && exit 0;"
      .. " i=$((i+1)); sleep 1; done;"
      .. " kill -TERM -- -\"$job_pid\" 2>/dev/null; kill -TERM \"$job_pid\" 2>/dev/null;"
      .. " sleep 3; kill -KILL -- -\"$job_pid\" 2>/dev/null; kill -KILL \"$job_pid\" 2>/dev/null"
      .. " ) >/dev/null 2>&1 &",
  }, "\n")

  -- Launch the job and detach, then return at once. We deliberately do not run
  -- this through io.popen and read its stdout to EOF: KOReader's piped popen is
  -- built on a pipe that on some readers never EOFs for a backgrounding command
  -- (this module's header documents popen cannot be cancelled), and on the
  -- Kindle it returns nil outright for this launch — the shell is fine, the
  -- *pipe* is not. Every real signal the job needs is in files the launcher
  -- writes the moment it detaches (the pid file by `echo $! > pid` before it
  -- exits), so we fire-and-forget with os.execute, which returns as soon as the
  -- launcher has backgrounded the work, and then verify from the launcher's own
  -- pid file. No pipe is opened, so there is nothing to block on or EOF.
  local execute_ok = os.execute(launcher)
  -- os.execute on POSIX LuaJIT returns the shell exit code (0 on success); some
  -- hosts return boolean `true`. Either way a clean run means the launcher got
  -- far enough to detach — the pid file is the check that matters.
  local launched = execute_ok == true or execute_ok == 0
  local pid_text = read_file(path(dir, "pid"))
  local pid = pid_text and tonumber(pid_text:match("%d+"))
  if not (launched and pid) then
    remove_job_dir(dir)
    on_started(false, nil, "could not start the command on the device (the shell "
      .. "did not launch it)")
    return function() end
  end

  local job = {
    id = id,
    dir = dir,
    pid = pid,
    command = command,
    cwd = cwd,
    timeout = timeout,
    started_at = now,
    finished_at = nil,
    pid_start = process_start(pid),
  }
  local details_ok, encoded = pcall(function()
    return require("json").encode({ command = command:sub(1, 4000), cwd = cwd,
      timeout = timeout, started_at = now, pid_start = job.pid_start })
  end)
  local details = details_ok and encoded and io.open(path(dir, "details.json"), "wb")
  local written = details and details:write(encoded)
  local closed = details and details:close()
  if not written or not closed then
    stop_job(dir, pid, 15, job.pid_start)
    stop_job(dir, pid, 9, job.pid_start)
    remove_job_dir(dir)
    on_started(false, nil, "could not save the device job; the command was stopped")
    return function() end
  end
  jobs[id] = job
  Log.dbg("device job started", id, tonumber(pid), cwd)
  on_started(true, id, nil)
  return function() end
end

--- Look at one device job. The answer is shaped like the bridge's, with the
-- same fields the loop already understands.
function DeviceExec.poll(values, job_id, offsets, on_done, schedule)
  local job = load_job(job_id)
  if not job then
    on_done(false, nil, "that is not a device job this session started")
    return function() end
  end
  job = jobs[job.id]

  offsets = offsets or {}
  local stdout, stdout_at, stdout_cut = read_output(job.dir, "stdout", offsets.stdout)
  local stderr, stderr_at, stderr_cut = read_output(job.dir, "stderr", offsets.stderr)

  local exit_text = read_file(path(job.dir, "exit_code"))
  local exit_code = exit_text and tonumber(exit_text:match("%d+")) or nil
  local done = exists(path(job.dir, "done"))
  local alive = pid_alive(job.pid)
  local running = alive and not done

  if not done and not alive then
    -- The process is gone but it never wrote its marker. That is usually a
    -- shell that was killed (the watchdog, a reader pulling the plug), but it
    -- can also be the moment between the launcher forking the job and the job
    -- really starting: the pid is written by the launcher, and a shell that
    -- execs into another process can look gone for a moment. Calling it
    -- finished on the first sight would end a job that is about to run, so it
    -- is given a grace period first.
    local now = os.time()
    if not job.vanished_at then job.vanished_at = now end
    if now - job.vanished_at < DeviceExec.VANISH_GRACE_SECONDS then
      running = true
    else
      job.finished_at = job.finished_at or now
    end
  elseif done then
    job.vanished_at = nil
  end

  if done then
    job.finished_at = job.finished_at or os.time()
    if not alive and exit_code == nil then
      -- Done marker without a code (a watchdog killed it): report that honestly.
      exit_code = exit_code or nil
    end
  end
  if running then
    local now = os.time()
    if now - job.started_at >= job.timeout then
      -- The watchdog fires on its own; this is the half that tells the model
      -- what happened and stops polling.
      DeviceExec.kill(values, job.id, function() end, schedule)
      job.finished_at = now
      running = false
      exit_code = exit_code or 143
    end
  end

  local status
  if running then
    status = "running"
  elseif exit_code == 0 then
    status = "done"
  elseif exit_code == nil or exists(path(job.dir, "killed")) then
    status = "stopped"
  else
    status = "failed"
  end

  on_done(true, {
    job_id = job.id,
    device = true,
    command = job.command,
    cwd = job.cwd,
    status = status,
    exit_code = exit_code,
    duration = os.time() - job.started_at,
    running = running,
    stdout = stdout,
    stderr = stderr,
    stdout_next = stdout_at,
    stderr_next = stderr_at,
    stdout_truncated = stdout_cut,
    stderr_truncated = stderr_cut,
  })
  return function() end
end

--- Stop a device job. The signal is asynchronous, so answering yes here means
-- "stopped it", not "it has exited".
function DeviceExec.kill(values, job_id, on_done, schedule)
  local job = load_job(job_id)
  if not job then
    on_done(false, nil, "that is not a device job this session started")
    return function() end
  end
  local stopped = stop_job(job.dir, job.pid, 15, job.pid_start)
  job.finished_at = os.time()
  -- A build's children can outlive a TERM to the shell; one hard sweep a few
  -- seconds later is the same bargain the bridge makes.
  local function hard_stop()
    -- The parent may have exited on TERM while its children ignored it.
    stop_job(job.dir, job.pid, 9, job.pid_start)
  end
  if schedule then schedule(3, hard_stop) else hard_stop() end
  Log.dbg("device job kill", job.id, tostring(stopped))
  on_done(true, { job_id = job.id, device = true, status = "stopping",
                  stopped = stopped })
  return function() end
end

--- ---------------------------------------------------------------- the old way
--
--- The terminal — the reader's own command line, with no AI in it — asks for a
--- command to be run and answered in one step: `DeviceExec.run(command, done)`.
--- That is a different shape from the agent's jobs above (which are polled, so
--- a long build cannot hold the screen), so it is kept here as it was: one
--- blocking call with KOReader's Trapper, which shows a dismissable progress
--- widget and lets the reader cancel.

local EXIT_MARKER = "__KOSHELL_EXIT"

--- Wrap a command so it reports its exit code on the last line:
---   cmd 2>&1; echo "__KOSHELL_EXIT:$?"
--- stderr is folded into stdout (dismissablePopen cannot separate them), and
--- the exit code is appended as a marker line we parse off.
local function wrap_command(command)
  return command .. " 2>&1; echo \"" .. EXIT_MARKER .. ":$?\""
end

--- Parse the exit-code marker off the end of the output. Returns the cleaned
--- output and the exit code (nil if the marker was not found).
local function parse_exit(output)
  output = tostring(output or "")
  local marker = EXIT_MARKER .. ":"
  local last = output:match("(.*\n)" .. marker .. "(%d+)\n?$")
  if last then
    return last, tonumber(output:match(marker .. "(%d+)\n?$"))
  end
  return output, nil
end

--- Run a command on the device, in one step. `on_done(ok, data, err)` is
--- called when the command finishes (or is dismissed). `data` is shaped like a
--- bridge job result: { status, exit_code, stdout, stderr, duration, command }.
---
--- `trapper` is injected for testing; it defaults to KOReader's global Trapper.
--- When no Trapper is available (e.g. running outside KOReader), we fall back
--- to a blocking io.popen so the module is still usable and testable.
function DeviceExec.run(command, on_done, trapper)
  command = tostring(command or "")
  if Util.is_empty(command) then
    on_done(false, nil, "no command was given to run on the device")
    return
  end

  local started = os.time()
  local wrapped = wrap_command(command)
  local completed, output

  local Trapper = trapper or _G.Trapper
  if Trapper and Trapper.dismissablePopen then
    -- Trapper:wrap runs the function as a coroutine so dismissablePopen can
    -- yield to the UI loop and be cancelled by the reader. It returns at the
    -- first yield, so on_done is called later, when the coroutine is resumed.
    Trapper:wrap(function()
      completed, output = Trapper:dismissablePopen(wrapped,
        "KOShell: running on this device...")
      local duration = os.time() - started
      if not completed then
        on_done(false, nil, "the command was dismissed on the device")
        return
      end
      local clean, exit_code = parse_exit(output)
      on_done(true, {
        command = command,
        status = (exit_code == 0) and "done" or "failed",
        exit_code = exit_code,
        stdout = clean,
        stderr = "",
        duration = duration,
        device = true,
      }, nil)
    end)
  else
    -- No Trapper (tests, or a non-KOReader host): blocking io.popen.
    local pipe = io.popen(wrapped, "r")
    if not pipe then
      on_done(false, nil, "could not start the command on the device")
      return
    end
    output = pipe:read("*all")
    pipe:close()
    local clean, exit_code = parse_exit(output)
    on_done(true, {
      command = command,
      status = (exit_code == 0) and "done" or "failed",
      exit_code = exit_code,
      stdout = clean,
      stderr = "",
      duration = os.time() - started,
      device = true,
    }, nil)
  end
end

return DeviceExec
