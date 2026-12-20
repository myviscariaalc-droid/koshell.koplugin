--[[--
The tools KOShell offers the model, and how each one is carried out.

One shell tool and a set of file tools, rather than a dozen narrow commands: the
approval dialog can then show the reader the exact command that will run, which
is the whole safety story. The descriptions below are what the model reads, so
they state the real limits (caps, timeouts, what is refused) instead of
pretending there are none.
]]

local Client = require("koshell.bridge.client")
local DeviceExec = require("koshell.device.exec")
local DeviceWeb = require("koshell.device.web")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")

local Tools = {}

--- Tools answered by one bridge call. run_shell is absent on purpose: the loop
--- owns its job lifecycle (start, poll, stop).
Tools.SINGLE = {
  check_job = true, kill_job = true,
  list_dir = true, read_file = true, write_file = true, edit_file = true,
  make_directory = true, remove_path = true, search_files = true,
  web_search = true, fetch_page = true,
}

-- These operate on the bridge's filesystem. In reader-only mode, use the
-- local shell for files too; never quietly apply a reader task to the Pi.
Tools.BRIDGE_FILES = {
  list_dir = true, read_file = true, write_file = true, edit_file = true,
  make_directory = true, remove_path = true, search_files = true,
}

function Tools.chat_tool(name)
  return name == "name_chat" or name == "ask_reader" or name == "web_search" or name == "fetch_page"
end

