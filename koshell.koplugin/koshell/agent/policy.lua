--[[--
What KOShell is allowed to do, decided on the reader before anything is sent.

The bridge has its own rules and is the authority; this is the reader's half:
which tools may run at all, and which need your yes. It is deliberately a
guard-rail and not a security boundary — the wall is the account the bridge
runs as and who can reach its port, and the README says so plainly.

Every decision comes back as:
  { allowed, needs_confirmation, category, risk, summary, detail, reason }
where `summary` is one line for a status message and `detail` is what the
approval dialog shows.
]]

local Util = require("koshell.core.util")
local Settings = require("koshell.core.settings")
local Tools = require("koshell.agent.tools")

local Policy = {}

-- Tools that only look. They change nothing on the server, and ask_reader is the
-- one of them that changes nothing anywhere: it asks the reader a question and
-- hands their answer back, so no approval stands between the two (the reader's
-- own tap *is* the answer).
Policy.READ_TOOLS = {
  list_dir = true, read_file = true, search_files = true,
  web_search = true, fetch_page = true, check_job = true, kill_job = true,
  ask_reader = true, name_chat = true,
}

-- Tools that change something.
Policy.WRITE_TOOLS = {
  run_shell = true, write_file = true, edit_file = true,
  make_directory = true, remove_path = true,
}

-- Patterns that mean "this could break the machine". Lua patterns, matched
-- against the command with runs of spaces collapsed. Note that Lua has no
-- alternation, so "either this or that" has to be two entries.
local DESTRUCTIVE = {
  { "rm%s+%-%S*[rf]", "a recursive or forced delete" },
  { "mkfs", "creating a filesystem" },
  { "dd%s+.-of=/dev/", "writing straight to a device" },
  { ">%s*/dev/[shv]d", "writing straight to a device" },
  { "^%s*shutdown", "shutting the machine down" },
  { "reboot", "restarting the machine" },
  { "poweroff", "powering the machine off" },
  { "[^%w]halt[^%w]", "halting the machine" },
  { ":%(%).-{%s*:%-*|", "a fork bomb" },
  { "chmod%s+%-%S*%s*777%s+/%s*$", "loosening everything at the filesystem root" },
  { ">%s*/etc/passwd", "overwriting a system login file" },
  { ">%s*/etc/shadow", "overwriting a system login file" },
  { ">%s*/etc/sudoers", "overwriting a system login file" },
  { "userdel", "deleting a user" },
  { "history%s+%-c", "wiping the shell history" },
}

local PRIVILEGE = {
  { "^%s*sudo%s", "sudo" },
  { "[;&|]%s*sudo%s", "sudo" },
  { "^%s*su%s", "su" },
  { "^%s*doas%s", "doas" },
  { "^%s*pkexec%s", "pkexec" },
}

local NETWORK = {
  { "%f[%w]curl%f[%W]", "curl" },
  { "%f[%w]wget%f[%W]", "wget" },
  { "%f[%w]ssh%f[%W]", "ssh" },
  { "%f[%w]scp%f[%W]", "scp" },
  { "%f[%w]rsync%f[%W]", "rsync" },
  { "%f[%w]nc%f[%W]", "nc" },
  { "%f[%w]socat%f[%W]", "socat" },
  { "/dev/tcp/", "a raw network connection" },
}

local WRITE = {
  { "%f[%w]rm%f[%W]", "deleting" },
  { "%f[%w]mv%f[%W]", "moving files" },
  { "%f[%w]cp%f[%W]", "copying files" },
  { "%f[%w]mkdir%f[%W]", "creating directories" },
  { "%f[%w]touch%f[%W]", "creating or touching files" },
  { "%f[%w]tee%f[%W]", "writing files" },
  { "%f[%w]truncate%f[%W]", "emptying files" },
  { "sed%s+%-i", "editing files in place" },
  { "%f[%w]chmod%f[%W]", "changing permissions" },
  { "%f[%w]chown%f[%W]", "changing ownership" },
  { "%f[%w]patch%f[%W]", "patching files" },
  { "%f[%w]apt%f[%W]", "installing packages" },
  { "%f[%w]apt%-get%f[%W]", "installing packages" },
  { "%f[%w]pip3?%s+install", "installing packages" },
  { "%f[%w]npm%f[%W]", "running npm" },
  { "%f[%w]systemctl%f[%W]", "changing services" },
  { "%f[%w]kill%f[%W]", "stopping processes" },
  { "%f[%w]pkill%f[%W]", "stopping processes" },
  { ">>?%s*[%w%./~$%-]", "redirecting output into a file" },
}

