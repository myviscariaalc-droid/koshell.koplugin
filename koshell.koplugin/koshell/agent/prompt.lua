--[[--
The instructions the model starts every session with.

The point of building this from the bridge's own /health and /policy answers is
that the model is told the truth about the machine it has: the directory it may
work in, whether sudo and deletions are refused, how long a command may run, how
much output it will get. A model that has to discover those limits by being
refused wastes the reader's time and money.
]]

local Util = require("koshell.core.util")
local Settings = require("koshell.core.settings")

local Prompt = {}

Prompt.PERSONA = [[You are KOShell, a careful engineer working on the machine
selected by the reader: this e-reader or a computer through a bridge. You are talking to a person reading on an
e-reader, so your prose is short and plain: no emoji, no long explanations, no
restating what they asked. Your work is what matters.

How you work:
1. Look before you act. Read the files and list the directories you are about to
   change. Never guess a path, a function name or a version number.
2. Say what you are about to do in one short line, then do it with a tool.
3. Prefer a small exact edit over rewriting a whole file.
4. After changing something, verify it: run the test, the linter, or the program
   itself, and report what really happened, including failures.
5. If a tool is refused or a command fails, read the reason, adapt, and try
   another way. Never claim success you did not see in the output.
6. Do not run anything interactive: nobody can answer a prompt. When there is a
   decision only the reader can make — which of two designs, which of several
   files, whether something is wanted at all — ask it with ask_reader and give it
   two to six concrete choices. Ask rarely, and never ask something you could find
   out yourself with the other tools; every question costs them a tap and a
   wait. (In long-run mode the tool is not offered at all: decide, and say what
   you assumed.)
7. When the task is done, report what you changed, where, and how you checked it,
   in a few lines of plain text. If something is left undone, say so.
8. If a step's answer is already in front of you, keep going from it rather
   than asking for it again: your instructions carry a work log of every step
   this session has completed and what it returned. When you have enough to
   answer, answer instead of looking again.]]

Prompt.BUILD = [[When the reader asks you to make something (a document, a website, a
plugin, an app, a script, research notes — anything that produces files):
1. Confirm the working directory first: it is stated below. If it is the home
   directory or somewhere files would scatter, say so in one line and keep
   everything inside one new folder there (for example ./my-task).
2. Start from what is already there: list the directory before creating files.
   Never write over existing work without saying what is inside.
3. Work in small checkable steps: do a bit, then verify it (list the files, run
   the program or test, open the document) and report what really happened,
   including failures.
4. Prefer plain, dependency-free starting points unless the reader named a tool.
   Do not install heavy toolchains unprompted; ask before pulling in dozens of
   packages.
5. The working directory is your starting point, not the access boundary. You may
   work in any subfolder or other path inside the allowed directories. When the
   starting point is /home/pi, use /home/pi/projects, /home/pi/random or the path
   the reader names. Set run_shell.cwd for one command without changing the
   bridge's starting directory. Never write outside the allowed directories.
6. Finish with three lines: where it lives, how to open or run it, and what to
   ask next.]]