Tools.specs = {
  { type = "function", ["function"] = {
    name = "name_chat", description = "Give this conversation a recognizable 3 to 8 word title about its actual topic. Do this once early; update if the topic changes. Changes only chat metadata.",
    parameters = { type = "object", properties = { title = { type = "string", minLength = 1, maxLength = 80 } }, required = { "title" } },
  } },
  {
    type = "function",
    ["function"] = {
      name = "run_shell",
      description = "Run one shell command and get its exit code, standard output and "
        .. "standard error. This is how you inspect the system, build things, run tests and "
        .. "use tools that have a command line. By default (target=\"bridge\") the command "
        .. "runs on the remote machine behind the bridge, in a non-interactive shell in the "
        .. "bridge's working directory, and cannot ask you anything, so never start "
        .. "something interactive (no editors, no prompts). A bridge command that runs "
        .. "longer than the wait is left running: you are given its job id and can check_job "
        .. "or kill_job afterwards. Output may be cut at the bridge's cap and will say so; "
        .. "use head, tail or grep to ask for less. Set target=\"device\" to run the command "
        .. "on this e-reader itself instead — use it for KOReader work on the reader: "
        .. "inspect the KOReader files, build or lint a plugin, run a small script. A device "
        .. "command is also a job: it can run for minutes, you get its job id, check_job "
        .. "shows what is new, and kill_job stops it. It starts in the reader's device "
        .. "working directory, and its output is capped per stream, so ask for less rather "
        .. "than dumping a whole build log.",
      parameters = {
        type = "object",
        properties = {
          command = { type = "string", minLength = 1,
            description = "The exact command line to run, for example 'ls -la /home/pi'." },
          purpose = { type = "string",
            description = "One short sentence for the reader saying why you are running this. "
              .. "It appears in the approval dialog and in the history." },
          cwd = { type = "string",
            description = "Directory to run in. Defaults to the bridge's working directory on "
              .. "the bridge, or the device working directory when target=\"device\"." },
          timeout_seconds = { type = "integer",
            description = "How long to allow before the command is stopped. Defaults to the "
              .. "bridge's limit on the bridge, or the device timeout in settings for a device "
              .. "command. Ask for more for a build or an install." },
          target = { type = "string", enum = { "bridge", "device" },
            description = "Where to run: \"bridge\" (default) runs on the remote machine; "
              .. "\"device\" runs on this e-reader, as a pollable job, for KOReader/device work "
              .. "and short inspection commands." },
        },
        required = { "command" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "ask_reader",
      description = "Ask the reader a question when you genuinely cannot decide "
        .. "without them: a choice between two to six concrete options, with a "
        .. "free-text escape in the dialog. Use it rarely — for a decision only "
        .. "they can make (which of two designs, which of several files, whether "
        .. "something is wanted at all) — and never for something you could find "
        .. "out yourself with the other tools. The reader's answer comes back to "
        .. "you exactly as the tool result, and the session continues right after.",
      parameters = {
        type = "object",
        properties = {
          question = {
            type = "string",
            description = "The question, in one or two sentences. Plain words: it "
              .. "is read on an e-ink screen.",
          },
          options = {
            type = "array",
            items = { type = "string" },
            description = "Two to six short answers, each a complete choice as it "
              .. "would be said out loud (not labels like \"Yes/No\" when the real "
              .. "answers are longer). The reader can also type their own answer, "
              .. "so the options only have to be the likely ones.",
          },
          context = {
            type = "string",
            description = "Optional: one line about why you are asking, shown under "
              .. "the question.",
          },
        },
        required = { "question", "options" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "check_job",
      description = "Look at a command that is still running (or one that finished after you "
        .. "stopped waiting for it) — on the bridge or on this reader. Pass the job id you were "
        .. "given, and the byte offsets you already have to be given only what is new.",
      parameters = {
        type = "object",
        properties = {
          job_id = { type = "string", description = "The job id from run_shell." },
          stdout_since = { type = "integer",
            description = "Only stdout after this byte offset (from a previous answer)." },
          stderr_since = { type = "integer", description = "Only stderr after this offset." },
        },
        required = { "job_id" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "kill_job",
      description = "Stop a command that is still running — on the bridge or on this reader.",
      parameters = {
        type = "object",
        properties = {
          job_id = { type = "string", description = "The job id from run_shell." },
        },
        required = { "job_id" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "list_dir",
      description = "List a directory on the remote machine. Use this to learn how a project "
        .. "is laid out before reading or changing anything. Noise directories (.git, "
        .. "node_modules, __pycache__) are skipped, and the listing is capped, which it says "
        .. "when it cuts.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string",
            description = "Directory to list, relative to the bridge's working directory or "
              .. "absolute. Defaults to the working directory." },
          recursive = { type = "boolean", description = "Walk into subdirectories." },
          depth = { type = "integer", description = "How deep to walk (1-6, default 2)." },
          show_hidden = { type = "boolean", description = "Include dot files." },
        },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "read_file",
      description = "Read a text file. A long file comes back in parts, with the byte offset "
        .. "to ask for next, and the answer always says whether it was cut. A binary file is "
        .. "reported as binary instead of being dumped; inspect those with a command.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "File to read." },
          offset = { type = "integer", description = "Byte offset to start from." },
          limit = { type = "integer",
            description = "Maximum bytes to return (the bridge caps this further)." },
        },
        required = { "path" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "write_file",
      description = "Create a file or replace its whole contents. For a small change to an "
        .. "existing file use edit_file instead: overwriting loses anything you have not "
        .. "read. mode=create refuses to touch a file that already exists.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "File to write." },
          content = { type = "string", description = "The complete contents to write." },
          mode = { type = "string", enum = { "overwrite", "append", "create" },
            description = "overwrite (default), append, or create (only if absent)." },
        },
        required = { "path", "content" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "edit_file",
      description = "Change part of a file by replacing an exact piece of text, which is "
        .. "safer than rewriting the file. The text to find must match exactly, including "
        .. "indentation, and must appear only once unless replace_all is true. If it does not "
        .. "match, the change is refused with a reason, and you can read the file and try "
        .. "again with more surrounding context.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "File to edit." },
          find = { type = "string", minLength = 1, description = "The exact text to replace." },
          replace = { type = "string", description = "What to put in its place." },
          replace_all = { type = "boolean",
            description = "Replace every occurrence instead of requiring a unique match." },
        },
        required = { "path", "find", "replace" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "make_directory",
      description = "Create a directory (and any missing parents) on the remote machine.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "Directory to create." },
        },
        required = { "path" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "remove_path",
      description = "Delete a file or a whole directory tree. This is off unless the reader "
        .. "has switched it on, and it always asks them first, so do not be surprised if it "
        .. "is refused. Prefer changing a file over deleting it.",
      parameters = {
        type = "object",
        properties = {
          path = { type = "string", description = "What to delete." },
          recursive = { type = "boolean",
            description = "Required to delete a directory and everything inside it." },
        },
        required = { "path" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "search_files",
      description = "Find text inside the files of a directory tree, one line at a time. "
        .. "A plain pattern is matched literally, so a word such as foo(1) is safe; ask for "
        .. "regex=true when you mean a pattern. Use this to find where something is defined "
        .. "or used before changing it.",
      parameters = {
        type = "object",
        properties = {
          pattern = { type = "string", description = "What to look for." },
          path = { type = "string", description = "Directory to search (default: the working "
            .. "directory)." },
          regex = { type = "boolean", description = "Treat the pattern as a regular expression." },
          case_sensitive = { type = "boolean", description = "Match case exactly." },
          file_glob = { type = "string",
            description = "Only files matching this, for example '*.lua' or '*.py'." },
          max_results = { type = "integer", description = "Stop after this many hits." },
        },
        required = { "pattern" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "web_search",
      description = "Search the web through the search backend the reader chose (Tavily, "
        .. "Exa, Brave, Serper, Firecrawl, SearXNG or DuckDuckGo). Use it for anything you cannot learn from the "
        .. "machine itself: a library's current API, an error message you do not recognise, a "
        .. "version number. It returns titles, links and snippets, and sometimes a direct "
        .. "answer; it is separate from any web search your own provider does.",
      parameters = {
        type = "object",
        properties = {
          query = { type = "string", description = "What to search for." },
          max_results = { type = "integer", description = "How many results (up to 20)." },
          provider = { type = "string",
            description = "Override the reader's chosen backend for this call." },
        },
        required = { "query" },
      },
    },
  },
  {
    type = "function",
    ["function"] = {
      name = "fetch_page",
      description = "Read one web page as plain text (HTML is turned into text with a title "
        .. "and a list of links). Use it on a result from web_search when the snippet is not "
        .. "enough. Very long pages are cut and say so.",
      parameters = {
        type = "object",
        properties = {
          url = { type = "string", description = "The page to read." },
          max_chars = { type = "integer", description = "How much text to bring back." },
        },
        required = { "url" },
      },
    },
  },
}

--- The tool definitions for the API, restricted to what this reader allows.
--- A tool that is switched off is left out entirely, so the model does not keep
--- asking for something that will always be refused.
---
--- `bridge_search` describes a backend Automatic can use on the computer.
--- Reader-side web lookups remain available independently of that backend.
---
--- `opts.bridge_down` says the machine behind the bridge cannot be reached.
--- Everything that needs that machine is then taken away — a tool that can only
--- fail is worse than no tool — and what is left is the work on the reader
--- itself: local commands/jobs, web lookups and questions for the reader.
function Tools.for_api(values, bridge_search, opts)
  opts = opts or {}
  -- A chat-only provider (Perplexity) gets no function tools at all: the
  -- empty table, not nil, so callers can tell "no tools this provider"
  -- apart from "no tools this round" (titles, the final answer).
  if Settings.provider(values).no_tools then return {} end
  local mode = Settings.run_target(values)
  local device_ok = values.allow_device_commands and true or false
  local allowed_names = {
    name_chat = true,
    run_shell = true, check_job = true, kill_job = true,
    list_dir = true, read_file = true, search_files = true,
  }
  -- A question is answered by the reader, so it is offered only when there is one
  -- to answer: in long-run mode ("give it the prompt and leave") nobody is
  -- standing there, and a tool that would sit waiting for a tap nobody will make
  -- is worse than no tool at all. The model is told why it is missing.
  if not values.long_run then allowed_names.ask_reader = true end
  if values.allow_writes then
    allowed_names.write_file = true
    allowed_names.edit_file = true
    allowed_names.make_directory = true
  end
  if values.allow_remove then allowed_names.remove_path = true end
  -- Web lookups are independent of the command destination. The reader can
  -- search directly even when the bridge is absent or has no search key.
  if Settings.web_enabled(values) then
    allowed_names.fetch_page = true
    if Tools.bridge_search_ready(bridge_search) or Settings.local_search(values) then
      allowed_names.web_search = true
    end
  end

  local specs = {}
  if mode == "device" then
    for name in pairs(Tools.BRIDGE_FILES) do allowed_names[name] = nil end
  end
  if opts.bridge_down then
    -- Only what works without the bridge. The reader's own choice still
    -- decides whether a command may run on the device: with commands set to
    -- the bridge, there is nowhere left to run one.
    local can_device = device_ok and mode ~= "bridge"
    for name in pairs(Tools.BRIDGE_FILES) do allowed_names[name] = nil end
    if not can_device then
      allowed_names.run_shell, allowed_names.check_job, allowed_names.kill_job = nil, nil, nil
    end
  end

  for _, spec in ipairs(Tools.specs) do
    local name = spec["function"].name
    if mode == "chat" and not Tools.chat_tool(name) then
      allowed_names[name] = nil
    end
    if name == "run_shell" then
      -- The reader's "commands run on" choice narrows what the model is
      -- offered. In device-only mode with device commands switched off there
      -- is no shell tool at all: quietly sending it to the bridge would run
      -- the command somewhere the reader did not choose.
      local built = allowed_names.run_shell and Tools.run_shell_spec(spec, values, opts)
      if built then specs[#specs + 1] = built end
    elseif allowed_names[name] then
      specs[#specs + 1] = spec
    end
  end
  return specs
end

--- A copy of the run_shell spec for a session whose bridge is unreachable: the
--- description says so, and the only place a command may run is this reader.
--- The copy matters — the spec is shared by every session.
function Tools.device_only_spec(spec)
  return Tools.only_run_shell_spec(spec, "device", true)
end

--- The run_shell spec as this reader's choice allows it. Returns the shared
--- spec unchanged for "both" with device commands on (nothing to narrow), a
--- narrowed copy for an exclusive choice, or nil when that choice points at a
--- place where commands are switched off.
function Tools.run_shell_spec(spec, values, opts)
  opts = opts or {}
  local mode = Settings.run_target(values)
  if opts.bridge_down then
    if not values.allow_device_commands or mode == "bridge" then return nil end
    return Tools.only_run_shell_spec(spec, "device", true)
  end
  if mode == "both" then
    if values.allow_device_commands then return spec end
    return Tools.only_run_shell_spec(spec, "bridge", false)
  end
  if mode == "device" and not values.allow_device_commands then return nil end
  return Tools.only_run_shell_spec(spec, mode, false)
end

--- One place, one target: the description and the target enum for a spec that
--- must not offer the other machine. Never mutates the shared spec.
function Tools.only_run_shell_spec(spec, target, bridge_down)
  local fn = spec["function"]
  local description
  if target == "device" then
    description = "Run one shell command on this e-reader and get its exit code, "
      .. "standard output and standard error. This is how you inspect the reader, "
      .. "work on KOReader files, build or lint a plugin, and use tools that have a "
      .. "command line. The command runs in a non-interactive shell in the reader's "
      .. "device working directory, as a job: it can run for minutes, you get its "
      .. "job id, check_job shows what is new, and kill_job stops it. Its output is "
      .. "capped per stream, so ask for less rather than dumping a whole build log."
    if bridge_down then
      description = description .. " The machine behind the bridge cannot be "
        .. "reached right now, so the only place a command may run is this e-reader."
    end
  else
    description = "Run one shell command on the machine behind the bridge and get "
      .. "its exit code, standard output and standard error. This is how you inspect "
      .. "the system, build things, run tests and use tools that have a command line. "
      .. "The command runs in a non-interactive shell in the bridge's working "
      .. "directory, and cannot ask you anything, so never start something "
      .. "interactive (no editors, no prompts). A command that runs longer than the "
      .. "wait is left running: you are given its job id and can check_job or "
      .. "kill_job afterwards. Output may be cut at the bridge's cap and will say so; "
      .. "use head, tail or grep to ask for less."
  end
  description = description .. " Pass the complete shell line in the required command field."
  local copy = {
    type = spec.type,
    ["function"] = {
      name = fn.name,
      description = description,
      parameters = {
        type = fn.parameters.type,
        properties = {},
        required = fn.parameters.required,
      },
    },
  }
  for name, property in pairs(fn.parameters.properties or {}) do
    copy["function"].parameters.properties[name] = property
  end
  copy["function"].parameters.properties.target = {
    type = "string", enum = { target },
    description = target == "device"
      and ("Where to run: \"device\" — this e-reader. The reader has chosen to run "
        .. (bridge_down and "the only possible place for a command here." or "every command here."))
      or ("Where to run: \"bridge\" — the machine behind the bridge. The reader has "
        .. "chosen to run every command there."),
  }
  return copy
end

--- Backends the bridge can search with, no key needed. Kept here as well as in
--- the bridge so the reader can tell "set up" from "chosen but unusable".
local KEYLESS_SEARCH = { searxng = true, duckduckgo = true }

--- Backends the bridge knows by name. Kept in sync with SEARCH_PROVIDERS in
--- agent_tools.py: adding a backend there means adding its description here.
Tools.SEARCH_PROVIDERS = {
  searxng = "SearXNG — your own instance, no key",
  tavily = "Tavily — key from tavily.com",
  brave = "Brave Search — key from brave.com/search/api",
  serper = "Serper — Google results, key from serper.dev",
  exa = "Exa — key from exa.ai",
  firecrawl = "Firecrawl — key from firecrawl.dev",
  duckduckgo = "DuckDuckGo — no key; scraped, can break",
}

--- True when the machine says it has a search backend it can actually use.
--- The bridge reports which backend is in force and *whether* it holds a key,
--- never the key itself, so this is all the reader needs to ask.
function Tools.bridge_search_ready(bridge_search)
  if type(bridge_search) ~= "table" then return false end
  local provider = tostring(bridge_search.provider or "none")
  if not Tools.SEARCH_PROVIDERS[provider] then return false end
  if provider == "searxng" then return not Util.is_empty(bridge_search.searxng_url) end
  if KEYLESS_SEARCH[provider] then return true end
  return bridge_search.has_key and true or false
end

--- Automatic prefers an already-configured bridge. A selected reader backend
--- with credentials uses the reader, as does every reader-only session.
function Tools.search_uses_bridge(values, bridge_search, opts)
  opts = opts or {}
  if Settings.run_target(values) == "chat" or Settings.run_target(values) == "device" or opts.bridge_down then return false end
  if not Tools.bridge_search_ready(bridge_search) then return false end
  local search = Settings.search(values)
  return search.provider == "auto" or not Settings.search_configured(values)
end

--- Which tools will not be offered, with a short reason, for the status page.
function Tools.withheld(values, bridge_search, opts)
  local offered = {}
  for _, spec in ipairs(Tools.for_api(values, bridge_search, opts)) do
    offered[spec["function"].name] = true
  end
  local withheld = {}
  for _, spec in ipairs(Tools.specs) do
    local name = spec["function"].name
    if not offered[name] then
      withheld[#withheld + 1] = name
    end
  end
  return withheld
end

--- Why one tool is not being offered, in the reader's terms. Used by the "What
--- the AI may do" page, so a tool that is missing has a reason next to it rather
--- than a bare name.
function Tools.withheld_reason(name, values, bridge_search, opts)
  if name == "web_search" or name == "fetch_page" then
    if not values.allow_web then return "web use is switched off" end
    if not values.allow_network_commands then return "network commands are switched off, so the web tools are too" end
    if Settings.search_provider(values).id == "none" then return "web search is switched off in Web search settings" end
    local _, err = Settings.local_search(values)
    return err or "web use is switched off"
  end
  if Settings.run_target(values) == "chat" and not Tools.chat_tool(name) then return "Chat & web is selected" end
  if Settings.run_target(values) == "device" and Tools.BRIDGE_FILES[name] then
    return "this reader is selected; use run_shell on the reader instead of a bridge tool"
  end
  if opts and opts.bridge_down then
    -- Everything that needs the machine behind the bridge is gone for now.
    if name == "run_shell" then
      if not values.allow_device_commands then
        return "running commands on this reader is switched off"
      end
      return "commands are switched off right now: they are set to run on the "
        .. "machine behind the bridge, which cannot be reached right now"
    end
    if name == "check_job" or name == "kill_job" then
      return "there are no jobs: the machine behind the bridge cannot be reached"
    end
    if name == "ask_reader" then
      return "long-run mode: there is nobody there to answer a question, so decide "
        .. "and report what you assumed"
    end
    return "the machine behind the bridge cannot be reached right now"
  end
  if name == "ask_reader" then
    return "long-run mode: there is nobody there to answer a question, so decide "
      .. "and report what you assumed"
  end
  if name == "write_file" or name == "edit_file" or name == "make_directory" then
    return "file changes are switched off"
  end
  if name == "remove_path" then
    return "deleting is switched off"
  end
  if name == "run_shell" and Settings.run_target(values) == "device"
      and not values.allow_device_commands then
    return "commands are set to run on this reader, but running commands on this "
      .. "reader is switched off"
  end
  return "switched off"
end

--- Turn a bridge answer into the text the model receives.

--- Two things matter here: the model must be able to tell a cut answer from a
--- complete one, and the conversation must not grow without limit (every round
--- re-sends every earlier result).
function Tools.for_model(name, data, values)
  if name == "ask_reader" then
    -- The answer, as a sentence rather than JSON: it is a person's words, and
    -- the model should read it as one.
    if data and data.no_answer then
      return "The reader did not answer: " .. tostring(data.no_answer)
        .. " Make the decision yourself and say plainly what you assumed."
    end
    return "The reader answered: " .. tostring(data and data.answer or "")
  end
  local limit = tonumber(values.max_result_chars) or 12000
  local encoded = require("koshell.api.http").encode(data) or "{}"
  if #encoded <= limit then
    return encoded, false
  end
  local cut = encoded:sub(1, limit)
    .. "\n[KOShell cut this answer at " .. limit .. " characters; it was "
    .. #encoded .. " long. Ask for less: read a range, add a file_glob, or use "
    .. "a command such as head, tail or grep.]"
  return cut, true
end

--- One line describing a finished tool call for the transcript, so the reader
--- can see what happened without reading the JSON.
function Tools.outcome_line(name, ok, data, err)
  if not ok then
    return "refused: " .. tostring(err)
  end
  if name == "ask_reader" then
    -- What the reader answered is the whole point: it goes in the transcript in
    -- their words, because it was their decision.
    if data and data.no_answer then return "no answer: " .. tostring(data.no_answer) end
    return "you answered: " .. Util.one_line(data and data.answer or "", 70)
  elseif name == "run_shell" then
    local status = tostring(data.status or "")
    local exit_code = data.exit_code
    local parts = { status }
    if exit_code ~= nil then parts[#parts + 1] = "exit " .. tostring(exit_code) end
    if data.duration then parts[#parts + 1] = Util.format_seconds(data.duration) end
    return table.concat(parts, ", ")
  elseif name == "check_job" then
    return tostring(data.status or "") .. (data.exit_code and (" exit " .. tostring(data.exit_code))
      or "")
  elseif name == "kill_job" then
    return "stopped"
  elseif name == "read_file" then
    return (data.binary and "a binary file" or (tostring(data.size or 0) .. " bytes"))
      .. (data.truncated and ", partly read" or "")
  elseif name == "write_file" then
    return (data.created and "created " or "wrote ") .. tostring(data.bytes_written or 0) .. " bytes"
  elseif name == "edit_file" then
    return tostring(data.replacements or 0) .. " replacement(s)"
  elseif name == "list_dir" then
    return tostring(data.count or 0) .. " entries" .. (data.truncated and " (cut)" or "")
  elseif name == "search_files" then
    return tostring(data.count or 0) .. " hit(s) in "
      .. tostring(data.files_scanned or 0) .. " files"
  elseif name == "web_search" then
    return tostring(data.count or 0) .. " result(s) from " .. tostring(data.provider or "?")
      .. (data.took_ms and (" in " .. tostring(data.took_ms) .. "ms") or "")
  elseif name == "fetch_page" then
    return tostring(data.chars or 0) .. " characters from "
      .. Util.one_line(data.final_url or data.url or "", 50)
  elseif name == "make_directory" then
    return data.created and "created" or "already there"
  elseif name == "remove_path" then
    return "deleted"
  end
  return "done"
end

--- A short excerpt of what a tool returned, for the session's work log: after
--- a trim the model can still see what a step *printed*, not merely that it
--- succeeded — which is the difference between "carry on" and "run it again
--- because I cannot see what it said". One line, bounded, best-effort: an
--- unknown shape simply gives no excerpt.
function Tools.result_digest(name, data)
  if type(data) ~= "table" then return "" end
  local text = ""
  if name == "run_shell" or name == "check_job" then
    text = tostring(data.stdout or "")
  elseif name == "ask_reader" then
    text = tostring((data and data.answer) or (data and data.no_answer) or "")
  elseif name == "read_file" then
    text = tostring(data.content or "")
  elseif name == "fetch_page" then
    text = tostring(data.text or data.content or "")
  elseif name == "web_search" then
    local parts = {}
    for index, result in ipairs(data.results or {}) do
      if index > 3 then break end
      parts[#parts + 1] = tostring((type(result) == "table"
        and (result.title or result.url)) or result or "")
    end
    text = table.concat(parts, " | ")
  elseif name == "search_files" then
    local parts = {}
    for index, hit in ipairs(data.hits or data.matches or {}) do
      if index > 3 then break end
      parts[#parts + 1] = tostring((type(hit) == "table"
        and (hit.path or hit.file)) or hit or "")
    end
    text = table.concat(parts, " | ")
  elseif name == "list_dir" then
    local parts = {}
    for index, entry in ipairs(data.entries or {}) do
      if index > 5 then break end
      parts[#parts + 1] = tostring((type(entry) == "table"
        and (entry.name or entry.path)) or entry or "")
    end
    text = table.concat(parts, " | ")
  end
  return Util.one_line(text, 160)
end

--- Carry out one tool call that the bridge answers in a single step.
--- run_shell is handled by the agent loop, which owns the job lifecycle.
--- `on_done(ok, data, err)` — data is the bridge's decoded answer.
function Tools.validate_call(call)
  if type(call) ~= "table" then return "the tool call must be an object" end
  local name, args = call.name, call.args
  if type(args) ~= "table" then
    return tostring(name) .. " arguments must be a JSON object"
  end
  local fn
  for _, spec in ipairs(Tools.specs) do
    if spec["function"].name == name then fn = spec["function"]; break end
  end
  if not fn then return nil end -- The policy reports unavailable tool names.
  local schema = fn.parameters
  local required = {}
  for _, key in ipairs(schema.required or {}) do required[key] = true end
  for key, field in pairs(schema.properties or {}) do
    local value = args[key]
    if value == nil and required[key] then
      return name .. " was called without a " .. key .. ". The " .. key
        .. " parameter is required; send it explicitly in the arguments object. Nothing ran."
    end
    if value ~= nil then
      local kind = type(value)
      local valid = kind == field.type
      if field.type == "integer" then
        valid = kind == "number" and value == value and value ~= math.huge
          and value ~= -math.huge and value == math.floor(value)
      elseif field.type == "array" then
        valid = kind == "table"
        if valid then
          for index in pairs(value) do
            if type(index) ~= "number" or index < 1 or index > #value or index % 1 ~= 0 then valid = false; break end
          end
          for _, item in ipairs(value) do
            if field.items and type(item) ~= field.items.type then valid = false; break end
          end
        end
      end
      if not valid then
        return name .. "." .. key .. " must be a " .. tostring(field.type) .. ". Nothing ran."
      end
      if kind == "string" then
        -- Empty file content and replacement text are meaningful. Paths,
        -- queries, IDs and commands must always contain something usable.
        if (required[key] and key ~= "content" and key ~= "replace" and Util.is_empty(value))
            or (field.minLength and #value < field.minLength) then
          return name .. "." .. key .. " must be a non-empty string. Nothing ran."
        end
      end
      if field.enum then
        local found = false
        for _, choice in ipairs(field.enum) do if value == choice then found = true; break end end
        if not found then
          return name .. "." .. key .. " must be one of: " .. table.concat(field.enum, ", ") .. ". Nothing ran."
        end
      end
    end
  end
end

function Tools.run(values, call, on_done, schedule, opts)
  opts = opts or {}
  local args = call.args or {}
  local name = call.name
  if Settings.run_target(values) == "chat" and not Tools.chat_tool(name) then
    return on_done(false, nil, "Chat & web is selected. File and shell tools are off.")
  end
  if Settings.run_target(values) == "device" then
    local bridge_job = (name == "check_job" or name == "kill_job")
      and not DeviceExec.is_device_job(args.job_id)
    if Tools.BRIDGE_FILES[name] or bridge_job then
      on_done(false, nil, "This reader is selected. Use run_shell on this reader; bridge tools are unavailable.")
      return
    end
  end

  local validation_error = Tools.validate_call(call)
  if validation_error then
    on_done(false, nil, validation_error)
    return function() end
  end

  if name == "check_job" then
    -- A job id that names the device is a local job: its files live on this
    -- reader, so the bridge would only ever answer "no such job".
    if DeviceExec.is_device_job(args.job_id) then
      return DeviceExec.poll(values, args.job_id,
        { stdout = args.stdout_since, stderr = args.stderr_since }, on_done, schedule)
    end
    return Client.job(values, args.job_id,
      { stdout = args.stdout_since, stderr = args.stderr_since }, on_done, schedule)
  elseif name == "kill_job" then
    if DeviceExec.is_device_job(args.job_id) then
      return DeviceExec.kill(values, args.job_id, on_done, schedule)
    end
    return Client.kill(values, args.job_id, on_done, schedule)
  elseif name == "list_dir" then
    return Client.files_list(values, {
      path = args.path, recursive = args.recursive, depth = args.depth,
      show_hidden = args.show_hidden,
    }, on_done, schedule)
  elseif name == "read_file" then
    return Client.files_read(values, {
      path = args.path, offset = args.offset, limit = args.limit,
    }, on_done, schedule)
  elseif name == "write_file" then
    return Client.files_write(values, {
      path = args.path, content = args.content, mode = args.mode,
    }, on_done, schedule)
  elseif name == "edit_file" then
    return Client.files_edit(values, {
      path = args.path, find = args.find, replace = args.replace,
      replace_all = args.replace_all, expected_revision = call.review_revision,
    }, on_done, schedule)
  elseif name == "make_directory" then
    return Client.files_mkdir(values, { path = args.path }, on_done, schedule)
  elseif name == "remove_path" then
    return Client.files_remove(values, {
      path = args.path, recursive = args.recursive,
    }, on_done, schedule)
  elseif name == "search_files" then
    return Client.files_search(values, {
      pattern = args.pattern, path = args.path, regex = args.regex,
      case_sensitive = args.case_sensitive, file_glob = args.file_glob,
      max_results = args.max_results,
    }, on_done, schedule)
  elseif name == "web_search" then
    if not Settings.web_enabled(values) then
      on_done(false, nil, "web access is switched off in Web search or Permissions settings")
      return function() end
    end
    if not Tools.search_uses_bridge(values, opts.bridge_search, opts) then
      return DeviceWeb.search(values, args, on_done, schedule)
    end
    local search = Settings.search(values)
    local payload = {
      query = args.query,
      max_results = args.max_results or search.max_results,
    }
    if args.provider then
      payload.provider = args.provider
      local key = Settings.search_key_for(values, args.provider)
      if key ~= "" then payload.api_key = key end
    end
    return Client.search(values, payload, on_done, schedule)
  elseif name == "fetch_page" then
    if not Settings.web_enabled(values) then
      on_done(false, nil, "web access is switched off in Web search or Permissions settings")
      return function() end
    end
    if Settings.run_target(values) == "chat" or Settings.run_target(values) == "device" or opts.bridge_down then
      return DeviceWeb.fetch(values, args, on_done, schedule)
    end
    return Client.fetch(values, {
      url = args.url, max_chars = args.max_chars,
    }, on_done, schedule)
  end

  on_done(false, nil, "there is no way to carry out " .. tostring(name))
  return function() end
end

return Tools