local function normalise(text)
  return (tostring(text or ""):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

local function matches(command, patterns)
  for _, entry in ipairs(patterns) do
    if command:find(entry[1]) then
      return entry[2]
    end
  end
  return nil
end

--- How risky is this command, and which category does it fall into?
--- Returns category, risk, and the reason it is risky (nil when it is not).
function Policy.classify_command(command)
  local text = normalise(command)
  local what = matches(text, DESTRUCTIVE)
  if what then return "destructive", "high", what end
  what = matches(text, PRIVILEGE)
  if what then return "privilege", "high", what end
  what = matches(text, WRITE)
  if what then return "write", "medium", what end
  what = matches(text, NETWORK)
  if what then return "network", "low", what end
  return "read", "low", nil
end

--- A short line for the status message and the transcript.
function Policy.summary(call)
  local args = call.args or {}
  if call.name == "run_shell" then
    local where = (args.target or "bridge") == "device" and " (device)" or ""
    return "run_shell" .. where .. ": " .. Util.one_line(args.command, 70)
  elseif call.name == "write_file" then
    local content = tostring(args.content or "")
    return "write_file: " .. tostring(args.path) .. " (" .. #content .. " characters)"
  elseif call.name == "edit_file" then
    return "edit_file: " .. tostring(args.path) .. " (replace "
      .. #tostring(args.find or "") .. " characters)"
  elseif call.name == "make_directory" then
    return "make_directory: " .. tostring(args.path)
  elseif call.name == "remove_path" then
    return "remove_path: " .. tostring(args.path)
      .. (args.recursive and " (whole directory)" or "")
  elseif call.name == "read_file" then
    return "read_file: " .. tostring(args.path)
  elseif call.name == "list_dir" then
    return "list_dir: " .. tostring(args.path or ".")
  elseif call.name == "search_files" then
    return "search_files: " .. Util.one_line(args.pattern, 40)
      .. (args.path and (" in " .. tostring(args.path)) or "")
  elseif call.name == "web_search" then
    return "web_search: " .. Util.one_line(args.query, 60)
  elseif call.name == "fetch_page" then
    return "fetch_page: " .. Util.one_line(args.url, 60)
  elseif call.name == "ask_reader" then
    return "asking you: " .. Util.one_line(args.question, 70)
  elseif call.name == "check_job" then
    return "check_job: " .. tostring(args.job_id)
  elseif call.name == "kill_job" then
    return "kill_job: " .. tostring(args.job_id)
  end
  return tostring(call.name)
end

--- What the approval dialog shows, before anything is sent.
--- Bounded: a malicious or confused model can send a megabytes-long command
--- or file body as tool args; the dialog must never try to lay that out.
function Policy.detail(call)
  local args = call.args or {}
  local lines = {}
  if call.name == "run_shell" then
    lines[#lines + 1] = "Command:"
    lines[#lines + 1] = "  " .. Util.truncate(tostring(args.command), 2000, "the command")
    if (args.target or "bridge") == "device" then
      lines[#lines + 1] = "Runs on: this e-reader (device)"
    else
      lines[#lines + 1] = "Runs on: the machine behind the bridge"
    end
    if args.cwd then lines[#lines + 1] = "In: " .. Util.one_line(tostring(args.cwd), 200) end
    if args.timeout_seconds then
      lines[#lines + 1] = "Limit: " .. tostring(args.timeout_seconds) .. "s"
    end
  elseif call.name == "write_file" then
    local content = tostring(args.content or "")
    lines[#lines + 1] = "Write " .. tostring(args.path)
      .. " (" .. (args.mode or "overwrite") .. ")"
    lines[#lines + 1] = ""
    lines[#lines + 1] = Util.truncate(content, 1200, "the new content")
  elseif call.name == "edit_file" then
    lines[#lines + 1] = "In " .. tostring(args.path) .. ", replace:"
    lines[#lines + 1] = Util.truncate(tostring(args.find or ""), 700, "the text to find")
    lines[#lines + 1] = "with:"
    lines[#lines + 1] = Util.truncate(tostring(args.replace or ""), 700, "the replacement")
  elseif call.name == "remove_path" then
    lines[#lines + 1] = "Delete " .. tostring(args.path)
    lines[#lines + 1] = args.recursive and "and everything inside it" or "(a file)"
  else
    lines[#lines + 1] = Policy.summary(call)
  end
  if call.purpose and call.purpose ~= "" then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Why: " .. Util.one_line(call.purpose, 300)
  elseif args.purpose and args.purpose ~= "" then
    -- run_shell carries the model's reason in its arguments: it is the thing the
    -- reader most wants to see before saying yes.
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Why: " .. Util.one_line(args.purpose, 300)
  end
  return table.concat(lines, "\n")
end

--- A stable identity for "always allow this one", so approving `df -h` does not
--- also approve every other command. The run_shell id carries the *target* too:
--- approving a command for the machine behind the bridge says nothing about the
--- same command running on the reader as root, which is a different machine with
--- a different blast radius (a reader command can brick or reformat flash). By
--- resolve time (Policy.evaluate has set call.args.target) the target is a
--- concrete "device"/"bridge", so the two never share a fingerprint.
function Policy.fingerprint(call)
  local args = call.args or {}
  if call.name == "run_shell" then
    local target = tostring(args.target or "bridge")
    return "run_shell[" .. target .. "]:" .. normalise(args.command)
  end
  -- Every argument that changes what the call does is part of its identity,
  -- length-prefixed so fields cannot blur into each other: approving one
  -- write to a path must not approve different content to the same path,
  -- and approving a plain delete must not approve a recursive one.
  local fields = { "path", "mode", "content", "find", "replace",
    "replace_all", "recursive", "query", "url", "pattern", "regex",
    "case_sensitive", "file_glob", "provider", "max_results", "max_chars" }
  local parts = { call.name }
  for _, field in ipairs(fields) do
    if args[field] ~= nil then
      local value = tostring(args[field])
      parts[#parts + 1] = field .. "=" .. #value .. ":" .. value
    end
  end
  return table.concat(parts, "\n")
end

--- The whole decision for one tool call.
--- `values` are the plugin's settings; `remembered` is the session's set of
--- fingerprints the reader already said yes to.
function Policy.evaluate(call, values, remembered)
  local decision = {
    call = call,
    summary = Policy.summary(call),
    detail = Policy.detail(call),
    category = "read",
    risk = "low",
    allowed = true,
    needs_confirmation = false,
    reason = "",
  }

  if call.error then
    decision.allowed = false
    decision.reason = call.error
    return decision
  end

  if not Policy.READ_TOOLS[call.name] and not Policy.WRITE_TOOLS[call.name] then
    decision.allowed = false
    decision.reason = "there is no tool called " .. tostring(call.name)
      .. "; use one of the tools you were given"
    return decision
  end

  if Settings.run_target(values) == "chat" and not Tools.chat_tool(call.name) then
    decision.allowed, decision.reason = false, "Chat & web is selected. File and shell tools are off."
    return decision
  end
  local validation_error = Tools.validate_call(call)
  if validation_error then
    decision.allowed = false
    decision.reason = validation_error
    return decision
  end

  -- The reader's exclusive choice decides where a command runs before the
  -- summary and the approval dialog are written: both must name the same
  -- machine the run itself uses.
  if call.name == "run_shell" and type(call.args) == "table" then
    call.args.target = Settings.resolve_run_target(values, call.args.target)
    decision.run_target = call.args.target
    decision.summary = Policy.summary(call)
    decision.detail = Policy.detail(call)
  end

  -- Plan mode (Cline-style): look but do not change anything. run_shell is on
  -- the write list (the reader confirms each one), so it is classified first:
  -- a read-only command still runs, a write-y one is refused with a sentence
  -- that tells the model to keep investigating and write up the plan instead.
  if values.plan_mode then
    if call.name == "run_shell" then
      local category = Policy.classify_command(tostring((call.args or {}).command or ""))
      if category ~= "read" and category ~= "network" then
        decision.allowed = false
        decision.category = "plan"
        decision.reason = "plan mode is on: that command would change something. "
          .. "Use a read-only command, or write up the plan as your answer"
        return decision
      end
    elseif Policy.WRITE_TOOLS[call.name] then
      decision.allowed = false
      decision.category = "plan"
      decision.reason = "plan mode is on: look but do not change anything. "
        .. "Use list_dir, read_file, search_files or the web tools to investigate, "
        .. "then write up the plan as your answer instead of running it"
      return decision
    end
  end

  local args = call.args or {}

  if call.name == "run_shell" then
    if type(args.command) ~= "string" or Util.is_empty(args.command) then
      decision.allowed = false
      decision.reason = "run_shell was called without a command. The command "
        .. "parameter is required — the shell line to run, as plain text in the "
        .. '"command" field. For example: {"command": "ls -la", '
        .. '"purpose": "list the folder"}. Send the call again with command filled in.'
      return decision
    end
    local category, risk, what = Policy.classify_command(args.command)
    decision.category = category
    decision.risk = risk
    -- The reader's "commands run on" choice wins: device-only and bridge-only
    -- are not suggestions the model may override per call. Record the effective
    -- place on the call too, so the summary, the approval dialog and the run
    -- itself all say the same machine.
    local target = Settings.resolve_run_target(values, args.target)
    if type(call.args) == "table" then call.args.target = target end
    if target == "device" and not values.allow_device_commands then
      decision.allowed = false
      decision.reason = "running commands on this reader is switched off on this "
        .. "reader (Safety settings). Set target=\"bridge\", or ask the reader to "
        .. "allow device commands"
      return decision
    end
    if category == "privilege" and not values.allow_sudo then
      decision.allowed = false
      decision.reason = "commands that use sudo are switched off on this reader "
        .. "(Safety settings); the bridge probably refuses them too. Say what you wanted "
        .. "to do instead, or ask the reader to allow it"
      return decision
    end
    if category == "network" and not values.allow_network_commands then
      decision.allowed = false
      decision.reason = "network commands are switched off on this reader "
        .. "(Safety settings). Use web_search or fetch_page for the web instead"
      return decision
    end
    if category == "write" and not values.allow_writes then
      decision.allowed = false
      decision.reason = "commands that change files are switched off on this reader "
        .. "(Safety settings)"
      return decision
    end
    if what then
      decision.reason = "this command does " .. what
    end
    decision.needs_confirmation = values.confirm_commands and true or false
  elseif call.name == "write_file" or call.name == "edit_file" or call.name == "make_directory" then
    decision.category = "write"
    decision.risk = "medium"
    if not values.allow_writes then
      decision.allowed = false
      decision.reason = "changing files is switched off on this reader (Safety settings)"
      return decision
    end
    if Util.is_empty(args.path) then
      decision.allowed = false
      decision.reason = call.name .. " was called without a path. The path "
        .. "parameter is required — the file or folder to work on, relative to "
        .. "the working directory in your instructions. For example: "
        .. '{"path": "notes/todo.txt"}. Send the call again with path filled in.'
      return decision
    end
    decision.needs_confirmation = values.confirm_writes and true or false
  elseif call.name == "remove_path" then
    decision.category = "destructive"
    decision.risk = "high"
    if not values.allow_remove then
      decision.allowed = false
      decision.reason = "deleting files is switched off on this reader (Safety settings)"
      return decision
    end
    if Util.is_empty(args.path) then
      decision.allowed = false
      decision.reason = "remove_path was called without a path. The path "
        .. "parameter is required — the file or folder to delete, relative to "
        .. "the working directory in your instructions. For example: "
        .. '{"path": "notes/old-draft.txt", "recursive": false}. '
        .. "Send the call again with path filled in."
      return decision
    end
    -- A delete always asks, whatever the confirmation settings say.
    decision.needs_confirmation = true
  else
    -- A read-only tool.
    if call.name == "web_search" or call.name == "fetch_page" then
      decision.category = "web"
      if not Settings.web_enabled(values) then
        decision.allowed = false
        decision.reason = "web access is switched off on this reader (Permissions or Web search settings)"
        return decision
      end
    end
    decision.needs_confirmation = values.confirm_reads and true or false
  end

  -- Deletions are never remembered: "always" on one delete must not turn
  -- into standing permission to delete, however identical it looks.
  if decision.needs_confirmation and decision.category ~= "destructive"
      and remembered and remembered[Policy.fingerprint(call)] then
    decision.needs_confirmation = false
    decision.remembered = true
  end

  -- Long-run mode: the reader gave the prompt and left, so approvals that
  -- stop for a person would stall the run forever. Still honest about the
  -- lines that are NOT relaxed: high-risk commands and deletions always ask
  -- (the session parks until the reader comes back, rather than deciding for
  -- them), and the hard switches above (sudo, remove, writes, web) are still
  -- enforced. Only the confirmation step is skipped, and only for what the
  -- reader chose to allow here.
  if decision.needs_confirmation and values.long_run and not decision.remembered then
    if decision.risk == "high" or decision.category == "destructive" then
      -- Never relaxed: these stay parked for the reader.
    elseif decision.category == "write" then
      if values.long_auto_writes then
        decision.needs_confirmation = false
        decision.auto_approved = true
      end
    elseif values.long_auto_reads then
      -- read, network (low-risk lookups), web
      decision.needs_confirmation = false
      decision.auto_approved = true
    end
  end

  return decision
end

return Policy
