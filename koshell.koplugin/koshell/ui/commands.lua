--[[--
The /commands: the same things the menu does, typed in one line.

Two ways in, one definition. A reader on an e-ink keyboard taps the menu entry
(**Commands**) and picks from a list; a reader with a physical keyboard (or who
simply likes typing) writes `/model gpt-5.4` in the task box. Both end up in this
table, so a command cannot exist in one and not the other — and the table *is* the
help text, so there is nothing to keep in sync by hand.

The parser is deliberately strict: only a leading "/" makes something a command,
and only a word that is a real command. A task that begins with a slash-word
("/etc needs cleaning up") is still a task, and the model hears it as one.
]]

local Util = require("koshell.core.util")
local Icons = require("koshell.ui.icons")

local Commands = {}

--- Every command: `name`, the glyph it wears in a list, what to write on the
--- line, one sentence of help, and what it does. `run(plugin, rest)` may return
--- false plus a sentence when the argument was not usable — so `/provider nonsense`
--- says so instead of doing nothing.
Commands.list = {
  {
    name = "help", icon = "question", usage = "/help",
    help = "This list.",
    run = function(plugin) plugin:show_commands() end,
  },
  {
    name = "new", icon = "session", usage = "/new",
    help = "Save the current chat and start a fresh conversation.",
    run = function(plugin) return require("koshell.ui.app").new_chat(plugin) end,
  },
  {
    name = "ask", icon = "session", usage = "/ask <what to do>",
    help = "Start a task. Plain text does the same; this is for when you want to "
      .. "be sure it is a task and not a command.",
    run = function(plugin, rest)
      if Util.is_empty(rest) then
        plugin:ask_task()
        return true
      end
      plugin:run_task(rest)
    end,
  },
  {
    name = "status", icon = "thinking", usage = "/status",
    help = "Opens the KOShell window: the chat and what it is doing right now.",
    run = function(plugin) plugin:peek_status() end,
  },
  {
    name = "activity", icon = "reasoning", usage = "/activity",
    help = "Opens the KOShell window: the whole chat — what you asked, every "
      .. "step with its output, and its own thinking.",
    run = function(plugin) plugin:show_activity() end,
  },
  {
    name = "resume", icon = "resume", usage = "/resume",
    help = "Pick up a run that was parked (a screen switch, a restart).",
    run = function(plugin) plugin:resume_session() end,
  },
  {
    name = "stop", icon = "stopped", usage = "/stop",
    help = "Stop the run: the request in flight, the command on the machine, or "
      .. "a parked run waiting to be picked up.",
    run = function(plugin) plugin:stop_session() end,
  },
  {
    name = "steer", icon = "steer", usage = "/steer <what to say>",
    help = "Say something to a run that is already working: it reaches the model "
      .. "before its next step.",
    run = function(plugin, rest)
      if Util.is_empty(rest) then
        plugin:steer_session()
        return true
      end
      if not plugin:session_running() then
        return false, "nothing is running to steer"
      end
      local session = plugin:current_session()
      if not (session and session:steer(rest)) then
        return false, "nothing is running to steer"
      end
      plugin:show_toast("Sent to KOShell.")
      return true
    end,
  },
  {
    name = "model", icon = "settings", usage = "/model [name]",
    help = "With a name, use that model. On its own, the model list.",
    run = function(plugin, rest)
      if Util.is_empty(rest) then
        plugin:show_items_menu("Model", plugin:model_items())
        return true
      end
      plugin:set_model(Util.trim(rest))
      return true
    end,
  },
  {
    name = "provider", icon = "switched", usage = "/provider [name]",
    help = "With a provider id, switch to it. On its own, the provider list.",
    run = function(plugin, rest)
      if Util.is_empty(rest) then
        plugin:show_items_menu("Provider", plugin:provider_items())
        return true
      end
      return plugin:set_provider(Util.trim(rest))
    end,
  },
  {
    name = "settings", icon = "settings", usage = "/settings",
    help = "AI settings: provider, model, key, endpoint, rounds, waits, the "
      .. "backup provider.",
    run = function(plugin) plugin:show_ai_settings() end,
  },
  {
    name = "bridge", icon = "settings", usage = "/bridge",
    help = "Bridge settings: the machine's address and its token.",
    run = function(plugin) plugin:show_bridge_settings() end,
  },
  {
    name = "safety", icon = "safety", usage = "/safety",
    help = "What it may do, and what it must ask about first.",
    run = function(plugin) plugin:show_safety_settings() end,
  },
  {
    name = "appearance", icon = "settings", usage = "/appearance",
    help = "Choose monochrome symbols or plain text controls.",
    run = function(plugin)
      plugin:show_items_menu("Appearance", plugin:appearance_items())
    end,
  },
  {
    name = "icons", icon = "question", usage = "/icons",
    help = "Draw every icon KOShell uses, with what each one means — the quickest "
      .. "way to see whether your reader can draw them.",
    run = function(plugin) plugin:show_icon_preview() end,
  },
  {
    name = "plan", icon = "plan", usage = "/plan [on|off]",
    help = "Plan mode: it may look and read, but not change anything.",
    run = function(plugin, rest) return plugin:set_switch("plan_mode", rest) end,
  },
  {
    name = "long", icon = "waiting", usage = "/long [on|off]",
    help = "Long-run mode: give it the task, put the reader down, up to 200 rounds.",
    run = function(plugin, rest) return plugin:set_switch("long_run", rest) end,
  },
  {
    name = "memory", icon = "memory", usage = "/memory [on|off]",
    help = "No tidying: keep the whole conversation and never drop your original "
      .. "request. Only the AI service's own limit can shrink it, and your request "
      .. "survives even that.",
    run = function(plugin, rest)
      return plugin:set_switch("no_context_compaction", rest)
    end,
  },
  {
    name = "terminal", icon = "command", usage = "/terminal",
    help = "A command line of your own on that machine, with no AI in it.",
    run = function(plugin) plugin:open_terminal() end,
  },
  {
    name = "sessions", icon = "session", usage = "/sessions",
    help = "Sessions KOShell saved: read one again, or delete it.",
    run = function(plugin) plugin:show_sessions() end,
  },
  {
    name = "log", icon = "read", usage = "/log",
    help = "KOShell's own log — the reader-side record.",
    run = function(plugin) plugin:show_local_log() end,
  },
  {
    name = "about", icon = "session", usage = "/about",
    help = "Where everything is, in one screen.",
    run = function(plugin) plugin:show_about() end,
  },
}

