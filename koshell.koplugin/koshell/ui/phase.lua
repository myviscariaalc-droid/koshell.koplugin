-- Shared status labels and monochrome symbols for the loop and transcript.
-- icons.lua checks the reader's fonts and provides ASCII fallbacks.

local Icons = require("koshell.ui.icons")

local Phase = {}

--- The glyph each state wears. One per loop state, so a status line that does
--- not name a phase still gets the right picture.
Phase.icons = {
  idle = "session",
  start = "thinking",
  preflight = "waiting",
  connecting = "waiting",
  thinking = "thinking",
  tools = "tool",
  confirming = "approval",
  -- The model has asked the reader something and is waiting for the answer: the
  -- one state where the thing being waited for is a *tap*, not a machine.
  asking = "question",
  starting = "command",
  poll = "command",
  running = "tool",
  done = "done",
  failed = "failed",
  cancelled = "stopped",
  interrupted = "parked",
}

--- The states where the glyph is about something happening *now*, and so is worth
--- turning into a spinner while the line ticks: it says the machine is alive even
--- when nothing else on the screen changes for twenty seconds.
Phase.spinning = {
  start = true, preflight = true, connecting = true, thinking = true, tools = true,
  starting = true, poll = true, running = true,
}

--- The glyph for a phase. Two kinds of name are accepted on purpose, because
--- callers reach for both and the mix-up is silent: a *state* ("poll", "running",
--- "interrupted") maps to the glyph for that state, and an *icon name* ("command",
--- "parked") is one already and is used as it is. Unknown names get the thinking
--- glyph rather than nothing at all.
function Phase.icon(phase)
  local name = tostring(phase or "")
  if Icons.set[name] then return name end
  return Phase.icons[name] or "thinking"
end

--- A status line with its symbol or ASCII prefix.
function Phase.line(phase, text, style)
  return Icons.line(Phase.icon(phase), text, style)
end

--- The ticking form: a spinner frame while the phase is a live one, the plain
--- glyph otherwise, and the elapsed time at the end. `step` only has to move on.
function Phase.ticking(phase, text, seconds, step, style)
  text = tostring(text or "")
  local tail = seconds and (" " .. tostring(seconds)) or ""
  if Phase.spinning[tostring(phase or "")] then
    local frame = Icons.spin(step, style)
    if frame == "" then return text .. tail end
    return frame .. " " .. text .. tail
  end
  return Phase.line(phase, text, style) .. tail
end

--- A short description of the current state.
Phase.names = {
  preflight = "asking the bridge what the machine is",
  connecting = "connecting to Wi-Fi",
  thinking = "thinking",
  tools = "choosing what to do next",
  confirming = "waiting for your approval",
  asking = "asking you a question",
  starting = "starting a command",
  poll = "a command is running",
  running = "using one of its tools",
  done = "finished",
  failed = "stopped by an error",
  cancelled = "stopped",
  interrupted = "stopped when this screen went away",
}

function Phase.name(state)
  return Phase.names[tostring(state or "")] or tostring(state or "")
end

return Phase
