--[[--
The chat screen: what a session reads like, live.

One page, built from the session itself — the status at the top as a rounded
pill, the flow of what just happened below it, and the composer at the bottom.
It opens when a task starts, follows the run as it goes, and closes for good
when the reader puts it away (nothing re-opens it; Peek and the menu are one
tap away whenever they want it back).

The visual language is the reader's own: rounded cards and pills from
Size.radius (7px, screen-scaled — the same radius KOReader's own dialogs use),
their fonts and sizes, one ink of black-on-white. No new assets, no images,
nothing here needs a font the reader does not already have.

Two halves to the file:

* the pure parts — status text and the cards the flow is made of, built as
  plain data from the session. These are what the tests exercise, and they
  work without any KOReader widget around;
* the screen — the widgets those cards become, lazily required so a build
  without the widgets (a desktop harness, a future test) still gets the pure
  answers and simply answers "there is no screen here".
]]

local Util = require("koshell.core.util")
local _ = require("gettext")

local Chat = {}

-- The friendly phrasing of a phase: the loop's own names, in the words a chat
-- window uses. The reader learns "◌ Thinking…" once and then knows every
-- line on the screen by the same glance.
Chat.phrases = {
  connecting = "Connecting to Wi-Fi…",
  preflight = "Asking the machine what it has…",
  thinking = "Thinking…",
  compacting = "Compacting context…",
  tools = "Choosing the next step…",
  starting = "Starting a command…",
  poll = "Running a command…",
  running = "Working on it…",
  confirming = "Waiting for your approval…",
  asking = "Asking you something…",
  retry = "A blip — trying again…",
  switched = "Switching provider…",
  done = "Finished",
  failed = "Stopped",
  cancelled = "Stopped",
  interrupted = "Parked — pick it up any time",
  idle = "Ready",
}
Chat.DEFAULT_PHRASE = "Working…"

-- How many cards the flow keeps on screen. A very long chat shows its newest
-- cards; the full transcript (everything, uncut) is one tap away in the
-- viewer, and the work log already tells the model what it did.
Chat.CARD_LIMIT = 60

--- The status phrase for a session: where the run is, in chat words.
function Chat.phrase(session)
  if not session then return Chat.DEFAULT_PHRASE end
  local phase = tostring(session.status_phase or session.state or "")
  return Chat.phrases[phase] or Chat.DEFAULT_PHRASE
end

--- The two header lines: the phrase and the elapsed time, then the live
--- detail (what it is literally doing) when there is one. Plain data, so it
--- is the same string the pill shows and the tests check.
function Chat.status_text(session, now)
  if not session then return "" end
  now = now or os.time()
  local elapsed = Util.format_seconds(now - (session.started_at or now))
  local line = Chat.phrase(session) .. "  ·  " .. elapsed
  local detail = Util.trim(tostring(session.status_plain or ""))
  if detail ~= "" and detail ~= Chat.phrase(session) then
    line = line .. "\n" .. Util.one_line(detail, 120)
  end
  return line
end

--- One feed event as a card's data: how it reads, what a tap opens. nil for
--- events the flow should skip (nothing, today).
function Chat.card_for(event)
  if not event or Util.is_empty(event.text) then return nil end
  local kind = tostring(event.kind or "")
  if kind == "user" then
    return { kind = "you", name = "YOU", body = event.text }
  elseif kind == "assistant" then
    return { kind = "answer", name = "KOSHELL", body = event.text }
  elseif kind == "thinking" or kind == "reasoning" or kind == "reasoning_content" then
    return { kind = "thought", name = "its thoughts", body = event.text }
  elseif kind == "tool" then
    return { kind = "tool", name = "step", body = event.text, undo = type(event.meta) == "table" and event.meta.undo }
  elseif kind == "error" then
    return { kind = "error", name = "error", body = event.text }
  end
  return { kind = "note", name = nil, body = event.text }
end

--- The status symbol: one character, the way a status light reads — a dot
--- while it works, a tick when it is done, an exclamation when it failed, a
--- pause for a parked run. This is the only glyph the window adds, and every
--- reading font has it.
function Chat.status_glyph(session)
  if not session then return "•" end
  if session.interrupted then return "II" end
  local state = tostring(session.state or "")
  if state == "done" then return "✓" end
  if state == "failed" then return "!" end
  if state == "cancelled" then return "x" end
  return "•"
end

--- The line under the status while a run is working: what it is doing right
--- now — the step it is on, the command in flight, the job it is watching —
--- or empty when there is nothing live to say. This is the Peek, in the
--- window: one place, always on screen while it works.
function Chat.working_line(session)
  if not session then return "" end
  local parts = {}
  if (session.round or 0) > 0 then
    parts[#parts + 1] = _("step ") .. tostring(session.round)
  end
  local detail = Util.trim(tostring(session.status_plain or ""))
  if detail ~= "" then parts[#parts + 1] = Util.one_line(detail, 90) end
  if session.job and session.job.id then
    parts[#parts + 1] = _("job ") .. tostring(session.job.id):sub(1, 8)
  end
  return table.concat(parts, "  ·  ")
end

--- What it is doing right now, in words — the compact Claude Code view. Two
--- short lines, each optional:
--   `now.thinking`: the freshest reasoning block, condensed to a sentence —
--     the "why". Empty until it has thought.
--   `now.todo`: the freshest tool line, which already reads as an action with
--     its reason ("run_shell: ls ~/notes -- you approved it") — the "what".
-- The pair is the narration a watcher reads while it works: not just the raw
-- command, but the short thought behind it and the step it is on.
function Chat.narration(session)
  local now = { thinking = "", todo = "" }
  if not session or type(session.transcript) ~= "table" then return now end
  for index = #session.transcript, 1, -1 do
    local entry = session.transcript[index]
    if type(entry) ~= "table" then
      -- skip
    elseif entry.kind == "thinking" and now.thinking == "" then
      now.thinking = Util.summary(entry.text)
    elseif entry.kind == "tool" and now.todo == "" then
      now.todo = Util.one_line(entry.text, 90)
    end
    if now.thinking ~= "" and now.todo ~= "" then break end
  end
  return now
end

--- The meter line Claude Code keeps visible: how much the run has spent so
--- far, while it is still going. "<n> in / <n> out / <n> turns · ~$cost". Empty
--- when the provider reported nothing (zero means "not reported", never a
--- guess). This is the one number a watcher looks at to tell if a long job is
--- cheap or burning a budget.
function Chat.usage_line(session)
  if not session then return "" end
  local usage = session.usage
  if not usage or type(usage) ~= "table" then return "" end
  local prompt = tonumber(usage.prompt or 0) or 0
  local completion = tonumber(usage.completion or 0) or 0
  if prompt == 0 and completion == 0 then return "" end
  local parts = {
    Util.format_number(prompt) .. " in",
    Util.format_number(completion) .. " out",
  }
  local turns = tonumber(usage.turns or 0) or 0
  if turns > 0 then parts[#parts + 1] = Util.format_number(turns) .. " " .. _("turns") end
  local cost = tonumber(usage.cost or 0) or 0
  if cost > 0 then parts[#parts + 1] = string.format("~$%.4f", cost) end
  return table.concat(parts, " / ")
end

--- The flow as cards (data), newest last: what the chat screen shows. Reads
--- top to bottom like a chat — the reader asks, it thinks, it acts, it
--- answers — and the newest card is the thing to watch.
function Chat.cards(session, opts)
  local newest = {}
  local transcript = (session and session.transcript) or {}
  for index = #transcript, 1, -1 do
    local spec = Chat.card_for(transcript[index])
    if spec and not (opts and opts.reading_only and ((spec.kind == "tool" and not spec.undo) or spec.kind == "thought")) then
      newest[#newest + 1] = spec
      if #newest >= Chat.CARD_LIMIT then break end
    end
  end
  local cards = {}
  for index = #newest, 1, -1 do cards[#cards + 1] = newest[index] end
  return cards
end

--- (The screen itself moved to koshell/ui/app.lua — this module is the
--- chat's pure data now: the phrases, the cards and the two live lines. What
--- is left here runs in the tests without a single widget around it.)

-- (the window builder below was replaced by koshell/ui/app.lua)

-- (the old window wiring below is app.lua's now)

return Chat