--- The command with this name, or nil.
function Commands.find(name)
  name = tostring(name or ""):lower()
  for _, command in ipairs(Commands.list) do
    if command.name == name then return command end
  end
  return nil
end

--- Is this line a command? Returns the name and the rest, or nil for a task.
--- Only a leading "/" counts, and only a word that is a real command: "/etc is
--- full" is a task, and the model should hear it as one.
function Commands.parse(text)
  local line = Util.trim(text or "")
  if line:sub(1, 1) ~= "/" then return nil end
  local word, rest = line:match("^/([%w_%-]+)%s*(.*)$")
  if not word or not Commands.find(word) then return nil end
  return word:lower(), Util.trim(rest or "")
end

--- Run one line. Returns true when it was a command (whatever came of it), or
--- false when it was a task after all, so the caller starts a session instead.
function Commands.run(text, plugin)
  if not plugin then return false end
  local name, rest = Commands.parse(text)
  if not name then return false end
  local command = Commands.find(name)
  local ok, message = command.run(plugin, rest)
  if ok == false then
    plugin:show_toast(tostring(message or ("/" .. name .. " needs something else")))
  end
  return true, ok ~= false
end

--- The list, as a KOReader menu. Tapping runs the command; the ones that want an
--- argument open the task box with the command already written out, so nobody has
--- to spell it on an e-ink keyboard.
function Commands.items(plugin)
  local items = {}
  for _, command in ipairs(Commands.list) do
    items[#items + 1] = {
      text = Icons.line(command.icon, command.usage),
      help_text = command.help,
      callback = function()
        if command.usage:find("[<[]") then
          plugin:ask_command(command.name)
          return
        end
        command.run(plugin, "")
      end,
    }
  end
  return items
end

--- The help screen: the table itself, so nothing can drift out of date.
function Commands.help_text()
  local lines = {
    "Commands. Type one in the task box (the one that asks what KOShell should do), "
      .. "or tap the one you want under Commands in the menu.",
    "",
  }
  for _, command in ipairs(Commands.list) do
    lines[#lines + 1] = Icons.line(command.icon, command.usage)
    lines[#lines + 1] = "    " .. command.help
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "Anything else you type is a task — with or without a slash."
  return table.concat(lines, "\n")
end

return Commands