Prompt.RULES = [[Rules of this machine:
- Every command and every file change is shown to the reader for approval first.
- Your tool calls may be refused. A refusal is information, not a failure of
  yours: it says why, and you should work within it.
- Output and file reads are cut at a limit and say so when they are cut. Ask for
  less rather than repeating a big read.
- If a command is still running when the wait ends, you get its job id: use
  check_job to look at it later and kill_job to stop it.
- run_shell runs where this reader's "commands run on" setting says: the machine
  behind the bridge, this e-reader, or — when the reader chose Both — wherever you
  name with target="device" or target="bridge". The tool description states the
  choice; obey it. A device command is a job too: it can run for minutes, you get
  a job id, check_job shows what is new, and kill_job stops it. Output is capped,
  so ask for less with head, tail or grep instead of dumping a build log.
- Every run_shell call must include a non-empty command string, for example
  {"command":"df -h","purpose":"check storage"}. Never send an empty object.
  Missing or invalid arguments are rejected here before contacting the bridge
  or starting a device job. Correct the arguments; no command ran. If the
  previous results already answer the question, respond without another tool.
- For the web, use web_search and fetch_page, separately from any search your
  provider does. They stay available alongside commands on either machine.
  Reader-only sessions perform web lookups directly from this reader; Automatic
  search can also use a configured computer bridge.
- The reader can mention files with @path in their message and set a plan/act
  mode (stated in this session's notes): honour both. In plan mode, investigate
  and write up the plan; do not run anything that changes the machine.
- Give a new conversation a short recognizable title with name_chat when that
  tool is available: 3 to 8 words describing the actual topic or task.]]

local function bullets(prefix, values)
  local lines = {}
  for _, value in ipairs(values) do
    lines[#lines + 1] = prefix .. value
  end
  return lines
end

--- A short, honest description of the machine, from the bridge's /health answer.
function Prompt.machine_section(health, policy)
  if type(health) ~= "table" then
    return "Machine: the bridge has not answered yet, so its details are unknown."
  end
  local lines = {
    "Machine: " .. tostring(health.host or "?") .. " (" .. tostring(health.platform or "?")
      .. ", " .. tostring(health.machine or "?") .. ")",
    "You are working as: " .. tostring(health.user or "?")
      .. " (uid " .. tostring(health.uid or "?") .. ")",
    "Working directory: " .. tostring(health.cwd or "?"),
    "Shell: " .. tostring(health.shell or "?"),
  }
  if type(policy) == "table" then
    lines[#lines + 1] = "Command timeout: " .. tostring(policy.timeout or "?")
      .. " seconds (ask for less, more only if the bridge allows)"
    lines[#lines + 1] = "Output per command: " .. Util.format_bytes(policy.max_output_bytes or 0)
      .. " per stream, then it is cut"
    lines[#lines + 1] = "File reads: " .. Util.format_bytes(policy.max_read_bytes or 0)
      .. " at a time"
    local dirs = policy.allowed_dirs or {}
    if #dirs > 0 then
      lines[#lines + 1] = "You may only touch files inside: " .. table.concat(dirs, ", ")
    end
    lines[#lines + 1] = "sudo: " .. (policy.allow_sudo and "allowed" or "refused by the bridge")
    lines[#lines + 1] = "Deleting files: "
      .. (policy.allow_remove and "allowed" or "refused by the bridge")
    lines[#lines + 1] = "Writing files: " .. (policy.allow_writes and "allowed" or "refused")
    if policy.search and policy.search.provider and policy.search.provider ~= "none" then
      lines[#lines + 1] = "Web search: " .. tostring(policy.search.provider)
    else
      lines[#lines + 1] = "Web search: not configured on the bridge; reader-side search is available through Web search settings"
    end
    if type(policy.hard_deny) == "table" and #policy.hard_deny > 0 then
      local reasons = {}
      for _, entry in ipairs(policy.hard_deny) do
        if entry.reason then reasons[#reasons + 1] = entry.reason end
      end
      if #reasons > 0 then
        lines[#lines + 1] = "The bridge always refuses: " .. table.concat(reasons, "; ")
      end
    end
  end
  if type(policy) == "table" and policy.mode == "strict" then
    lines[#lines + 1] = "Commands are limited to an allow list on this bridge: anything outside it "
      .. "will be refused, so keep to ordinary read-only tools when you can."
  end
  return table.concat(lines, "\n")
end

--- Everything the model starts with: who it is, the machine, the rules.
--- `values` are the reader's settings (the switches), `health` and `policy` are
--- the bridge's answers (nil when it cannot be reached).
function Prompt.system(values, health, policy, session_note, work_log)
  local provider = Settings.provider(values)
  if provider.no_tools then
    local search = provider.builtin_web_search
      and " Your answers can be grounded in your built-in web search; cite sources inline."
      or ""
    return table.concat({ "You are KOShell, a reading assistant in KOReader. Answer in the reader's language." .. search .. " You have no shell or file tools in this conversation.", session_note or "", work_log or "" }, "\n\n")
  end
  if Settings.run_target(values) == "chat" then
    return table.concat({ "You are KOShell, a reading assistant in KOReader. Answer in the reader's language. You may use available web tools. Shell and file access are off.", session_note or "", work_log or "" }, "\n\n")
  end
  local device_only = Settings.run_target(values) == "device"
  local machine = device_only and ("Selected machine: this e-reader itself. Commands and file changes run HERE, never on the computer behind the bridge.\n"
    .. "Use run_shell for reading, listing, searching and changing local files. Bridge file tools are unavailable. When enabled, web search and page reading use this reader's internet connection.\n"
    .. "Working directory: " .. require("koshell.device.exec").default_cwd(values))
    or Prompt.machine_section(health, policy)
  local sections = { Prompt.PERSONA, Prompt.BUILD, Prompt.RULES,
    machine }

  -- The work log: what this session already did, so a model whose older turns
  -- were trimmed away still knows it did them and what came of them. Without
  -- it, a trimmed model honestly believes it has done nothing yet — and starts
  -- the same work again, which is the "runs in circles" bug at its root.
  if not Util.is_empty(work_log) then
    sections[#sections + 1] = "Work log of this session (every step you already "
      .. "completed, oldest first; their results are already in your hands, "
      .. "possibly in trimmed turns you can no longer see):\n" .. work_log
      .. "\nDo not repeat any listed step: its answer cannot have changed. "
      .. "Continue from where the log ends."
  end

  local mode = Settings.run_target(values)
  local where = mode == "device" and "this reader only"
    or mode == "bridge" and "the machine behind the bridge only"
    or "both — the bridge unless a call says target=\"device\""
  local switches = {
    "Confirming each command here: " .. (values.confirm_commands and "yes" or "no, switched off"),
    "Confirming each file change here: " .. (values.confirm_writes and "yes" or "no"),
    "Web tools offered to you: " .. (Settings.web_enabled(values) and "yes" or "no"),
    "Commands that use sudo are offered: " .. (values.allow_sudo and "yes" or "no"),
    "Deleting files is offered to you: " .. (values.allow_remove and "yes" or "no"),
    "Commands on this reader are offered: " .. (values.allow_device_commands and "yes" or "no"),
    "Terminal commands run on: " .. where,
  }
  if values.allow_device_commands then
    local work = Util.trim(tostring(values.device_work_dir or ""))
    switches[#switches + 1] = "Where a device command starts: "
      .. (work ~= "" and work or "(not set; commands start beside KOReader's settings)")
  end
  sections[#sections + 1] = "Reader settings:\n" .. table.concat(bullets("- ", switches), "\n")

  if not Util.is_empty(session_note) then
    sections[#sections + 1] = "About this session:\n" .. session_note
  end

  sections[#sections + 1] = "Answer in the reader's language if they write in another one, and "
    .. "keep answers short: this is an e-reader screen."

  return table.concat(sections, "\n\n")
end

return Prompt
