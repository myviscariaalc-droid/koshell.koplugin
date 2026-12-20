--[[--
The agent loop: think, act, look at what happened, repeat, answer.

It is a small state machine driven by KOReader's UI loop, so nothing blocks the
screen and the status line can keep ticking ("Thinking... 12s", "Running df -h...
3s"). Every step does one thing and then schedules the next:

  preflight -> ask the bridge what machine this is (health, policy)
  thinking  -> one AI request
  tools     -> take the next tool call: check it, maybe ask the reader, run it
  poll      -> a command is running: poll it until it finishes or the wait ends
  answer    -> show the result

It is deliberately possible to inject the AI, the bridge client, the tools, the
policy and the dialogs, which is how the tests drive a whole session without a
screen or a network.
]]

local Settings = require("koshell.core.settings")
local Http = require("koshell.api.http")
local Llm = require("koshell.api.llm")
local Connection = require("koshell.api.connection")
local Client = require("koshell.bridge.client")
local Tools = require("koshell.agent.tools")
local Policy = require("koshell.agent.policy")
local Prompt = require("koshell.agent.prompt")
local Util = require("koshell.core.util")
local Titles = require("koshell.core.chat_titles")
local Log = require("koshell.core.logger")
local Phase = require("koshell.ui.phase")
local _ = require("gettext")

local Loop = {}
Loop.__index = Loop

Loop.POLL_INTERVAL = 1.0
-- How many transcript lines a session keeps in memory. The transcript is what
-- the "what happened" view rebuilds on every redraw, so an unbounded one is the
-- surest way to run a long conversation out of memory on
-- an e-reader. When it grows past this, the oldest lines are dropped and a note
-- says so; the conversation the model sees is bounded separately by
-- max_context_bytes.
Loop.TRANSCRIPT_LIMIT = 400
-- One transcript entry is never kept longer than this. Reasoning models can
-- emit 20-50k chars in a single turn; without a per-entry cap 400 "lines"
-- is still megabytes of retained text plus a megabytes-long concat on every
-- redraw/viewer/save. Model context is untouched (messages + for_model).
Loop.TRANSCRIPT_ENTRY_LIMIT = 3000
-- Display copies are bounded separately from storage: transcript_text()
-- rebuilds whole strings on every tick/redraw.
Loop.TRANSCRIPT_TEXT_LIMIT = 100000
Loop.TRANSCRIPT_LINE_LIMIT = 600
-- Without the original reader request, old-turn trimming keeps the machine
-- facts but loses the goal: the model answers something else or restarts work
-- it already did. The request message itself is now pinned through every trim
-- (Loop:_original_request_message); this one-line copy is only the fallback,
-- for a request too big to be worth its bytes.
Loop.PROMPT_MEMORY_CHARS = 1200
-- A pinned request is kept whole while it is within this size. An e-reader
-- keyboard never types anything near it; the bound exists so a giant paste
-- cannot ride in front of every later request forever.
Loop.ORIGINAL_REQUEST_CHARS = 65536
-- A hard cap on how many messages the conversation may hold, independent of the
-- byte-based trim. The byte trim (max_context_bytes) is the primary guard, but
-- it only runs when the whole conversation can be JSON-encoded; if encoding ever
-- fails, or a single huge tool result keeps the tail over the byte limit, this
-- count cap still stops a long conversation from growing without bound and
-- running the e-reader out of memory.
-- 400 is deliberate. A round of tool calls costs four to eight messages, so
-- the old 120 meant the cap fired every couple of rounds on a working session
-- — and once crossed it fired *again every round*, dropping the model's
-- attempts, the refusal explanations and the nudges faster than it could read
-- them. That churn was the "it forgets what it was doing" of the real-world
-- transcripts: not the byte trim, the count trim, endlessly.
Loop.MAX_MESSAGES = 400
-- "Do not tidy the conversation" (settings: no_context_compaction). The byte
-- budget the conversation is held to while that is on: big enough that no
-- provider's context window is reached first (4 MB is around a million
-- tokens), small enough that a runaway session still cannot run a
-- memory-limited e-reader out of RAM. It is a backstop, not a working limit —
-- with tidying off, what actually stops a conversation is the provider's own
-- "too long" answer, which the session survives by halving its budget and
-- trimming then (with the original request kept whole).
Loop.UNTRIMMED_CONTEXT_BYTES = 4 * 1024 * 1024
-- The message-count backstop in the same mode (Loop.MAX_MESSAGES otherwise).
-- It exists for the one case the byte trim cannot help with — the whole
-- conversation failing to JSON-encode — and in every normal session the byte
-- backstop above is what binds, long before this one matters.
Loop.MAX_MESSAGES_UNTRIMMED = 1000
-- A single stored tool result never keeps more than this in messages: without
-- the cap, one huge answer (a full file dump, a reasoning echo) pins the byte
-- trim over the limit forever, so every later turn re-encodes and re-sends it
-- and trimming never catches up. The transcript still records the cut note.
Loop.MAX_TOOL_BYTES = 20000
-- Long-run mode: how many times a transient AI/network failure is retried
-- (with growing backoff) before the session gives up and says so.
Loop.MAX_LLM_RETRIES = 6
-- Every other session retries too: weak Wi-Fi on a reader is normal. The tries
-- stay few and close together, because a reader tapping "go" is standing there
-- watching — but each one now also *waits for the network to come back*
-- (Loop:schedule_next_think_online), which is what a sleeping Kindle radio
-- actually needs: its re-association takes far longer than any of these
-- delays, and a retry that fired inside the dead window was a wasted try.
-- The fourth try is for a link that flaps back down the moment it came up.
-- After these, the backup provider gets its turn (Loop:_fall_back) or the
-- session says honestly that it could not reach the AI.
Loop.MAX_QUICK_RETRIES = 4
Loop.QUICK_RETRY_DELAYS = { 2, 5, 12, 25 }
-- How long a retry keeps waiting for a reconnect that never finishes before
-- trying anyway: a dead network still fails fast at connect, which is just
-- this retry path again, so a stuck "connecting…" flow can never park a
-- session forever.
Loop.NETWORK_WAIT_SECONDS = 120
-- A repeated tool call is never refused. The reader asked for exactly that:
-- a model that re-runs a step is *told*, not blocked — the answer it gets back
-- carries a note saying the step already ran, and the work log (below) says
-- what every earlier step returned. A refusal was what made a model that had
-- lost its context spiral: it could not see the step's result anywhere and
-- could not run it again either.
Loop.MAX_IDENTICAL_CALLS = -1
-- How many rounds in a row that add *nothing new* before the session wraps up
-- honestly. "Nothing new" means every call in the round was a repeat of a step
-- already answered. The first such round gets a nudge carrying the work log;
-- a run that keeps not moving after the nudges is stopped honestly rather
-- than spending the reader's rounds and tokens. Generous on purpose: real
-- work never looks like this, and the cap exists for a run that is truly
-- stuck, never to police a model that is merely re-checking something.
Loop.MAX_NO_PROGRESS_ROUNDS = 12
Loop.MAX_NO_PROGRESS_ROUNDS_LONG_RUN = 30
-- The work log: every step this session completed, one line each, kept for
-- the whole session — unlike the conversation, which is trimmed to fit. It
-- rides in the system message of every request, so a model whose old turns
-- were trimmed away still knows exactly what it already did and what came of
-- it. That is the difference between "carry on" and "start over without
-- knowing you started" — the fix for the runs-in-circles problem at its root.
Loop.LOG_LIMIT = 80
-- The work log's byte budget: oldest lines are dropped first, with a note of
-- what went. Generous, because this is the model's durable memory — and still
-- a fraction of one request, never the bulk of it.
-- One work-log line: the call, its arguments, its outcome and an excerpt of
-- what it returned — enough that a model which lost the conversation to a
-- trim still knows what each step *did*, not merely that it succeeded.
Loop.LOG_STEP_CHARS = 400
Loop.LOG_BYTES = 20480
-- Back-compat alias: the recap sentence nudges carry is the work log.
Loop.RECAP_LIMIT = Loop.LOG_LIMIT
-- How many messages of history survive a trim, per mode. Whole rounds are kept,
-- so the model keeps the results of what it just did — losing them is how a
-- model ends up redoing work it already finished, which looks exactly like
-- going round in circles. Generous: a trim should leave the model with real
-- working memory, not a handful of lines it has to re-earn.
Loop.KEEP_TAIL = 24
Loop.KEEP_TAIL_LONG_RUN = 48
-- The provider itself can answer "this conversation does not fit my context
-- window". When it does, the session halves its own budget (down to this
-- floor), trims, and asks again — so a big, rarely-trimmed conversation is
-- safe on every provider, whatever its window size.
Loop.MAX_CONTEXT_SHRINKS = 3
Loop.MIN_CONTEXT_BYTES = 16384
-- After the rounds are used, how many further tool-calling answers are
-- humoured (the model is told to answer, but a wrapping-up model may take a
-- turn or two to comply) before the session stops for real.
Loop.MAX_FINAL_DISOBEDIENCE = 3
-- How often a long-run session checkpoints its transcript to disk while it
-- works, in rounds. A crash, a flat battery or a hard reboot mid-run leaves
-- a readable record instead of nothing.
Loop.CHECKPOINT_EVERY = 20

function Loop.new(plugin, opts)
  opts = opts or {}
  local session = setmetatable({}, Loop)
  session.plugin = plugin
  session.values = opts.values or Settings.values()
  session.schedule = opts.schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  session.llm = opts.llm or Llm
  session.connection = opts.connection or Connection
  session.connection_http = opts.connection_http
  session.connection_checked = nil
  session.preflight_pending = false
  session.preflight_cancel = nil
  session.client = opts.client or Client
  session.tools = opts.tools or Tools
  session.policy = opts.policy or Policy
  session.device_exec = opts.device_exec or require("koshell.device.exec")
  session.dialogs = opts.dialogs
  session.on_finish = opts.on_finish
  session.on_note = opts.on_note

  session.messages = {}
  session.transcript = {}
  session.remembered = {}
  session.queue = {}
  session.active_jobs = {}
  -- What the reader has said while it works (Loop:steer), waiting for the
  -- boundary where a new user turn is legal again.
  session.steering = {}
  -- How often each exact tool call has been asked for this session, by
  -- fingerprint, so a repeat can be told about (never refused).
  session.call_counts = {}
  -- Rounds in a row that added nothing new, and this round's tally of calls
  -- asked and calls that were new (a repeat of an answered step is not new).
  session.no_progress = 0
  session.round_calls = nil
  session.round_new = 0
  -- How many times in a row the model repeated the SAME refused call. A weak
  -- model that cannot see why a call failed will resend it forever; the
  -- general no_progress guard tolerates 12 such rounds, but an identical
  -- refusal loop is a known dead end, so a short streak ends it quickly.
  session.refused_streak = 0
  session.refused_identity = nil
  -- "Run, and the rest of this turn": the blanket approval the reader gave
  -- for the calls left in *this* round. It dies with the round — the next
  -- answer from the model asks again, the way a per-round promise should.
  session.round_allow = nil
  -- The steps this session has completed, distinct and newest last, with the
  -- identities already listed: the work log that rides in the system message,
  -- so the model always knows what it already did — even after a trim.
  session.completed = {}
  session.completed_seen = {}
  -- The facts the system message was built from (machine, switches, files
  -- attached), kept so the message can be rebuilt with the work log on top.
  session.system_facts = ""
  -- Bumped whenever the work log grows; the system message is rebuilt only
  -- when this moves, and once at the start.
  session.log_version = 0
  session.log_built = -1
  -- A hook the UI can set to be told about every line and status change, so a
  -- live window can follow the run without polling. Optional and pcall'd: a
  -- broken watcher must never be able to break the run it watches.
  session.on_update = nil
  session.state = "idle"
  session.round = 0
  session.cancelled = false
  session.started_at = os.time()
  session.health = nil
  session.policy_data = nil
  session.request_cancel = nil
  session.request_pending = false
  session.startup_pending = false
  session._work_generation = 0
  session.tick = 0
  session.status_text = ""
  session.answer = ""
  session.final_notice_sent = false
  session.final_disobedience = 0
  session.llm_retries = 0
  session.awaiting_wake = false
  -- The provider settings this session's AI requests go to: nil means the
  -- reader's own provider, and a table means this session has fallen back to
  -- the backup one (Loop:_fall_back). Only this session is affected.
  session.ai_values = nil
  session.fell_back = false
  -- Cline-style accounting: tokens and estimated cost across turns, so the
  -- reader sees what a session spent. Counters stay at zero when a provider
  -- does not report usage, rather than guessing.
  session.usage = { prompt = 0, completion = 0, cost = 0, turns = 0 }
  return session
end

function Loop:_current_work(generation)
  return not self.cancelled and not self._chat_detached and not self.awaiting_wake
    and self._work_generation == generation
end

-- Retire callbacks before cancelling transports: a transport may call back
-- synchronously from its cancel function. A later retry gets its own work.
function Loop:_invalidate_work()
  Titles.cancel(self)
  self._startup_resume = self.startup_pending or self._startup_resume
  self._work_generation = self._work_generation + 1
  if self.checking_machine then self.checking_machine, self.machine_needs_refresh = nil, true end
  self.tick = self.tick + 1
  local request, tool, preflight = self.request_cancel, self.tool_cancel, self.preflight_cancel
  self.request_cancel, self.tool_cancel, self.preflight_cancel = nil, nil, nil
  self.request_pending, self.preflight_pending, self.startup_pending = false, false, false
  self._llm_request, self._tool_request, self._preflight_request, self._poll_request = nil, nil, nil, nil
  if request then pcall(request) end
  if tool then pcall(tool) end
  if preflight then pcall(preflight) end
end

-- Agent work is invalidated by Stop or a new turn. Transport cleanup still
-- uses the raw scheduler so an old HTTP request can release its resources.
function Loop:_schedule_work(delay, callback)
  local generation = self._work_generation
  return self.schedule(delay, function()
    if self:_current_work(generation) then callback() end
  end)
end

--- A line in the transcript. `kind` drives how the viewer shows it.
--- The transcript is bounded so a long conversation cannot grow without end:
--- past Loop.TRANSCRIPT_LIMIT lines the oldest are dropped and a single note
--- records that. Each entry is also truncated to TRANSCRIPT_ENTRY_LIMIT so one
--- huge reasoning dump cannot OOM the reader. The model's own view is bounded
--- separately by max_context_bytes (messages are never truncated here).
function Loop:note(kind, text, meta)
  text = tostring(text or "")
  -- Never retain provider-internal tables in the transcript: some callers pass
  -- decoded JSON with full payloads. Keep small string metas only.
  if type(meta) == "table" and #tostring(Http.encode(meta) or "") > 2000 then
    meta = nil
  end
  if #text > Loop.TRANSCRIPT_ENTRY_LIMIT then
    text = text:sub(1, Loop.TRANSCRIPT_ENTRY_LIMIT)
      .. "\n[... transcript line cut at " .. Loop.TRANSCRIPT_ENTRY_LIMIT
      .. " characters to keep long sessions small ...]"
  end
  self.transcript[#self.transcript + 1] = { kind = kind, text = text, meta = meta }
  if #self.transcript > Loop.TRANSCRIPT_LIMIT then
    local dropped = #self.transcript - Loop.TRANSCRIPT_LIMIT
    self.transcript_dropped = (self.transcript_dropped or 0) + dropped
    -- Drop the oldest `dropped` lines (the run right after the marker at
    -- position 1), then truncate any tail that is still past the cap. The old
    -- in-place shift only cleared the sentinel at LIMIT+1, so a transcript that
    -- arrived over the limit by more than one line (a restored or bulk-filled
    -- one) kept stale duplicate tail entries and stayed above the cap — the
    -- very unbounded growth the cap exists to stop. For the normal one-line
    -- overflow this is a single removal, the same cost as the shift it replaces.
    for _ = 1, dropped do table.remove(self.transcript, 2) end
    for index = #self.transcript, Loop.TRANSCRIPT_LIMIT + 1, -1 do
      self.transcript[index] = nil
    end
    self.transcript[1] = {
      kind = "note",
      text = "Older lines of this session were dropped to keep it small ("
        .. tostring(self.transcript_dropped) .. " lines so far).",
    }
  end
  self.transcript_version = (self.transcript_version or 0) + 1
  Log.dbg("transcript", kind, Util.one_line(text, 120))
  self:_emit_update()
end

--- Tell whoever is watching (the live activity window) that something changed.
--- Cheap, pcall'd, and never part of the run: a watcher that fails must not
--- take the session it is watching down with it.
function Loop:_emit_update()
  if self.on_update then pcall(self.on_update, self) end
end

function Loop:transcript_text()
  -- Newest-first scan, then reverse: keeps the tail (what the reader wants)
  -- without the O(n^2) table.remove(1) shifting of the old forward scan.
  --
  -- The shape is a chat page: the reader's turns and KOShell's answers as
  -- labelled blocks, and the work between them (commands, its own thinking,
  -- notes) indented under the turn they belong to. Plain ASCII markers only:
  -- an e-ink page renders with whatever fonts the reader carries.
  local pieces = {}
  local bytes = 0
  local limit = Loop.TRANSCRIPT_TEXT_LIMIT
  local per_line = Loop.TRANSCRIPT_LINE_LIMIT
  local cut = false
  for index = #self.transcript, 1, -1 do
    local entry = self.transcript[index]
    local text = tostring(entry.text or "")
    if #text > per_line then
      text = text:sub(1, per_line) .. "... [cut for display]"
    end
    local piece
    if entry.kind == "user" then
      piece = "\n\nYOU\n" .. text .. "\n"
    elseif entry.kind == "assistant" then
      piece = "\n\nKOSHELL\n" .. text .. "\n"
    elseif entry.kind == "thinking" then
      piece = "KOSHELL — its own thinking\n" .. text .. "\n\n"
    elseif entry.kind == "tool" then
      piece = "  > " .. text .. "\n"
    elseif entry.kind == "error" then
      piece = "  ! " .. text .. "\n\n"
    else
      piece = "  " .. text .. "\n"
    end
    if bytes + #piece > limit then
      cut = true
      break
    end
    pieces[#pieces + 1] = piece
    bytes = bytes + #piece
  end
  local lines = {}
  if cut then
    lines[#lines + 1] = "[... showing the newest part; older lines cut for display ...]"
  end
  for index = #pieces, 1, -1 do lines[#lines + 1] = pieces[index] end
  return table.concat(lines, "\n")
end

--- ------------------------------------------------------------------ status

--- The live status line. The tick counter invalidates older ticks, so a status
--- that has moved on is never overwritten by a stale one.
---
--- `phase` names what this line *is* (koshell/ui/phase.lua): it decides the glyph
--- in front of it and whether it is one of the lines that spins while it waits.
--- It defaults to the session's state, so a caller that has nothing more precise
--- to say still gets the right picture.
function Loop:status(text, kind, phase)
  phase = phase or self.state
  self.status_phase = tostring(phase or "")
  self.status_plain = tostring(text or "")
  self.status_text = Phase.line(phase, text)
  self.status_kind = kind or "busy"
  if self.dialogs and self.dialogs.status then
    self.dialogs.status(self, self.status_text, kind)
  end
  self:_emit_update()
end

--- Tick the status line while something is in flight. The glyph spins (when the
--- reader's fonts have a spinner) because a line that only changes every few
--- seconds is indistinguishable from a frozen one — and on an e-ink screen a
--- spinning glyph costs one small repaint every five seconds, which is the
--- compromise this makes: alive, without flickering the page.
function Loop:start_ticking(base_text, phase)
  phase = phase or self.status_phase or self.state
  self.tick = self.tick + 1
  local my_tick = self.tick
  local started = os.time()
  local beat_number = 0
  local function beat()
    if self.cancelled or self._chat_detached or self.awaiting_wake or self.tick ~= my_tick then return end
    if self.state ~= "thinking" and self.state ~= "poll" and self.state ~= "connecting" then return end
    beat_number = beat_number + 1
    -- Refreshed every fifth second rather than every second: an e-ink screen
    -- repaints whenever the widget changes, and a once-a-second counter would
    -- flicker the whole page for a number nobody is reading that closely.
    if beat_number % 5 == 1 then
      self:status(Phase.ticking(phase, base_text, Util.format_seconds(os.time() - started),
        math.floor(beat_number / 5)), nil, phase)
    end
    self:_schedule_work(1.0, beat)
  end
  self:_schedule_work(1.0, beat)
end

--- -------------------------------------------------------------- the session

--- Start a session with one request from the reader.
function Loop:start(text, options)
  options = options or {}
  if self._chat_detached then return false end
  text = Util.trim(tostring(text or ""))
  if text == "" then return false end
  self:_invalidate_work()
  self:_stop_owned_jobs()
  self.prompt = text
  if not self.title then self.title = require("koshell.core.chat_titles").suggest(text); self.title_source = "automatic" end
  if options.record_user ~= false then self:note("user", text) end
  -- Keep a resumable question during Wi-Fi and machine discovery. This
  -- placeholder is replaced before any AI request is sent.
  self.messages = { { role = "system", content = "" },
    { role = "user", content = text, ko_original = true, images = self.pending_images or self._startup_images } }
  self.startup_pending, self._startup_resume = true, nil
  self.round = 0
  self.cancelled = false
  self.interrupted, self.error, self.awaiting_wake = nil, nil, false
  self.queue, self.job = {}, nil
  self.final_notice_sent, self.final_disobedience = false, 0
  self:_use_chosen_provider()
  self.steering = {}
  self.call_counts = {}
  self.no_progress = 0
  self.refused_streak = 0
  self.refused_identity = nil
  self._tool_argument_recovery = nil
  self._command_repair_attempts = 0
  self.round_calls = nil
  self.round_new = 0
  self.completed = {}
  self.completed_seen = {}
  self.state = "preflight"
  local generation = self._work_generation
  local began = false
  local function begin()
    if began or not self:_current_work(generation) then return end
    began = true
    self.tick = self.tick + 1
    self.state = "preflight"
    self:status("getting ready to respond", nil, "preflight")
    local ok, err = pcall(self._load_machine, self, text)
    if not ok and self:_current_work(generation) then
      Log.err("session startup failed:", tostring(err))
      self:_fail("Could not start the response. Please try again.")
    end
  end
  self:_checkpoint()
  if options.wait_for_network then
    self.state = "connecting"
    self:status("connecting to Wi-Fi", nil, "connecting")
    self:start_ticking("connecting to Wi-Fi", "connecting")
    self:_schedule_work(Loop.NETWORK_WAIT_SECONDS, begin)
    self:when_online(begin)
  else
    begin()
  end
  return true
end

--- Add something from the book (the passage, the title) as context, so the model
--- knows what the reader is looking at.
function Loop:add_context(context_text)
  if not Util.is_empty(context_text) then
    self.context = context_text
  end
end

--- --------------------------------------------------------------- preflight

-- Refresh the selected machine at startup or before the next round after changing it.
function Loop:_load_machine(text, ready)
  local generation, target = self._work_generation, Settings.run_target(self.values)
  ready = ready or function() self:_begin(text) end
  self.machine_needs_refresh = false
  self.health, self.policy_data, self.bridge_error = nil, nil, nil
  self.bridge_down = target == "chat" or (target ~= "device" and Util.is_empty(self.values.bridge_url))
  if target == "device" or self.bridge_down then return ready() end
  local function changed()
    if self.machine_needs_refresh then
      self:_load_machine(text, ready)
      return true
    end
  end
  local health_done = false
  self.client.health(self.values, function(ok, health, err)
    if health_done or not self:_current_work(generation) then return end
    health_done = true
    if changed() then return end
    if not ok then
      -- The bridge is the way to the *other* machine. When it cannot be
      -- reached, the reader is not left with nothing at all: the AI can still
      -- work on this e-reader itself (device commands), and it can still talk
      -- and answer. So the session carries on with the bridge switched off,
      -- says so in the transcript, and tells the model what it can and cannot
      -- do. Failing the whole session here was what made an unreachable
      -- bridge look like a broken plugin.
      self.bridge_down = true
      self.bridge_error = tostring(err)
      self:note("note", "The computer bridge could not be reached (" .. Util.one_line(tostring(err), 120) .. ").")
      ready()
      return
    end
    self.health = health
    local policy_done = false
    self.client.policy(self.values, function(policy_ok, policy_data, policy_err)
      if policy_done or not self:_current_work(generation) then return end
      policy_done = true
      if changed() then return end
      if policy_ok then
        self.policy_data = policy_data
      else
        self:note("note", "The bridge would not describe its rules (" .. tostring(policy_err)
          .. "), so some of what the AI knows about this machine is missing.")
      end
      ready()
    end, self.schedule)
  end, self.schedule)
end

--- The machine is described: resolve @file mentions, build the conversation,
--- start thinking. Mentions are read from the bridge first, so "@main.lua" pins
--- the real file rather than the model's guess of it — Cline-style context, but
--- e-ink typed. Bounded: max 8 mentions, 8k per file, 24k total — the system
--- message is never trimmed, so uncapped @-attaches would be re-sent (and
--- re-encoded) on every turn of a long chat.
Loop.MENTION_MAX_FILES = 8
Loop.MENTION_MAX_CHARS_PER_FILE = 8000
Loop.MENTION_MAX_CHARS_TOTAL = 24000
function Loop:_begin(text)
  local facts = {}
  if Settings.run_target(self.values) == "chat" then
    facts[#facts + 1] = "Chat and web only. Use reader-side web tools when enabled."
  elseif Settings.run_target(self.values) == "device" then
    facts[#facts + 1] = "Work on this e-reader itself. Use run_shell for local commands and files. The computer behind the bridge is not selected."
  elseif self.health then
    facts[#facts + 1] = "You are on " .. tostring(self.health.host or "a machine")
      .. " as " .. tostring(self.health.user or "?")
      .. ", in " .. tostring(self.health.cwd or "?")
      .. " (" .. tostring(self.health.platform or "?") .. ")."
  else
    -- The bridge never answered: the only machine this session can work on is
    -- the reader itself, and the model is told that plainly. But run_shell is
    -- only offered on this reader when commands are allowed here AND the
    -- reader's "commands run on" choice is not "bridge" — the same rule
    -- Tools.for_api uses to build the tool list. Promise a tool the model was
    -- NOT given and it calls it anyway, with empty arguments (it has no schema
    -- for it), gets refused for "no command", and repeats that call until the
    -- no-progress guard stops the run. Say exactly what it can and cannot do.
    local device_commands_ok = self.values.allow_device_commands
      and Settings.run_target(self.values) ~= "bridge"
    if device_commands_ok then
      facts[#facts + 1] = "The machine behind the bridge cannot be reached right now ("
        .. Util.one_line(tostring(self.bridge_error or "no answer"), 200)
        .. "), so you cannot work on it: no files, no commands and no web tools "
        .. "there. You can still run commands on this e-reader itself with "
        .. "run_shell target=\"device\", and you can still answer the reader."
    else
      facts[#facts + 1] = "The machine behind the bridge cannot be reached right now ("
        .. Util.one_line(tostring(self.bridge_error or "no answer"), 200)
        .. "), and you have no way to run a command this session: commands on "
        .. "this e-reader are switched off, and you are not being given a "
        .. "run_shell tool at all. Do not call run_shell — it will be refused. "
        .. "Answer the reader in words, and if they want a command run, tell "
        .. "them to bring the bridge back or set commands to run on this "
        .. "e-reader (Safety settings)."
    end
  end
  if self.policy_data and self.policy_data.description
      and self.policy_data.description ~= "" then
    facts[#facts + 1] = "The reader calls it: " .. tostring(self.policy_data.description) .. "."
  end
  if self.context then
    facts[#facts + 1] = tostring(self.context):sub(1, 8000)
  end
  if Settings.run_target(self.values) == "chat" then
    self:note("note", "Chat & web")
  elseif self.values.plan_mode then
    facts[#facts + 1] = "Mode: PLAN. Investigate and write up the plan as your "
      .. "answer; do not run anything that changes the machine."
  else
    facts[#facts + 1] = "Mode: ACT. You may change things (with the reader's "
      .. "approval for each step)."
  end
  if Settings.run_target(self.values) == "device" then
    self:note("note", "Working on this e-reader")
  elseif self.health then
    self:note("note", "Working on " .. tostring(self.health.host or "the machine")
      .. " as " .. tostring(self.health.user or "?"))
  elseif Settings.run_target(self.values) ~= "chat" then
    self:note("note", "The computer bridge is unavailable.")
  end

  local _, mentioned = Util.mentions(text)
  if Settings.run_target(self.values) == "device" and #mentioned > 0 then
    -- Leave paths in the prompt for the local shell. Attaching through the
    -- bridge here used to give the model the Pi's copy of the same filename.
    self:note("note", "Read the mentioned local files with run_shell: " .. table.concat(mentioned, ", "))
    mentioned = {}
  end
  if Settings.run_target(self.values) == "chat" and #mentioned > 0 then
    self:note("note", "Chat & web has no file access. Mentioned paths were left as text.")
    mentioned = {}
  end
  if self.bridge_down and #mentioned > 0 then
    -- @-mentions are read from the machine behind the bridge, and there is no
    -- machine behind the bridge right now. Say so instead of asking for files
    -- that cannot be read.
    self:note("note", "the mentioned file(s) live on the machine behind the bridge, "
      .. "which cannot be reached, so they were not attached: "
      .. table.concat(mentioned, ", "))
    mentioned = {}
  end
  if #mentioned == 0 then
    return self:_begin_with_context(text, facts, {})
  end
  if #mentioned > Loop.MENTION_MAX_FILES then
    self:note("note", "only the first " .. Loop.MENTION_MAX_FILES .. " mentioned files "
      .. "were attached (" .. #mentioned .. " mentioned)")
    local trimmed = {}
    for i = 1, Loop.MENTION_MAX_FILES do trimmed[#trimmed + 1] = mentioned[i] end
    mentioned = trimmed
  end
  self:status("reading " .. tostring(#mentioned) .. " mentioned file(s)...", nil, "read")
  local session = self
  local generation = self._work_generation
  local pending, contents = #mentioned, {}
  local attached_total = 0
  for _, path in ipairs(mentioned) do
    local read_done = false
    self.client.files_read(self.values, { path = path, limit = 400 },
      function(ok, data, err)
        if read_done or not session:_current_work(generation) then return end
        read_done = true
        if ok and data and data.content then
          local content = tostring(data.content)
          if #content > Loop.MENTION_MAX_CHARS_PER_FILE then
            content = content:sub(1, Loop.MENTION_MAX_CHARS_PER_FILE)
              .. "\n[... cut at " .. Loop.MENTION_MAX_CHARS_PER_FILE .. " chars ...]"
          end
          if attached_total + #content > Loop.MENTION_MAX_CHARS_TOTAL then
            local room = Loop.MENTION_MAX_CHARS_TOTAL - attached_total
            if room > 0 then
              contents[#contents + 1] = "--- @" .. path .. " ---\n"
                .. content:sub(1, room) .. "\n[... total @-attached cap reached ...]"
              attached_total = Loop.MENTION_MAX_CHARS_TOTAL
            end
            session:note("note", "Attached @" .. path .. " (partly: total cap "
              .. Loop.MENTION_MAX_CHARS_TOTAL .. " chars)")
          else
            attached_total = attached_total + #content
            contents[#contents + 1] = "--- @" .. path .. " ---\n" .. content
            session:note("note", "Attached @" .. path .. " ("
              .. tostring(#content) .. " chars)")
          end
        else
          contents[#contents + 1] = "--- @" .. path .. " (could not be read: "
            .. tostring(err) .. ") ---"
          session:note("note", "Could not attach @" .. path .. ": " .. tostring(err))
        end
        pending = pending - 1
        if pending <= 0 then
          session:_begin_with_context(text, facts, contents)
        end
      end, self.schedule)
  end
end

--- The context (and any @file contents) is ready: start the conversation.
function Loop:_begin_with_context(text, facts, attached)
  if attached and #attached > 0 then
    facts[#facts + 1] = "Files the reader mentioned:\n" .. table.concat(attached, "\n\n")
  end
  -- The reader's original request. It rides in the conversation tagged
  -- (ko_original), so a trim keeps it word for word — pinned behind its note
  -- — instead of shrinking it to the one-line copy; `self.prompt` is the same
  -- text kept beside the conversation, for menus, snapshots and the note's
  -- fallback.
  self.prompt = text
  self.system_facts = table.concat(facts, " ")
  self.messages = {
    { role = "system",
      content = Prompt.system(self.values, self.health, self.policy_data,
        self.system_facts) },
    { role = "user", content = text, ko_original = true },
  }
  self.messages[2].images = self.pending_images or self._startup_images
  self._startup_images = nil
  self.pending_images = nil
  self.startup_pending, self._startup_resume = false, nil
  self.snapshot_at = nil
  self.state = "thinking"
  self:_think()
end

--- The work log as one text block for the system message: newest last,
--- byte-capped, with a note when older lines were dropped. Empty when nothing
--- has run yet.
function Loop:work_log_text()
  if not self.completed or #self.completed == 0 then return "" end
  local lines = {}
  local bytes = 0
  for index = #self.completed, 1, -1 do
    local line = tostring(self.completed[index])
    if #line > Loop.LOG_STEP_CHARS then
      line = line:sub(1, Loop.LOG_STEP_CHARS) .. "..."
    end
    if bytes + #line > Loop.LOG_BYTES then
      lines[#lines + 1] = "(older steps not listed: the log keeps its newest "
        .. Loop.LOG_BYTES .. " bytes)"
      break
    end
    lines[#lines + 1] = "- " .. line
    bytes = bytes + #line
  end
  local ordered = {}
  for index = #lines, 1, -1 do ordered[#ordered + 1] = lines[index] end
  return table.concat(ordered, "\n")
end

--- Rebuild the system message whenever the work log has grown, so every
--- request carries it — even after the conversation itself was trimmed. This
--- is the memory the model keeps across trims, sleeps and restarts: without
--- it, a trimmed model honestly believes it has run nothing, and starts the
--- same work again. Cheap by design: it runs once per completed step, and
--- Prompt.system is a few kilobytes of string building.
function Loop:_refresh_system_message()
  if self.log_version == self.log_built then return end
  self.log_built = self.log_version
  if not self.messages or type(self.messages[1]) ~= "table" then return end
  if self.messages[1].role ~= "system" then return end
  self.messages[1].content = Prompt.system(self.values, self.health,
    self.policy_data, self.system_facts, self:work_log_text())
end

--- ---------------------------------------------------------------- thinking

function Loop:_tools_for_round()
  if self._tool_argument_recovery == "answer" then return nil end
  local cap = tonumber(self.values.max_rounds) or 12
  if self.values.long_run then
    cap = math.max(cap, tonumber(self.values.long_max_rounds) or 200)
  end
  if self.round >= cap and not self._tool_argument_recovery then
    return nil -- out of rounds: ask for an answer without tools
  end
  -- A configured bridge can answer Automatic search; reader-side web lookups
  -- remain available when commands are local or the bridge cannot be reached.
  -- The AI values, not the reader's: after a fallback the backup provider
  -- decides what may be offered (a chat-only backup gets no tools).
  return self.tools.for_api(self:_ai_values(),
    self.policy_data and self.policy_data.search or nil,
    { bridge_down = self.bridge_down })
end

--- The original reader request as one compact line, for the trim note.
--- `self.prompt` is set when the conversation begins; tests and older sessions
--- may never set it, so fall back to the first user message before any synthetic
--- note. Returns nil when there is no request worth repeating.
function Loop:_trim_note_request()
  local prompt = self.prompt
  if Util.is_empty(prompt) then
    local second = self.messages[2]
    if type(second) == "table" and second.role == "user" then
      prompt = second.content
    end
  end
  if Util.is_empty(prompt) then return nil end
  return Util.one_line(tostring(prompt), Loop.PROMPT_MEMORY_CHARS)
end

--- The reader's original request message, to be kept through a trim: found by
--- its tag (set when the conversation began), by matching the prompt the
--- session started with, or — in a conversation nobody has trimmed yet — by
--- being the first message after the system one. Nil when there is nothing
--- worth keeping, or when the request is too big to be worth its bytes: a
--- request that size falls back to the one-line note, so it cannot pin the
--- conversation over its budget forever.
function Loop:_original_request_message()
  for i = 2, #self.messages do
    local message = self.messages[i]
    if type(message) == "table" and message.ko_original then
      return Loop._keepable_request(message) and message or nil
    end
  end
  local prompt = self.prompt
  if not Util.is_empty(prompt) then
    for i = 2, #self.messages do
      local message = self.messages[i]
      if type(message) == "table" and message.role == "user"
          and message.content == prompt then
        return Loop._keepable_request(message) and message or nil
      end
    end
    return nil
  end
  local second = self.messages[2]
  if type(second) == "table" and second.role == "user"
      and Loop._keepable_request(second) then
    return second
  end
  return nil
end

--- Is this message small enough to be kept through a trim as the request
--- itself? (Loop.ORIGINAL_REQUEST_CHARS has the reasoning.)
function Loop._keepable_request(message)
  return type(message) == "table"
    and type(message.content) == "string"
    and #message.content > 0
    and #message.content <= Loop.ORIGINAL_REQUEST_CHARS
end

--- The note left inside a trimmed conversation. It says what happened, and
--- keeps the goal alive one of two ways: when the original request message
--- itself survived (`original_kept`), by pointing at it — the model reads the
--- real thing, not a summary — otherwise by carrying the one-line copy, as
--- before. Both point the model at the work log, which carries every
--- completed step *with an excerpt of what it returned*. A dropped turn is
--- not a memory the model has: claiming it "already saw" the dropped history
--- is what made it act confidently from nothing and loop. But the log's
--- excerpt may be shorter than the full answer was, so re-running a logged
--- step is allowed when the summary is not enough — what is forbidden is
--- re-running steps whose answers are still in view.
function Loop:_trim_note(reason, request_line, original_kept)
  local request = ""
  if original_kept then
    request = [[The reader's original request follows this note, word for word. ]]
  elseif request_line then
    request = [[The reader's original request was: "]] .. request_line .. [[" ]]
  end
  return reason .. " " .. request
    .. "Your work log (in your instructions) lists every step this session has "
    .. "completed, with an excerpt of what each one returned: work from it, the "
    .. "recent messages, and the current state on the machine. If a logged "
    .. "step's excerpt is not enough for what you need, it is fine to run that "
    .. "step again — but never re-run a step whose full answer you can still "
    .. "see in the conversation."
end

--- True when messages[i] is a safe round boundary to cut before: the message
--- is not a tool answer (which needs the assistant turn that asked for it),
--- and it is not an assistant turn whose tool calls would be split from
--- their answers. Stored assistant turns use the OpenAI {id, type, function}
--- shape, so "has tool calls" means either the slim `tool_calls` list or the
--- stored shape's function entries.
function Loop._round_end(messages, i)
  local message = messages[i]
  if type(message) ~= "table" then return true end
  if message.role == "tool" then return false end
  if message.role == "assistant" and Loop._assistant_calls(message) > 0 then
    local needed = Loop._assistant_calls(message)
    local found = 0
    for j = i + 1, #messages do
      if messages[j].role == "tool" then found = found + 1 end
    end
    if found < needed then return false end
  end
  return true
end

--- How many tool calls a stored assistant message carries, in either the slim
--- shape ({tool_calls={...}}) or the OpenAI wire shape ({tool_calls={{id,
--- type, function={...}}}}).
function Loop._assistant_calls(message)
  local calls = message.tool_calls
  if type(calls) ~= "table" or #calls == 0 then return 0 end
  local count = 0
  for _, call in ipairs(calls) do
    if type(call) == "table" then
      local body = call["function"] or call
      if body.name ~= nil then count = count + 1 end
    end
  end
  return count
end

--- A cheap lower bound on one message's share of the encoded request: its
--- content plus any tool-call arguments. Exact enough for the only question
--- it answers — "could this conversation possibly be over the limit?" —
--- without encoding anything.
function Loop._message_bytes(message)
  if type(message) ~= "table" then return 0 end
  local bytes = type(message.content) == "string" and #message.content or 0
  for _, img in ipairs(message.images or {}) do bytes = bytes + #tostring(img.url or "") end
  if type(message.tool_calls) == "table" then
    for _, call in ipairs(message.tool_calls) do
      local body = type(call) == "table" and (call["function"] or call) or nil
      if type(body) == "table" and type(body.arguments) == "string" then
        bytes = bytes + #body.arguments
      end
    end
  end
  return bytes
end

--- Keep the conversation small enough for a memory-limited e-reader and for
--- the provider's context window. When the encoded messages grow past the
--- limit, drop the oldest turns and leave a note saying so — but never the
--- reader's original request: it is pinned whole behind the note, so the
--- model keeps its goal word for word, not as a one-line summary. The tail
--- is cut at a whole round: the oldest kept message is never a tool result
--- whose assistant turn was dropped, so the provider never sees a tool
--- message without its tool_calls. Iterative: one pass may not be enough
--- when a single huge tool result dominates the tail, so drop whole rounds
--- until under limit or only the minimum tail remains.
--- Trim, and remember that this round's request was built from a shortened
--- conversation: `self.compacting` is how many old messages went, which the status
--- line turns into "tidying the chat to fit" for that round. It is the honest
--- version of what Codex calls compacting — the model is not looking at what was
--- dropped, so the reader is told rather than left to wonder why it forgot.
function Loop:_trim_messages()
  local before = #self.messages
  self.compacting = nil
  self:_trim_messages_now()
  if #self.messages < before then self.compacting = before - #self.messages end
end

function Loop:_trim_messages_now()
  local limit = self:context_limit()
  local cap = self:message_cap()
  local system = self.messages[1]
  -- How much recent history survives a trim. Whole rounds are kept, so what the
  -- model just did and what came back survive together; a tail too short to hold
  -- one round is what makes a model redo work it has already finished.
  local keep_tail = self.values.long_run and Loop.KEEP_TAIL_LONG_RUN or Loop.KEEP_TAIL
  -- The reader's original request, captured before anything is dropped: a trim
  -- may cost the model old turns, never the thing it was asked to do. The
  -- one-line copy in the note is what made a trimmed model "forget the prompt";
  -- the message itself is what keeps it.
  local original = self:_original_request_message()

  -- Count cap first: a hard bound that works even when the whole conversation
  -- cannot be JSON-encoded (so the byte trim below cannot run). Keep as many
  -- recent messages as the cap allows (whole rounds only), not a tiny handful.
  if #self.messages > cap then
    local max_keep = cap - 2
    -- Room for the pinned request comes out of the tail, not on top of the
    -- cap. (The request is the oldest user message, so it is never among the
    -- newest `max_keep` here — but the identity scan over the built tail
    -- below still guards the insert, so even the impossible case cannot
    -- duplicate it.)
    if original then max_keep = max_keep - 1 end
    if max_keep < keep_tail then max_keep = keep_tail end
    local kept = {}
    for i = #self.messages, 2, -1 do
      kept[#kept + 1] = self.messages[i]
      if #kept >= max_keep and Loop._round_end(self.messages, i) then break end
    end
    local tail = {}
    for i = #kept, 1, -1 do tail[#tail + 1] = kept[i] end
    local original_in_tail = false
    for _, message in ipairs(tail) do
      if message == original then original_in_tail = true; break end
    end
    -- A step whose answer is being dropped is a step the model can no longer
    -- see: its repeat count is cleared, so if the model asks for that step
    -- again it counts as the new work it genuinely is, instead of feeding the
    -- "going in circles" guard. The work log still carries what the step did.
    local kept_set = {}
    for _, message in ipairs(tail) do kept_set[message] = true end
    for _, message in ipairs(self.messages) do
      if type(message) == "table" and message.role == "tool"
          and message.ko_identity and not kept_set[message] then
        self.call_counts[message.ko_identity] = nil
      end
    end
    self.messages = { system }
    self.messages[#self.messages + 1] = {
      role = "system",
      content = self:_trim_note("Earlier turns of this conversation were dropped "
        .. "to keep it small (it had grown past " .. tostring(cap)
        .. " messages).", self:_trim_note_request(), original ~= nil),
    }
    if original and not original_in_tail then
      self.messages[#self.messages + 1] = original
    end
    for _, message in ipairs(tail) do
      self.messages[#self.messages + 1] = message
    end
    self:note("note", "the conversation was trimmed to keep it small (it had grown past "
      .. tostring(cap) .. " messages); older turns were dropped")
  end

  -- Byte cap: the primary guard for the provider's context window. Only runs
  -- when the whole conversation can be encoded; the count cap above already
  -- bounds it if encoding ever fails. Drop the oldest whole round at a time
  -- until the conversation fits (or only a minimum tail remains), keeping as
  -- much recent context as the limit allows instead of collapsing to a tiny
  -- fixed number of messages.
  --
  -- The encode itself is skipped when the conversation is nowhere near the
  -- limit: summing message bytes is O(messages) with no string building, while
  -- encoding the whole conversation every round is the one big repeated
  -- allocation a long session pays for nothing. JSON escaping at its worst
  -- doubles the text and every row adds a little structure, so when even that
  -- is under the limit, encoding would only confirm it.
  local estimate = 0
  for i = 1, #self.messages do
    estimate = estimate + Loop._message_bytes(self.messages[i])
  end
  if estimate * 2 + #self.messages * 64 < limit then return end
  local encoded = Http.encode(self.messages)
  if not encoded or #encoded <= limit then return end

  local note_present = (#self.messages >= 2 and type(self.messages[2]) == "table"
    and self.messages[2].role == "system")
  if not note_present then
    local note = {
      role = "system",
      content = self:_trim_note("Earlier turns of this conversation were dropped "
        .. "to keep it small (it had grown past " .. math.floor(limit / 1024)
        .. " KB).", self:_trim_note_request(), original ~= nil),
    }
    local old_tail = {}
    for i = 2, #self.messages do old_tail[#old_tail + 1] = self.messages[i] end
    self.messages = { system, note }
    for _, m in ipairs(old_tail) do self.messages[#self.messages + 1] = m end
  end

  -- Pin the original request right behind the note — moving it there when the
  -- rebuild left it further in — so the cuts below, which only ever take from
  -- after it, can never eat the reader's prompt.
  local pinned = false
  if original then
    local at = nil
    for i = 3, #self.messages do
      if self.messages[i] == original then at = i; break end
    end
    if at == nil then
      table.insert(self.messages, 3, original)
    elseif at ~= 3 then
      table.remove(self.messages, at)
      table.insert(self.messages, 3, original)
    end
    pinned = true
  end
  local tail_start = pinned and 4 or 3
  local min_tail = keep_tail
  local guard = 0
  while guard < 100 do
    guard = guard + 1
    encoded = Http.encode(self.messages)
    if not encoded or #encoded <= limit then break end
    if #self.messages - 2 <= min_tail then break end
    -- Find the smallest index > tail_start that is a safe round boundary,
    -- keeping at least min_tail messages after it.
    local cut = nil
    for idx = tail_start + 1, #self.messages - min_tail do
      if Loop._round_end(self.messages, idx) then
        cut = idx
        break
      end
    end
    if not cut then break end
    -- Same rule as the count trim: dropping a step's answer clears its
    -- repeat count, so re-asking it later is new work, not circling.
    for i = 3, cut - 1 do
      local dropped = self.messages[i]
      if type(dropped) == "table" and dropped.role == "tool"
          and dropped.ko_identity then
        self.call_counts[dropped.ko_identity] = nil
      end
    end
    local remaining = {}
    for i = cut, #self.messages do remaining[#remaining + 1] = self.messages[i] end
    self.messages = { self.messages[1], self.messages[2] }
    for _, m in ipairs(remaining) do self.messages[#self.messages + 1] = m end
  end

  encoded = Http.encode(self.messages)
  if encoded and #encoded > limit then
    -- Final collapse to the minimum tail.
    local kept = {}
    for i = #self.messages, tail_start, -1 do
      kept[#kept + 1] = self.messages[i]
      if #kept >= min_tail and Loop._round_end(self.messages, i) then break end
    end
    local tail = {}
    for i = #kept, 1, -1 do tail[#tail + 1] = kept[i] end
    self.messages = { self.messages[1], self.messages[2] }
    for _, m in ipairs(tail) do self.messages[#self.messages + 1] = m end
    if pinned and original then
      -- The collapse kept only the newest tail; the request goes back in front
      -- of it, where it began. It may tip the conversation over the limit
      -- again — the honest note below says so — but losing the reader's
      -- prompt is the one cut a trim is not allowed to make.
      table.insert(self.messages, 3, original)
    end
    encoded = Http.encode(self.messages)
  end

  if encoded and #encoded > limit then
    self:note("note", "the conversation is still large ("
      .. math.floor(#encoded / 1024) .. " KB); older turns were dropped")
  else
    self:note("note", "the conversation was trimmed to keep it small (it had grown past "
      .. math.floor(limit / 1024) .. " KB); older turns were dropped")
  end

  -- The work log and the call counts survive a trim, on purpose: the log
  -- rides in the system message of every request, so the model still knows
  -- what the dropped turns did — that is the whole point of it. A model that
  -- re-asks a trimmed step gets the same "you already did this" note as
  -- anywhere else, and the log tells it what came of it. Nothing here is a
  -- reason to forget any more.
end

--- Long-run: persist a readable record of the work so far every
--- CHECKPOINT_EVERY rounds, so a crash, a flat battery or a forced reboot in
--- hour two leaves the reader something to open instead of nothing. The file
--- is overwritten (fixed id) and removed when the session saves normally.
--- Checkpointing never fails the session: a full disk, a busy flash chip
--- or an unencodable transcript is at worst a missed backup, never a crash.
--- Keep a file the reader can come back to. Two things are written here, for two
--- different readers of them:
---
--- * in long-run mode, the readable record (Sessions.save with the live id): a
---   crash or a flat battery mid-run still leaves something to read;
--- * in every mode, the resumable snapshot (Sessions.save_resume): a run
---   survives the reader opening the file manager, opening another book, or
---   restarting KOReader, and "Continue the last session" has a conversation to
---   continue rather than only a transcript to look at.
---
--- Runs at round boundaries, and the snapshot is throttled on top of that: it
--- carries the whole conversation, so writing it several times a second would be
--- an e-reader paying for something nobody asked to see.
function Loop:_checkpoint()
  local ok, Sessions = pcall(require, "koshell.core.sessions")
  if not ok or type(Sessions) ~= "table" then return end
  if not self.started_label then
    self.started_label = os.date("%Y-%m-%d %H:%M:%S")
  end
  if self.values.long_run and self.round > 0
      and self.round % Loop.CHECKPOINT_EVERY == 0
      and type(Sessions.save) == "function" then
    pcall(function() Sessions.save(self, { id = Sessions.LIVE_ID }) end)
  end
  self:snapshot_to_disk(Sessions)
end

--- Write the resumable snapshot, at most every Loop.SNAPSHOT_EVERY_SECONDS —
--- and always the first time, so a restart during the first round still has
--- something to pick up. `force` is for the moments that cannot wait: the
--- reader's screen going away, the device sleeping. Returns true when it wrote.
function Loop:snapshot_to_disk(Sessions, force)
  if self._chat_detached then return false end
  if self:is_over() then return false end
  -- A parked session is written *precisely* because it was parked (interrupt
  -- sets `cancelled` as well, which is what stops its scheduled work), so that
  -- is not a reason to skip the write.
  if self.cancelled and not self.interrupted then return false end
  if not Sessions then
    local ok, required = pcall(require, "koshell.core.sessions")
    if not ok or type(required) ~= "table" then return false end
    Sessions = required
  end
  if type(Sessions.save_resume) ~= "function" then return false end
  local now = os.time()
  if not force and self.snapshot_at
      and (now - self.snapshot_at) < Loop.SNAPSHOT_EVERY_SECONDS then
    return false
  end
  self.snapshot_at = now
  local ok, written, err = pcall(function() return Sessions.save_resume(self) end)
  if not ok then
    Log.dbg("the resume snapshot could not be written:", tostring(written))
    return false
  end
  if not written then
    -- "nothing to resume yet" is the ordinary answer in the first moments of a
    -- task; anything else is worth a line in the log.
    Log.dbg("no resume snapshot:", tostring(err))
    return false
  end
  return true
end

--- The device is going to sleep (cover closed, power button, idle). The radio
--- dies with it, so a request on the wire can never complete: its callback
--- would fire into a dead socket at best. Stop the in-flight AI request,
--- park the session and let onResume pick it up. Nothing is lost that the
--- sleep had not already lost: the conversation is intact and the round has
--- not advanced (the request never answered). Commands already running on
--- the machine keep running server-side; on wake, polling picks up their
--- output from the last offsets.
function Loop:suspend_for_sleep()
  if self.cancelled or self._chat_detached or self.awaiting_wake then return end
  if self.state == "done" or self.state == "failed" or self.state == "cancelled" then
    return
  end
  self.awaiting_wake = true
  self:_invalidate_work()
  self:note("note", "the device slept; the session is paused and continues on wake")
end

--- The device woke up. Give the network a moment to settle, then re-fire the
--- paused step: a re-think of the same round (no request had completed), so
--- no tokens or turns are lost. Any bridge job keeps its place: polling
--- resumes from the recorded offsets.
function Loop:resume_from_sleep()
  if not self.awaiting_wake then return end
  self.awaiting_wake = false
  if self.cancelled then return end
  if self.state == "done" or self.state == "failed" then return end
  -- The reader's Wi-Fi may have changed while the device slept, so the next
  -- request gets a fresh connection check rather than the pre-sleep answer.
  self.connection_checked = nil
  self:note("note", "back after a sleep; continuing")
  local session = self
  self:_schedule_work(3, function()
    -- Resume the phase it was actually in: a command that was running is
    -- polled, a queued tool run is run, and only a paused think thinks. The
    -- old code always thought, which overlapped a wake-time poll and thought
    -- and raced their answers into one conversation.
    if session.job and session.job.id then
      session:_poll()
    elseif session.state == "tools" and session.queue and #session.queue > 0 then
      session:_next_tool()
    elseif (session._startup_resume or #session.messages < 2) and not Util.is_empty(session.prompt) then
      session:start(session.prompt, { wait_for_network = true, record_user = false })
    else
      session:_close_open_calls()
      session:_think()
    end
  end)
end

--- ------------------------------------------------- picking a session up again
--
-- KOReader builds its plugin instances per screen and closes them when the
-- reader moves on: opening the file manager from a book, opening another book,
-- restarting KOReader. Everything the session was — the conversation, the
-- machine facts, the round it was on, the command running on the machine — used
-- to live in memory only, so "Continue the last session" had nothing to
-- continue from and the run was simply gone.
--
-- These functions are the answer: `snapshot` describes a session as plain data,
-- `from_snapshot` builds one again from that data, `interrupt` stops a session
-- *without* ending it (the machine keeps working; the reader gets their screen
-- back), and `resume` picks it up. Nothing here touches the disk — the plugin
-- does that through koshell.core.sessions.

Loop.SNAPSHOT_EVERY_SECONDS = 20
-- The states that are over, one way or another. "cancelled" is deliberately not
-- included: it means both "the reader stopped it" and "it is parked", and
-- interrupt/resume is what tells those apart.
function Loop:is_over()
  return self.state == "done" or self.state == "failed"
end

--- Plain-data description of this session: enough for another instance to carry
--- on. Deliberately not everything — the per-round bookkeeping (which calls have
--- been seen, the stall counters) starts fresh, because a resumed session must
--- not be refused from its own first step.
function Loop:snapshot()
  return {
    version = 1,
    state = self.state,
    prompt = self.prompt,
    context = self.context,
    round = self.round,
    answer = self.answer,
    usage = self.usage,
    health = self.health,
    policy_data = self.policy_data,
    bridge_down = self.bridge_down and true or false,
    bridge_error = self.bridge_error,
    messages = self.messages,
    transcript = self.transcript,
    completed = self.completed,
    system_facts = self.system_facts,
    context_budget = self.context_budget,
    context_shrinks = self.context_shrinks,
    job = self.job,
    active_jobs = self.active_jobs,
    fell_back = self.fell_back and true or false,
    startup_pending = (self.startup_pending or self._startup_resume) and true or false,
    interrupted = self.interrupted,
    started_label = self.started_label,
    title = self.title,
    title_source = self.title_source,
    saved_id = self.saved_id,
  }
end

--- Build a session again from a snapshot. `opts` are Loop.new's (values, client,
--- tools, dialogs, schedule...), so the tests and the plugin wire it the same
--- way as a fresh one. Returns the session, or nil plus a reason.
function Loop.from_snapshot(plugin, opts, data)
  if type(data) ~= "table" then return nil, "there is nothing to pick up" end
  if type(data.messages) ~= "table" or #data.messages == 0 then
    return nil, "the snapshot has no conversation in it"
  end
  local session = Loop.new(plugin, opts)
  session.messages = data.messages
  session.transcript = type(data.transcript) == "table" and data.transcript or {}
  -- The work log travels with the snapshot: a picked-up run knows what it did
  -- and what came of it, whatever happened to the conversation it was holding.
  session.completed = type(data.completed) == "table" and data.completed or {}
  session.completed_seen = {}
  session.system_facts = tostring(data.system_facts or "")
  session.log_version = #(session.completed) > 0 and 1 or 0
  session.log_built = -1
  -- A budget the provider itself asked for survives the park: picking the run
  -- up must not re-trigger the same "too big" answer.
  session.context_budget = tonumber(data.context_budget) or nil
  session.context_shrinks = tonumber(data.context_shrinks) or nil
  session.prompt = data.prompt
  session.context = data.context
  session.health = data.health
  session.policy_data = data.policy_data
  session.bridge_down = data.bridge_down and true or false
  session.bridge_error = data.bridge_error
  session.usage = data.usage or session.usage
  session.answer = tostring(data.answer or "")
  session.round = tonumber(data.round) or 0
  session.started_label = data.started_label
  session.title, session.saved_id, session.title_source = data.title, data.saved_id, data.title_source
  session._startup_resume = data.startup_pending and true or nil
  if session._startup_resume then
    session._startup_images = data.messages[2] and data.messages[2].images
  end
  if type(data.active_jobs) == "table" then
    for _, job in pairs(data.active_jobs) do
      if type(job) == "table" and (type(job.id) == "string" or type(job.id) == "number") then
        session:_remember_job({ id = tostring(job.id), device = job.device and true or false })
      end
    end
  end
  -- Parked by construction: it was stopped (or written down mid-flight) and this
  -- instance has not resumed it, so `interrupted` is what it is, whatever the
  -- snapshot's own copy said. A chat that *ended* — answered, failed, stopped
  -- by the reader — is different: it is not waiting to carry a run on, it is
  -- waiting for a follow-up (Loop:follow_up revives it), so it comes back as
  -- the ended chat it is rather than pretending to be a parked run.
  local state = tostring(data.state or "")
  local ended = state == "done" or state == "failed" or state == "cancelled"
  session.interrupted = not ended
  session.fell_back = data.fell_back and true or false
  -- A command that was still running: its id and the output already collected,
  -- so polling carries on from exactly where it was.
  if type(data.job) == "table" and data.job.id then
    session.job = {
      id = tostring(data.job.id),
      started = tonumber(data.job.started) or os.time(),
      stdout_offset = tonumber(data.job.stdout_offset) or 0,
      stderr_offset = tonumber(data.job.stderr_offset) or 0,
      stdout = type(data.job.stdout) == "table" and data.job.stdout or {},
      stderr = type(data.job.stderr) == "table" and data.job.stderr or {},
      call = data.job.call,
      device = data.job.device and true or false,
    }
  end
  if ended then
    -- An ended chat is continuable, not parked: follow_up() is what brings it
    -- back, and nothing it left behind is allowed to fire on its own.
    session.state = state
    session.cancelled = false
  else
    session.state = "interrupted"
    session.cancelled = true   -- nothing already scheduled may fire until resume()
  end
  return session
end

--- The reader's screen is going away (another book, the file manager, a restart,
--- a sleep that will not come back). Stop cleanly: cancel the request on the
--- wire, keep the transcript readable, and leave the session in a state that can
--- be picked up. The command running on the machine is *not* killed — it belongs
--- to the machine, and resuming picks its output up.
---
--- Returns true when there was something running to interrupt.
function Loop:interrupt(reason)
  if self.cancelled or self._chat_detached or self:is_over() then return false end
  self.interrupted = true
  self.cancelled = true
  self:_invalidate_work()
  self.awaiting_wake = false
  self.state = "interrupted"
  self:note("note", tostring(reason or "the screen KOShell was on went away")
    .. "; this run is parked and can be picked up again"
    .. (self.job and (", with the command it started (" .. tostring(self.job.id)
      .. ") still running on the machine") or ""))
  return true
end

--- Pick a parked session up. `text` is what the reader wants to add; it may be
--- empty (the usual case is a resumed screen and one tap), in which case the
--- model is told to carry on rather than start again.
---
--- Returns true when it took, or false plus a reason.
function Loop:resume(text)
  if self._chat_detached then return false, "this conversation was replaced by a new chat" end
  if not self.cancelled and not self:is_over() then
    return false, "this session is already running"
  end
  if self:is_over() and not self.interrupted then
    return false, "this session is over"
  end
  self:_invalidate_work()
  self.cancelled = false
  self.awaiting_wake = false
  self.interrupted = nil
  self.error = nil
  self:_reattach_provider()
  self:note("note", "picking this run up where it stopped")

  -- A job that was running: watch *it*, not a fresh attempt at the same step.
  if self.job and self.job.id then
    local command = self.job.call and self.job.call.args
      and self.job.call.args.command or "?"
    self.state = "poll"
    if not Util.is_empty(text) then self:steer(text) end
    self:status("still watching " .. Util.shorten_command(command, 40), nil, "poll")
    self:start_ticking("still watching "
      .. Util.shorten_command(command, 24), "poll")
    self:_poll()
    return true
  end

  -- The conversation, the original request and the counts: the model gets the
  -- tail of what happened plus the reader's message (or a plain "carry on"), and
  -- this attempt gets its own rounds — a parked session that had used all of
  -- them would answer with nothing the moment it was resumed.
  self.round = 0
  self.final_notice_sent = false
  self.final_disobedience = 0
  self.no_progress = 0
  self.refused_streak = 0
  self.refused_identity = nil
  self._tool_argument_recovery = nil
  self.call_counts = {}
  self.queue = {}
  -- The work log comes with the snapshot: a picked-up run knows what it did.
  if type(self.completed) ~= "table" then self.completed = {} end
  if type(self.completed_seen) ~= "table" then self.completed_seen = {} end
  self.llm_retries = 0

  local carry = Util.trim(tostring(text or ""))
  if self._startup_resume or #self.messages < 2 then
    if carry ~= "" then
      self:note("user", carry)
      self.prompt = tostring(self.prompt or "") .. "\n\n" .. carry
    end
    return self:start(self.prompt, { wait_for_network = true, record_user = false })
  end
  if carry ~= "" then
    self:note("user", carry)
  else
    carry = "Carry on from where you stopped. Do not start again from the "
      .. "beginning or repeat the steps you already completed; use what you "
      .. "already learned."
  end
  self:_close_open_calls()
  if Loop._can_add_user_turn(self.messages) then
    self.messages[#self.messages + 1] = { role = "user", content = carry, images = self.pending_images }
    self.pending_images = nil
  end
  self.state = "thinking"
  self:status("picking the run up", nil, "resume")
  self:_think()
  return true
end

--- How a parked session's provider is handled on resume: the backup it had
--- fallen back to, if it is still set up and can answer — otherwise the reader's
--- own provider again, said out loud rather than swapped in silently.
function Loop:_reattach_provider()
  -- A resumed run may be on a different network than the one it was parked
  -- on, so the first request after it gets a fresh connection check.
  self.connection_checked = nil
  if not self.fell_back then return end
  local backup = Settings.backup_values(self.values)
  if backup and Settings.backup_ready(self.values) then
    self.ai_values = backup
    return
  end
  self.fell_back = false
  self.ai_values = nil
  self:note("note", "the backup provider this run was using is no longer set up, "
    .. "so it goes back to " .. Settings.describe(self.values))
end

function Loop:round_cap()
  local cap = tonumber(self.values.max_rounds) or 12
  if self.values.long_run then
    cap = math.max(cap, tonumber(self.values.long_max_rounds) or 200)
  end
  return cap
end

--- A short identity for "the connection this session already checked": the
--- provider, its endpoint, the model and the account id. A fallback or a
--- resumed run changes one of these, and the next round checks again.
function Loop:_connection_key(values)
  values = values or self:_ai_values()
  local provider = Settings.provider(values)
  local account = ""
  if provider.requires_account_id then
    account = tostring(values[provider.requires_account_id] or "")
  end
  return table.concat({
    tostring(values.provider or ""),
    Settings.base_url(values) or "",
    Settings.model(values) or "",
    account,
  }, "|")
end

--- Check the connection before the first AI request of a session. The check is
--- deliberately cheap (settings + a TCP connect), so it cannot spend tokens or
--- wait for a model to think. Returns true when it took over: either it
--- scheduled a retry, failed the session, or came back and re-entered _think.
function Loop:_check_connection()
  if self.preflight_pending then return true end
  local values = self:_ai_values()
  local generation, request, completed = self._work_generation, {}, false
  self._preflight_request = request
  self.preflight_pending = true
  self.state = "thinking"
  self:status("checking the connection to " .. Settings.describe(values), nil, "preflight")
  local sent, cancel = pcall(self.connection.check, values, { http = self.connection_http },
    function(ok, info, err)
      if completed or not self:_current_work(generation) or self._preflight_request ~= request then return end
      completed = true
      self.preflight_pending = false
      self.preflight_cancel = nil
      self._preflight_request = nil
      if ok then
        self.connection_checked = self:_connection_key(values)
        self:_think()
        return
      end
      local kind = type(info) == "table" and info.kind or "network"
      if kind == "config" or kind == "auth" or kind == "endpoint" then
        self:_fail("The AI connection is not set up correctly.\n\n" .. tostring(err))
        return
      end
      -- A dead network or a busy service is the same blip a chat request would
      -- report, so it gets the same retry and backup-provider treatment.
      if self:_retry_transient(err, "the connection check") then return end
      if self:_fall_back(err) then return end
      self:_fail("Could not reach the AI provider.\n\n" .. tostring(err)
        .. "\n\nWhat usually helps: check that this reader's Wi-Fi is on and "
        .. "that the provider is not briefly down. Everything this run has "
        .. "already done is kept.")
    end, self.schedule)
  if not sent then
    Log.err("connection startup failed:", tostring(cancel))
    if self:_current_work(generation) then self:_fail("Could not check the AI connection. Please try again.") end
    return true
  end
  if not completed then
    if self:_current_work(generation) and self._preflight_request == request then
      self.preflight_cancel = cancel
    elseif cancel then
      pcall(cancel)
    end
  end
  return true
end

function Loop:_think()
  if not self:can_act() or self.request_pending or self.startup_pending or self.checking_machine then return end
  if self.machine_needs_refresh then
    self.checking_machine = true
    return self:_load_machine(nil, function()
      self.checking_machine = nil
      self:_think()
    end)
  end
  -- Before spending a long request on a provider, prove the cheap parts: the
  -- settings are complete and the host answers a TCP connect. This is once per
  -- provider per session, and re-armed by a fallback, a resume or a retry.
  if self.values.preflight_connection ~= false
      and self.connection_checked ~= self:_connection_key() then
    if self:_check_connection() then return end
  end
  self:_flush_steering()
  self:_trim_messages()
  self:_checkpoint()
  self:_refresh_system_message()
  -- Judge the round that just finished before paying for another one: a round
  -- that only repeated answered steps is stopped or nudged here, not after
  -- another expensive request.
  if not self._tool_argument_recovery and self:_guard_progress() then return end
  self.state = "thinking"
  local cap = self:round_cap()
  local final_round = self.round >= cap
  local label, phase
  if final_round or self._tool_argument_recovery then
    label, phase = "writing the answer", "thinking"
  elseif self.compacting then
    -- This round's request carries a shortened conversation (Loop:_trim_messages):
    -- say so, in the reader's words, instead of a step number that quietly
    -- restarted.
    label = "tidying the chat to fit (" .. tostring(self.compacting)
      .. " old messages dropped), then step " .. (self.round + 1)
    phase = "compacting"
  else
    label, phase = "thinking (step " .. (self.round + 1) .. ")", "thinking"
  end
  self:status(label, nil, phase)
  self:start_ticking(label, phase)

  if final_round and not self._tool_argument_recovery and not self.final_notice_sent then
    self.final_notice_sent = true
    self.messages[#self.messages + 1] = {
      role = "user",
      content = "You have used all " .. tostring(cap)
        .. " rounds of tool calls. Answer now from what you already have, in plain "
        .. "text, and say what is left undone. Do not call any more tools.",
    }
  end

  local generation, request, completed = self._work_generation, {}, false
  self._llm_request, self.request_pending = request, true
  local sent, cancel_request = pcall(self.llm.chat,
    self:_ai_values(), self.messages, self:_tools_for_round(),
    function(ok, message, err)
      if completed or not self:_current_work(generation) or self._llm_request ~= request then return end
      completed = true
      self._llm_request, self.request_pending = nil, false
      self.request_cancel = nil
      if not ok then
        if self:_shrink_for_context(err) then return end
        if self:_retry_transient(err, "the AI request") then return end
        if self:_fall_back(err) then return end
        local detail = tostring(err)
        if self.fell_back then
          -- Both doors tried and both shut: say which two, so the reader knows
          -- it is the network rather than either provider in particular.
          detail = "Neither the provider this session started on nor the backup ("
            .. Settings.describe(self:_ai_values()) .. ") could be reached.\n\n" .. detail
        end
        detail = detail .. "\n\nWhat usually helps: a weak Wi-Fi moment (the "
          .. "machine behind the bridge is unaffected by this), or the service "
          .. "being briefly busy — both were retried several times before this "
          .. "message. Try again now, or in a minute; everything this run "
          .. "already did is kept."
        self:_fail("The AI request failed.\n\n" .. detail)
        return
      end
      if type(message) ~= "table" then
        self:_fail("The AI returned no readable response. Please try again.")
        return
      end
      self.llm_retries = 0
      local handled, handler_err = pcall(self._on_message, self, message)
      if not handled then
        Log.err("response handling failed:", tostring(handler_err))
        if self:_current_work(generation) then self:_fail("Could not process the response. Please try again.") end
      end
    end, self.schedule)
  if not sent then
    Log.err("AI request startup failed:", tostring(cancel_request))
    if self:_current_work(generation) then self:_fail("Could not start the AI request. Please try again.") end
    return
  end
  if not completed then
    if self:_current_work(generation) and self._llm_request == request then
      self.request_cancel = cancel_request
    elseif cancel_request then
      pcall(cancel_request)
    end
  end
end

--- The provider settings this session's AI requests use: what the reader chose,
--- unless this session has fallen back to the backup provider.
function Loop:_ai_values()
  local values = self.ai_values or self.values
  if self._tool_argument_recovery == "repair" then
    values = Util.shallow_copy(values)
    values.repair_shell_arguments = true
  end
  return values
end

--- A fresh attempt uses the reader's own provider again, and gets the whole
--- bookkeeping of a new attempt: the Wi-Fi that dropped ten minutes ago, or the
--- service that was down, may well be fine now, and a provider the reader did
--- not choose should never become the silent default. `snapshot_at` is one of
--- those: the next round writes a snapshot at once rather than waiting out the
--- throttle of the attempt before it.
function Loop:apply_settings(values)
  local target = Settings.run_target(values)
  if Settings.run_target(self.values) ~= target or Client.base_url(self.values) ~= Client.base_url(values) then
    self.remembered, self.round_allow = {}, nil
    self.health, self.policy_data, self.bridge_error = nil, nil, nil
    self.bridge_down, self.machine_needs_refresh = target ~= "device", true
    self.system_facts = self.context
    local destinations = { device = "this reader", bridge = "the computer", both = "both machines" }
    self:note("note", target == "chat" and "Chat & web selected. Shell and file tools are off."
      or "Commands now run on " .. destinations[target])
  end
  self.values = Util.shallow_copy(values)
  self.log_built = nil
  self.connection_checked = nil
end

function Loop:_use_chosen_provider()
  self.ai_values = nil
  self.fell_back = false
  self.llm_retries = 0
  self.snapshot_at = nil
  self.connection_checked = nil
end

--- True when an error looks like a blip rather than a decision: a timeout, a
--- dropped connection, a busy server. A refusal — a wrong key, a bad request, a
--- model that does not exist, a sign-in that was turned down — is a decision,
--- and asking again would get the same answer, so the words that carry those
--- ("refused", "http 401", "http 403", "http 400") are deliberately not here.
function Loop._transient_error(message)
  local text = tostring(message or ""):lower()
  local markers = {
    "timeout", "timed out", "connection", "unreachable",
    "reset", "closed", "no route", "network", "broken pipe", "could not reach",
    "http 5", "http 429", "overloaded", "rate limit", "temporarily",
    "empty", "could not start",
    "ssl", "handshake", "http 408", "eof", "try again", "service unavailable",
    -- An answer that is not JSON at all is almost always a blip rather than a
    -- decision: a proxy in the way, a service that answered with a web page
    -- or a half-finished body. It was the one failure that used to end a
    -- session on the spot, with no retry and no backup provider.
    "not json", "web page", "html", "compressed", "bad gateway",
    "gateway timeout", "502", "503", "504", "too many requests",
    "redirect",
  }
  for _, marker in ipairs(markers) do
    if text:find(marker, 1, true) then return true end
  end
  return false
end

--- True when nothing got through at all. Narrower than _transient_error on
--- purpose: a busy provider or an odd answer is worth trying again on the same
--- provider, but *changing* provider is only right when that provider cannot be
--- reached — and it is the case the backup exists for ("could not reach
--- https://integrate.api.nvidia.com/v1: connection timed out").
function Loop._network_error(message)
  local text = tostring(message or ""):lower()
  local markers = {
    "could not reach", "unreachable", "no route", "network", "offline",
    "timeout", "timed out", "connection", "reset", "closed", "broken pipe",
    -- An answer that is not JSON is the other face of "could not reach": the
    -- bytes arrived, but they came from a proxy, a captive portal or a page
    -- that is not the API. The backup provider has its own endpoint, so it
    -- is worth a try.
    "not json", "web page",
  }
  for _, marker in ipairs(markers) do
    if text:find(marker, 1, true) then return true end
  end
  return false
end

--- The byte budget this session trims to: the reader's setting, or — with
--- tidying switched off — the raised backstop (Loop.UNTRIMMED_CONTEXT_BYTES),
--- which no provider's window reaches first. Less again if the provider
--- itself has said the conversation does not fit its window (each such
--- answer halves the budget for the rest of the run): that one is not a
--- choice, and it is the only thing that still trims a no-tidying session.
function Loop:context_limit()
  local limit = tonumber(self.values.max_context_bytes) or 524288
  if self.values.no_context_compaction then
    limit = math.max(limit, Loop.UNTRIMMED_CONTEXT_BYTES)
  end
  if self.context_budget then limit = math.min(limit, self.context_budget) end
  return limit
end

--- The message-count backstop for this session: the working cap, or the
--- raised one when the reader has switched tidying off, so "no tidying" is
--- not quietly undone by message count alone. See MAX_MESSAGES for what the
--- cap is for; the raised value is bounded the same way.
function Loop:message_cap()
  if self.values.no_context_compaction then
    return Loop.MAX_MESSAGES_UNTRIMMED
  end
  return Loop.MAX_MESSAGES
end

--- True when a provider error is about the conversation being too big for its
--- context window — the one "no" that is not a decision about the task but a
--- fact about the pipe, and the one a big, rarely-trimmed conversation can hit.
function Loop._context_error(message)
  local text = tostring(message or ""):lower()
  local markers = {
    "context length", "context window", "prompt too long", "input too long",
    "too many tokens", "token limit", "maximum context", "exceeds the context",
    "maximum number of tokens", "request too large", "payload too large",
    "http 413",
  }
  for _, marker in ipairs(markers) do
    if text:find(marker, 1, true) then return true end
  end
  return false
end

--- The provider said the conversation does not fit. Shrink this session's own
--- budget, trim to it, and ask again: the reader asked for a big, rarely
--- trimmed chat, and this is the honest moment to make it fit — never a reason
--- to fail the run. Bounded, so a provider that complains about any size at
--- all still ends in an honest failure rather than a loop.
function Loop:_shrink_for_context(err)
  if not Loop._context_error(err) then return false end
  self.context_shrinks = (self.context_shrinks or 0) + 1
  local limit = self:context_limit()
  local halved = math.max(math.floor(limit / 2), Loop.MIN_CONTEXT_BYTES)
  if self.context_shrinks > Loop.MAX_CONTEXT_SHRINKS or halved >= limit then
    return false
  end
  self.context_budget = halved
  self:note("note", "the provider said this conversation is bigger than its "
    .. "context window; the session now keeps its newest "
    .. math.floor(halved / 1024) .. " KB of it and carries on")
  self:status("tidying the chat to fit the provider", nil, "compacting")
  self:_trim_messages()
  self:schedule_next_think(1)
  return true
end

--- Retry a transient failure with backoff. Every session does this — a Wi-Fi
--- sneeze in the middle of a task must not be the end of it — and long-run mode
--- does it more often and further apart, because nobody is sitting there to
--- press "try again". Returns true when a retry was scheduled (the caller then
--- does nothing more).
function Loop:_retry_transient(err, what)
  if not Loop._transient_error(err) then return false end
  self.llm_retries = (self.llm_retries or 0) + 1
  local long = self.values.long_run
  local budget = long and Loop.MAX_LLM_RETRIES or Loop.MAX_QUICK_RETRIES
  if self.llm_retries > budget then return false end
  local attempt = self.llm_retries
  local delay
  if long then
    delay = math.min(10 * attempt, 60)
  else
    delay = Loop.QUICK_RETRY_DELAYS[attempt] or 5
  end
  self.state = "thinking"
  -- A network failure is the one blip only the reader's own device can fix,
  -- so say so: a retry that is waiting for Wi-Fi must not look stuck.
  local waiting = Loop._network_error(err)
  self:note("note", what .. " hit a blip (" .. Util.one_line(err, 120)
    .. "); retry " .. attempt .. "/" .. budget
    .. " in " .. Util.format_seconds(delay)
    .. (waiting and " — and then waits for the network to come back" or ""))
  self:status("retrying in " .. Util.format_seconds(delay) .. " ("
    .. attempt .. "/" .. budget .. ")"
    .. (waiting and " once Wi-Fi is back" or ""), nil, "retry")
  self:schedule_next_think_online(delay)
  return true
end

--- The chosen provider kept failing and its retries are spent. If the reader
--- set up a backup provider, this session asks that one from now on: the same
--- conversation, the same tools, the same approvals — a different endpoint.
--- That is the difference between "the Wi-Fi is weak in this room" and "the run
--- is lost".
---
--- A backup gets a turn whenever the primary failed in a way that is worth
--- trying again (`Loop._transient_error`): a timeout, a dead/busy server (5xx,
--- 429/overload), a dropped connection, or a non-JSON answer. `_fall_back` is
--- only ever reached after `_retry_transient` has spent the primary's whole
--- retry budget on the same error, so by this point "try the other endpoint" is
--- exactly what the reader asked for with a backup provider. A refusal — a bad
--- key, a 400, a model that does not exist (deliberately not `_transient_error`)
--- is still a decision, and another provider would answer it the same way, so
--- switching silently would only hide the real problem. The switch lasts for
--- this session: a new task starts on the provider the reader chose
--- (Loop:_use_chosen_provider).
---
--- Returns true when the switch happened and another round was scheduled.
function Loop:_fall_back(err)
  if self.fell_back then return false end
  if not Loop._transient_error(err) then return false end
  local backup = Settings.backup_values(self.values)
  if not backup then return false end
  if not Settings.backup_ready(self.values) then
    -- Chosen but unusable — no key yet, or no model: say which once, rather
    -- than falling back into a second failure that explains nothing. A rescue
    -- that cannot come is worse than knowing there is none.
    self:note("note", "the backup provider is set to "
      .. Settings.describe_backup(self.values)
      .. ", which is not ready to be asked (it needs an endpoint, a model and a key), "
      .. "so there was nothing to fall back to")
    return false
  end
  self.fell_back = true
  self.ai_values = backup
  self.llm_retries = 0
  self.connection_checked = nil
  self.state = "thinking"
  local label = Settings.describe(backup)
  self:note("note", "the AI service could not be reached (" .. Util.one_line(err, 120)
    .. "), so this session asks " .. label .. " from now on")
  self:status("switching to " .. label, nil, "switched")
  self:schedule_next_think_online(1)
  return true
end

--- Come back to the AI on the UI loop after a pause. The one place that
--- schedules a "think again", so a cancelled or parked session never wakes up
--- and starts asking questions nobody is waiting for the answer to.
function Loop:schedule_next_think(delay)
  local session = self
  self:_schedule_work(delay, function()
    session:_think()
  end)
end

--- Schedule a think that also waits for the reader's network to be up — the
--- retry path's Wi-Fi recovery, and the difference between a blip riding out
--- and a run dying with "could not reach the provider". A Kindle's radio
--- re-associates in tens of seconds, far longer than any retry backoff, so
--- every retry used to land inside the dead window while the reader's own
--- network manager knew perfectly well how to bring Wi-Fi back. The delayed
--- think now goes through the plugin's network gate (the same flow starting
--- a task uses), and a reconnect that never finishes cannot park the session
--- either: after Loop.NETWORK_WAIT_SECONDS it tries anyway, and a still-dead
--- network fails fast at connect — which is this very path again.
function Loop:schedule_next_think_online(delay)
  local session = self
  self:_schedule_work(delay, function()
    local generation = session._work_generation
    local fired = false
    local function go()
      if fired then return end
      fired = true
      if not session:_current_work(generation) then return end
      session:_think()
    end
    -- The liveness timer goes in first, so whichever way `go` fires — the
    -- network gate calling back, the timer expiring — the one that fires
    -- second is always the spent no-op.
    session:_schedule_work(Loop.NETWORK_WAIT_SECONDS, go)
    session:when_online(go)
  end)
end

--- Hand `fn` to the plugin's network gate when there is one: on the device
--- that is KOReader's network manager, which reconnects the remembered
--- network and calls back once it is online. Without it (tests, a desktop
--- build) — or when the gate itself misbehaves — this is just the next tick,
--- so a broken gate can never break the run.
function Loop:when_online(fn)
  local plugin = self.plugin
  local generation, fired = self._work_generation, false
  local function go()
    if fired or not self:_current_work(generation) then return end
    fired = true
    fn()
  end
  if type(plugin) == "table" and type(plugin.run_when_online) == "function" then
    local ok = pcall(plugin.run_when_online, plugin, go)
    if ok then return end
  end
  self:_schedule_work(0, go)
end

function Loop:_on_message(message)
  local final_round = self.round >= self:round_cap()
  -- Keep only small fields alive for the rest of the session. A reasoning
  -- chain of thought can be huge; Llm already caps it at extraction, and this
  -- truncate is the backstop so a giant reasoning string never survives long
  -- enough to pin RAM or be rendered (see Llm.REASONING_CAP).
  local reasoning = tostring(message.reasoning or "")
  if #reasoning > Loop.MAX_TOOL_BYTES then
    reasoning = Util.truncate(reasoning, Loop.MAX_TOOL_BYTES, "reasoning")
  end
  self.last_message = { content = message.content, reasoning = reasoning,
    tool_calls = message.tool_calls }
  self.usage.turns = (self.usage.turns or 0) + 1
  -- Usage is scalar counters only: read it, then forget the payload. The raw
  -- answer can be megabytes (provider extras, echoed reasoning); keeping any
  -- reference to it in the session is what grew RAM turn after turn on long
  -- chats, so message.raw dies here once usage is counted.
  local raw = message.raw or {}
  local usage = raw.usage or (raw.response or {}).usage or {}
  if type(usage.prompt_tokens) == "number" then
    self.usage.prompt = (self.usage.prompt or 0) + usage.prompt_tokens
  end
  if type(usage.completion_tokens) == "number" then
    self.usage.completion = (self.usage.completion or 0) + usage.completion_tokens
  end
  if type(usage.cost) == "number" then
    self.usage.cost = (self.usage.cost or 0) + usage.cost
  end
  -- NOTE: only whitelisted small extras (Gemini thought_signature) are ever
  -- echoed into the stored turn; the megabyte Responses payload is not
  -- retained, and last_message above keeps just the small fields. The
  -- whitelist is built here, from the raw answer, before message.raw dies:
  -- Gemini 3+ refuses a replayed functionCall without its thought_signature
  -- (HTTP 400 INVALID_ARGUMENT), so the signature must ride along on the
  -- stored assistant turn or every follow-up round fails.
  local whitelist
  if type(raw.tool_calls) == "table" and #raw.tool_calls > 0 then
    whitelist = {}
    for _, raw_call in ipairs(raw.tool_calls) do
      if type(raw_call) == "table" then whitelist[#whitelist + 1] = raw_call end
    end
    local extras = {}
    -- Google's OpenAI-compat surface nests the signature as
    -- extra_content.google.thought_signature (per call, and once on the
    -- message), not at the top level, so extra_content is whitelisted too:
    -- dropping it is what made Gemini 3+ answer 400 INVALID_ARGUMENT
    -- ("Function call is missing a thought_signature") on every follow-up.
    for _, key in ipairs({ "extra_content", "thought_signature", "thinking_blocks", "signature" }) do
      if raw[key] ~= nil then extras[key] = raw[key] end
    end
    if next(extras) then whitelist.message = extras end
  end
  message.raw = nil
  if not Util.is_empty(message.reasoning) then
    self:note("thinking", Util.trim(message.reasoning))
  end

  local calls = message.tool_calls or {}
  if self._tool_argument_recovery then
    local recovery = self._tool_argument_recovery
    self._tool_argument_recovery = nil
    if recovery == "answer" and (#calls > 0 or Util.is_empty(message.content)) then
      self:_fail("The provider returned an incomplete command and could not finish the answer. "
        .. "Try again or choose another model.")
      return
    end
  end
  -- A new answer is a new round: whatever "the rest of this turn" covered has
  -- been spent, so the next confirmation asks again.
  self.round_allow = nil
  -- This round's tally, judged by _guard_progress when the round's calls have
  -- all been answered: how many were asked, and how many were genuinely new.
  self.round_calls = #calls
  self.round_new = 0
  if #calls == 0 then
    self.round = self.round + 1
    -- The answer is part of the thread, not just the screen: a follow-up, a
    -- pickup or a retry shows the model its own last words — the way a chat
    -- works everywhere else. Stored slim, exactly like a wire row.
    if not Util.is_empty(message.content) then
      self.messages[#self.messages + 1] = { role = "assistant",
        content = message.content }
    end
    -- A message sent during this request still needs an answer. Preserve the
    -- answer that just arrived, then ask again with the queued reader turns.
    if self.steering and #self.steering > 0 then
      if not Util.is_empty(message.content) then self:note("assistant", Util.trim(message.content)) end
      self.round, self.final_notice_sent, self.final_disobedience = 0, false, 0
      self:schedule_next_think(0)
      return
    end
    self:_finish(message.content or "")
    return
  end

  if final_round then
    -- Out of rounds and the model still called tools. Give it a bounded
    -- number of chances to wrap up (a model finishing up may genuinely need
    -- one more look), then stop honestly rather than looping forever on a
    -- model that never listens.
    self.final_disobedience = (self.final_disobedience or 0) + 1
    if self.final_disobedience <= Loop.MAX_FINAL_DISOBEDIENCE then
      self:note("note", "the AI was asked to answer without more tools but called "
        .. "one; running it this once ("
        .. self.final_disobedience .. "/" .. Loop.MAX_FINAL_DISOBEDIENCE .. ")")
      if not Util.is_empty(message.content) then
        self:note("assistant", Util.trim(message.content))
      end
      self.messages[#self.messages + 1] = self:_assistant_turn(message, calls, whitelist)
      self.queue = calls
      self.state = "tools"
      self:_next_tool()
      return
    end
    self.round = self.round + 1
    local extra = Util.trim(message.content or "")
    if extra == "" then extra = "(the AI sent no text answer)" end
    self:note("note", "the AI kept calling tools after its rounds were used; they were "
      .. "not run, and the session finished with what it had")
    self:_finish(extra)
    return
  end

  if not Util.is_empty(message.content) then
    -- Some models narrate before acting; that narration is worth keeping.
    self:note("assistant", Util.trim(message.content))
  end

  -- Echo the model's turn, then answer each call as it is carried out.
  -- Cap the recorded assistant text too: a chatty model can narrate kilobytes
  -- per turn, and that narration also rides every later request. The
  -- transcript keeps the full (entry-capped) narration; history keeps the
  -- head so one long answer cannot pin the whole tail over the byte trim.
  local turn = self:_assistant_turn(message, calls, whitelist)
  if type(turn.content) == "string" and #turn.content > Loop.MAX_TOOL_BYTES then
    turn.content = turn.content:sub(1, Loop.MAX_TOOL_BYTES)
      .. "\n[... stored narration cut at " .. Loop.MAX_TOOL_BYTES
      .. " characters to keep long sessions small ...]"
  end
  self.messages[#self.messages + 1] = turn
  self.queue = calls
  self.state = "tools"
  self:status(Llm.describe_calls(calls), nil, "tools")
  self:_next_tool()
end

--- The assistant turn as the API expects it back, with the arguments the model
--- sent re-encoded as the JSON string the wire format calls for. Slim on
--- purpose: no reasoning text, no raw payloads, no message-level trail — the
--- stored turn is exactly {role, content?, tool_calls} plus whitelisted
--- Gemini extras. `whitelist` is an optional id->raw-call list (Gemini's
--- thought_signature must be echoed or follow-ups are refused) with an
--- optional .message table for message-level extras; callers pass small
--- values, never the whole raw answer (it can be megabytes).
function Loop:_assistant_turn(message, calls, whitelist)
  local raw_by_id = {}
  if type(whitelist) == "table" then
    for _, raw in ipairs(whitelist) do
      if type(raw) == "table" and raw.id then raw_by_id[raw.id] = raw end
    end
  end
  local tool_calls = {}
  for _, call in ipairs(calls) do
    local entry = {
      id = call.id,
      type = "function",
      ["function"] = {
        name = call.name,
        arguments = Llm.args_string(call.error and call.raw_args or call.args),
      },
    }
    local raw = raw_by_id[call.id]
    if type(raw) == "table" then
      -- extra_content is Google's real position for the thought signature
      -- (extra_content.google.thought_signature on each call); it must ride
      -- along on the stored turn or the replay is refused with a 400.
      for _, key in ipairs({ "extra_content", "thought_signature", "thinking_blocks", "signature" }) do
        if raw[key] ~= nil and type(raw[key]) ~= "table" then
          entry[key] = raw[key]
        elseif type(raw[key]) == "table" and #tostring(Http.encode(raw[key]) or "") < 8000 then
          entry[key] = raw[key]
        end
      end
    end
    tool_calls[#tool_calls + 1] = entry
  end
  local turn = { role = "assistant", tool_calls = tool_calls }
  if not Util.is_empty(message.content) then
    turn.content = message.content
  end
  -- Message-level extras (Gemini can put thought_signature here too):
  -- whitelist, never copy a whole payload. `extras` here is the small leftover
  -- table the caller kept, not the raw answer.
  if type(whitelist) == "table" and type(whitelist.message) == "table" then
    for _, key in ipairs({ "extra_content", "thought_signature", "thinking_blocks", "signature" }) do
      local value = whitelist.message[key]
      if value ~= nil and turn[key] == nil then
        if type(value) ~= "table" then
          turn[key] = value
        elseif #tostring(Http.encode(value) or "") < 8000 then
          turn[key] = value
        end
      end
    end
  end
  return turn
end

--- ------------------------------------------------------------------- tools

--- A stable identity for one tool call: every argument that changes what the
--- call does, dumped in a fixed order, so "the same step" can be recognised
--- whatever order the model's JSON happened to arrive in.
---
--- Deliberately not Policy.fingerprint: that one answers "is this the step the
--- reader said always-allow to", so it is loose on purpose (every check_job looks
--- alike to it). Here the arguments are the point — polling the same job at a new
--- offset is progress, and asking for the same read again is not. `purpose` is
--- left out because it is the model's narration, not an argument.
function Loop._call_identity(call)
  local args = call.args or {}
  local keys = {}
  for key in pairs(args) do
    if tostring(key) ~= "purpose" then keys[#keys + 1] = key end
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = { tostring(call.name) }
  for _, key in ipairs(keys) do
    parts[#parts + 1] = tostring(key) .. "=" .. Loop._dump_argument(args[key])
  end
  return table.concat(parts, " ")
end

--- One argument written out in a fixed shape: scalars as they are, a table with
--- its keys sorted (and nested tables the same way, three deep is plenty), so the
--- order a provider happened to put them in can never make one call look like two.
function Loop._dump_argument(value, depth)
  depth = depth or 0
  if type(value) ~= "table" then return type(value) .. ":" .. tostring(value) end
  if depth >= 3 then return "table" end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = { "{" }
  for _, key in ipairs(keys) do
    parts[#parts + 1] = tostring(key) .. "=" .. Loop._dump_argument(value[key], depth + 1)
  end
  parts[#parts + 1] = "}"
  return table.concat(parts, ",")
end
--- One line describing what a call was asked to do, for the work log: the
--- salient arguments, capped — so "read_file [notes/todo.txt]" tells a
--- trimmed model *which* file a log line is about.
function Loop._args_brief(call)
  local args = (type(call) == "table" and type(call.args) == "table")
    and call.args or {}
  local parts = {}
  local function take(value)
    if #parts >= 2 then return end
    value = tostring(value or "")
    if value ~= "" then parts[#parts + 1] = value end
  end
  take(args.command)
  take(args.path)
  take(args.job_id)
  take(args.query)
  take(args.url)
  take(args.pattern)
  take(args.question)
  if #parts == 0 then return "" end
  return "[" .. Util.one_line(table.concat(parts, " ; "), 90) .. "] "
end

--- Remember a completed step for the work log: distinct only, newest last,
--- bounded. A repeat is already listed, and a step that was refused or failed
--- is not something the model "already has", so neither is recorded. The line
--- carries the call's arguments and an excerpt of what it returned, because
--- "run_shell → completed, exit 0" does not tell a trimmed model what the
--- command actually *said* — which is exactly why it used to run it again.
function Loop:_record_done(call, summary, digest)
  local identity = Loop._call_identity(call)
  if self.completed_seen[identity] then return end
  self.completed_seen[identity] = true
  local line = tostring(call.name) .. " " .. Loop._args_brief(call) .. "→ "
    .. Util.one_line(summary or "", 120)
  if not Util.is_empty(digest) then
    line = line .. ": " .. Util.one_line(tostring(digest), 160)
  end
  self.completed[#self.completed + 1] = line
  while #self.completed > Loop.LOG_LIMIT do
    table.remove(self.completed, 1)
  end
  -- The system message is rebuilt with this step in it on the next request.
  self.log_version = self.log_version + 1
end

--- One sentence listing what this session has already completed, for the
--- messages that ask a circling model to change approach. Empty when nothing
--- has run yet, which is the case the recap cannot help with anyway.
function Loop:_recap_sentence()
  if #self.completed == 0 then return "" end
  return " Steps this session has already completed: "
    .. table.concat(self.completed, "; ") .. "."
end

--- Judge the round that just finished, before another AI request is paid for.
--- A round in which every call was a repeat of an answered step produced
--- nothing new: the first one gets a plain instruction (and the recap of what
--- it already has, so the advice is concrete), and a run that keeps not moving
--- is stopped honestly. Returns true when the session was just finished, so
--- the caller does not fire another request.
function Loop:_guard_progress()
  local calls = self.round_calls
  -- Cleared once judged: a think that is re-fired after a sleep (the request
  -- never answered, so the round stands) must not judge it twice.
  self.round_calls = nil
  if calls == nil or calls == 0 then return false end
  if (self.round_new or 0) > 0 then
    -- Anything genuinely new happened: whatever circling there was, this run
    -- has moved past it, so the count starts again.
    self.no_progress = 0
    -- Allowed calls reset the refusal streak in _next_tool. A new malformed
    -- call still needs its first refusal counted across request boundaries.
    return false
  end
  self.no_progress = (self.no_progress or 0) + 1
  local cap = self.values.long_run and Loop.MAX_NO_PROGRESS_ROUNDS_LONG_RUN
    or Loop.MAX_NO_PROGRESS_ROUNDS
  local recap = self:_recap_sentence()
  if self.no_progress >= cap then
    self:note("note", "this run stopped adding anything new; it was stopped "
      .. "instead of spending more rounds")
    self:_finish("I stopped this run: its last rounds kept asking for the same "
      .. "things — steps whose answers it already had (they are in the work "
      .. "log), or calls that were refused the same way — so nothing new was "
      .. "coming of it and it was going in circles." .. recap
      .. " Everything it did before that is in the transcript.")
    return true
  end
  -- Nothing more to say: the work log in the system message already records
  -- every completed step; another order would only distract.
  return false
end

--- The reader's steering notes, added as their own turns. Only ever called at a
--- point where a user turn is legal — after every tool call of the round has been
--- answered — because a user message wedged between an assistant's tool_calls
--- and their results is rejected by the API.
function Loop:_flush_steering()
  local notes = self.steering
  if not notes or #notes == 0 then return end
  self.steering = {}
  for _, text in ipairs(notes) do
    self.messages[#self.messages + 1] = { role = "user", content = text, images = self.pending_images }
    self.pending_images = nil
  end
end

--- Take the next tool call from the model's answer.
function Loop:_next_tool()
  if self.cancelled or not self:can_act() then return end
  local call = table.remove(self.queue, 1)
  if not call then
    -- The round's calls are all answered: "the rest of this turn" is over,
    -- and the next answer starts asking again.
    self.round_allow = nil
    self.round = self.round + 1
    self:_think()
    return
  end

  if call.name == "run_shell" and not call.error and (type((call.args or {}).command) ~= "string"
      or Util.is_empty((call.args or {}).command)) then
    return self:_recover_incomplete_command(call,
      "run_shell was called without a command. Supply a non-empty command string. "
        .. "Nothing ran. What was actually sent: " .. Loop._dump_argument(call.args or {}))
  end
  if call.name == "name_chat" and not call.error then
    local title = Util.one_line((call.args or {}).title or "", 80)
    if title == "" then return self:_answer_call(call, false, nil, "a short title is required") end
    if self.title_source ~= "manual" then self.title, self.title_source = title, "ai" end
    return self:_answer_call(call, true, { title = title }, nil)
  end

  -- Arguments that did not decode as JSON: show the model its own call, so it
  -- can see what went wrong instead of repeating the same broken shape. The
  -- real-world transcript behind this fix: a model sent run_shell with no
  -- command a dozen times, each time narrating "I need to include the
  -- command", because nothing ever showed it what its call actually looked
  -- like — while a trim dropped every attempt as fast as it made them.
  if call.error then
    local raw = tostring(call.raw_args or "")
    if #raw > 300 then raw = raw:sub(1, 300) .. "..." end
    self:note("tool", tostring(call.name)
      .. " -- its arguments were not valid JSON: " .. raw)
    self:_answer_call(call, false, nil,
      "the arguments for " .. tostring(call.name) .. " were not valid JSON ("
      .. tostring(call.error) .. "). What was actually sent: " .. raw
      .. "\nSend the tool call again with the arguments as one valid JSON "
      .. "object, every required parameter filled in.")
    return
  end

  -- Has the model asked for this exact step before? Counted for every call, so a
  -- repeat is visible wherever it happens; the count travels with the call so the
  -- answer can say so. A model that has lost the thread asks again for what it
  -- already did, which is what "going round in circles" looks like from here.
  local identity = Loop._call_identity(call)
  local seen = (self.call_counts[identity] or 0) + 1
  self.call_counts[identity] = seen
  call.repeat_count = seen
  if seen == 1 then
    -- A step nobody has taken before: whatever circling there was, this run has
    -- moved past it, so the strike count starts again.
    self.round_new = (self.round_new or 0) + 1
  end

  local decision = self.policy.evaluate(call, self.values, self.remembered)

  if not decision.allowed then
    self:note("tool", decision.summary .. " -- refused here: " .. decision.reason)
    -- Never refuse twice without showing the model what it actually sent. On a
    -- valid-JSON call that fails the policy (the classic: run_shell with no
    -- command), the model was only told what was missing, never what it sent —
    -- so it re-sent the identical empty call, round after round, until the
    -- no-progress guard killed the run with "kept asking for the same things".
    -- Echo the arguments back the way the bad-JSON path already does, and name
    -- the repeat count, so the model can see its own mistake and change it.
    local seen_args = nil
    pcall(function()
      local args = call.args or {}
      local dumped = Loop._dump_argument(args)
      -- An empty table dumps as "{}"; when the provider actually sent raw text
      -- (an empty string, or something that decoded to no keys), show that
      -- instead so the model sees exactly what it emitted.
      if dumped == "{}" and type(call.raw_args) == "string"
          and call.raw_args ~= "" then
        dumped = "\"" .. tostring(call.raw_args) .. "\""
      end
      seen_args = dumped
    end)
    -- Cap so a refused write_file (whose args carry the whole file body) does
    -- not echo kilobytes back into the model in the tool result.
    if seen_args and #seen_args > 400 then
      seen_args = seen_args:sub(1, 400) .. "... [cut]"
    end
    local reason = tostring(decision.reason or "")
    -- Always echo, even "{}": "you sent an empty object" is the single most
    -- useful thing this model can be told, since it believes it sent a command.
    if seen_args then
      reason = reason .. "\nWhat was actually sent: " .. seen_args
    end
    if call.repeat_count and call.repeat_count > 1 then
      reason = reason .. "\n[Note: this is the same call you tried "
        .. tostring(call.repeat_count) .. " time(s); it will keep being refused "
        .. "until you change it. Send the required field, or take a different "
        .. "step, or answer with what you have.]"
    end

    -- Fast dead-end: an identical call refused over and over will never start
    -- working on its own. Count the streak of the same refused identity and,
    -- after three, stop honestly instead of paying for rounds until the general
    -- no-progress guard (12 rounds) finally trips — the model gets two chances
    -- to correct after seeing its own call echoed on the first.
    local refuse_streak = self.refused_identity == identity
      and ((self.refused_streak or 0) + 1) or 1
    self.refused_identity = identity
    self.refused_streak = refuse_streak
    local REFUSAL_LIMIT = 3
    if refuse_streak >= REFUSAL_LIMIT then
      if call.name == "run_shell" and Util.is_empty((call.args or {}).command) then
        self:_recover_incomplete_command(call, reason)
        return
      end
      -- Stop cleanly, the way _guard_progress does: record what was refused
      -- (already noted above) and finish without firing another round.
      self.refused_streak = 0
      self.refused_identity = nil
      self._tool_argument_recovery = nil
      self:note("note", "this run stopped: the same call was refused "
        .. tostring(refuse_streak) .. " times in a row")
      self:_fail("The same tool call was refused three times. "
        .. Util.one_line(tostring(decision.reason), 200)
        .. "\nTry again or change the request.")
      return
    end
    self:_answer_call(call, false, nil, reason)
    return
  end

  -- This call was not refused: whatever streak of identical refusals there was,
  -- the model has changed its approach, so the dead-end counter starts over.
  self.refused_streak = 0
  self.refused_identity = nil
  self._tool_argument_recovery = nil

  if decision.auto_approved then
    -- Long-run: the reader pre-approved this class of step when they chose
    -- the mode; the transcript says so, so the record never looks like an
    -- approval nobody gave.
    self:note("tool", decision.summary .. " -- auto-approved (long-run mode)")
    self:_run_call(call, decision)
    return
  end

  -- The reader said "the rest of this turn": the calls left in this round run
  -- without stopping again, and the transcript says so — the record must never
  -- look like an approval nobody gave. A delete and a high-risk command are
  -- not widened by the promise; they still ask.
  if decision.needs_confirmation and self.round_allow
      and decision.category ~= "destructive" and decision.risk ~= "high" then
    self:note("tool", decision.summary
      .. " -- approved for the rest of this turn")
    self:_run_call(call, decision)
    return
  end

  if decision.needs_confirmation then
    self.state = "confirming"
    self:status("waiting for your approval: " .. decision.summary, nil, "approval")
    local session = self
    local generation, answered = self._work_generation, false
    local function once(callback)
      return function()
        if answered or not session:_current_work(generation) or not session:can_act() then return end
        answered = true
        callback()
      end
    end
    local handlers = {
      run = once(function()
        session:note("tool", decision.summary .. " -- you approved it")
        session:_run_call(call, decision)
      end),
      -- "Run, and the rest of this turn": the reader's answer to a model that
      -- asks for several commands at once. One tap, and every remaining call
      -- of this round runs without stopping again; the next answer from the
      -- model asks again. High-risk lines are never widened by it.
      rest = once(function()
        session.round_allow = true
        -- The record must never look like an approval nobody gave: this one
        -- was approved by the very tap that approved the rest of the round.
        session:note("tool", decision.summary
          .. " -- you approved it, and the rest of this turn")
        session:_run_call(call, decision)
      end),
      always = once(function()
        session.remembered[session.policy.fingerprint(call)] = true
        session.round_allow = true
        -- Cap the always-allow set: unbounded distinct commands over a long
        -- session would otherwise grow this table without limit.
        local count = 0
        for _ in pairs(session.remembered) do count = count + 1 end
        if count > 200 then
          local fresh = {}
          local kept = 0
          for key in pairs(session.remembered) do
            if kept >= 150 then break end
            fresh[key] = true
            kept = kept + 1
          end
          session.remembered = fresh
        end
        session:note("tool", decision.summary .. " -- approved for this session")
        session:_run_call(call, decision)
      end),
      skip = once(function()
        session:note("tool", decision.summary .. " -- you skipped it")
        session:_answer_call(call, false, nil,
          "the reader skipped this one instead of running it. Ask them what to do instead, "
          .. "or take another approach.")
      end),
      stop = once(function()
        session:note("note", "You stopped this session at the approval step.")
        session:cancel("stopped at your request")
      end),
    }
    if call.name == "edit_file" and self.health and self.health.edit_review then
      local base = Client.base_url(self.values)
      local finished = false
      local cancel = self.client.request(self.values, {
        method = "POST", path = "/files/preview-edit", payload = call.args, retry = true,
      }, function(ok, preview, err)
        if finished or not session:_current_work(generation) then return end
        finished, session.tool_cancel = true, nil
        if not ok or not preview or not preview.revision then
          return session:_answer_call(call, false, nil, err or "Could not preview the edit.")
        end
        call.review_revision, call.review_base = preview.revision, base
        decision.detail = tostring(preview.path) .. "\n\n" .. tostring(preview.diff or "")
        session.dialogs.approve(decision, handlers)
      end, self.schedule)
      if not finished then self.tool_cancel = cancel end
    else
      self.dialogs.approve(decision, handlers)
    end
    return
  end

  self:note("tool", decision.summary
    .. (decision.remembered and " -- already approved for this session" or ""))
  self:_run_call(call, decision)
end

-- A malformed command must never be guessed or executed. Close every pending
-- call, then ask once for an answer using only the results already received.
function Loop:_recover_incomplete_command(call, reason)
  self.messages[#self.messages + 1] = {
    role = "tool", tool_call_id = call.id, content = Loop._cap_tool_text(reason),
  }
  for index, pending in ipairs(self.queue or {}) do
    self.messages[#self.messages + 1] = {
      role = "tool", tool_call_id = pending.id,
      content = "Not executed: this tool round ended because the provider repeatedly "
        .. "sent an incomplete command. Use the completed results to answer.",
    }
  end
  self.queue = {}
  self:_close_open_calls()
  self.refused_streak, self.refused_identity = 0, nil
  self.round_calls, self.no_progress = nil, 0
  self._command_repair_attempts = (self._command_repair_attempts or 0) + 1
  local repair = self._command_repair_attempts <= 2
  self._tool_argument_recovery = repair and "repair" or "answer"
  self.messages[#self.messages + 1] = {
    role = "user",
    content = repair and ("Your run_shell call had no valid command. No command ran. "
      .. "Correct it now using the schema: {\"command\":\"the exact shell line\",\"cwd\":\"optional folder\"}. "
      .. "Do not infer success. If completed results already answer the request, answer in plain text.")
      or ("The last run_shell calls were missing the required command field. "
      .. "No further tools are available for this answer. Respond now in plain text "
      .. "using the successful tool results above. Answer the original question, "
      .. "state any remaining limits, and do not invent results or call another tool."),
  }
  self:note("note", repair and "Correcting the provider's incomplete command."
    or "The provider returned an incomplete command. Preparing an answer from the available results.")
  self:schedule_next_think(0)
end

--- Carry out an approved call. run_shell is asynchronous on the bridge, and a
--- device run_shell is a local job as well, so both go through the poll
--- lifecycle; everything else answers in one step.
function Loop:_run_call(call, decision)
  if self.cancelled or not self:can_act() then return end
  local generation, values = self._work_generation, self.values
  if Settings.run_target(values) == "chat" and not Tools.chat_tool(call.name) then
    return self:_answer_call(call, false, nil, "Chat & web is selected.")
  end
  if call.review_base and (call.review_base ~= Client.base_url(values) or not values.allow_writes) then
    return self:_answer_call(call, false, nil, "The bridge or file permissions changed. Review the edit again.")
  end
  if call.name == "run_shell" and decision.run_target
      and decision.run_target ~= Settings.resolve_run_target(self.values, (call.args or {}).target) then
    -- A destination can change while an approval is on screen. Never execute
    -- an already-approved command on a different machine without asking anew.
    self:_answer_call(call, false, nil, "The command destination changed. Send this command again for the selected machine.")
    return
  end
  if decision.risk == "high" and not Util.is_empty(decision.reason) then
    self:note("note", "Careful: " .. decision.reason)
  end

  if call.name == "ask_reader" then
    -- A question is answered here, by the reader, not on the machine: the answer
    -- is theirs and no approval stands between the two (their tap *is* the
    -- approval). Everything about this tool exists to keep that one tap short —
    -- the choices are buttons, and there is always a way to say something the
    -- model did not think of.
    self:ask_the_reader(call)
    return
  end

  if call.name == "run_shell" then
    -- A device command runs on the e-reader itself, as a job: it may take
    -- minutes (a KOReader build), so it is started, then polled and cancelled
    -- exactly like a bridge job. Everything else goes to the bridge.
    local target = Settings.resolve_run_target(self.values,
      (call.args or {}).target)
    if target == "device" then
      local short = Util.shorten_command(call.args.command, 50)
      self.state = "starting"
      self:status("starting on this reader: " .. short, nil, "device")
      local completed = false
      self.device_exec.start(values, {
        command = call.args.command,
        cwd = call.args.cwd,
        timeout = call.args.timeout_seconds,
      }, function(ok, job_id, err)
        if completed then return end
        completed = true
        if type(job_id) == "table" then job_id = job_id.job_id end
        local valid_id = (type(job_id) == "string" or type(job_id) == "number") and tostring(job_id) ~= ""
        if not self:_current_work(generation) then
          if ok and valid_id then self:_kill_job({ id = tostring(job_id), device = true }, values) end
          return
        end
        if not ok then
          self:_answer_call(call, false, nil, err)
          return
        end
        if not valid_id then
          self:_answer_call(call, false, nil, "The reader started the command but did not return a job id.")
          return
        end
        self.job = {
          id = tostring(job_id),
          call = call,
          started = os.time(),
          stdout_offset = 0,
          stderr_offset = 0,
          stdout = {},
          stderr = {},
          device = true,
          decision = decision,
        }
        self.state = "poll"
        self:_remember_job(self.job)
        self:snapshot_to_disk(nil, true)
        self:status("running on this reader: " .. short, nil, "poll")
        self:start_ticking("running on this reader: " .. short, "poll")
        self:_poll()
      end, self.schedule)
      return
    end

    self.state = "starting"
    local short = Util.shorten_command(call.args.command, 50)
    self:status("starting " .. short, nil, "starting")
    local completed = false
    self.client.exec(values, {
      command = call.args.command,
      purpose = call.args.purpose,
      cwd = call.args.cwd,
      timeout = call.args.timeout_seconds,
    }, function(ok, job, err)
      if completed then return end
      completed = true
      local job_id = type(job) == "table" and job.job_id or nil
      local valid_id = (type(job_id) == "string" or type(job_id) == "number") and tostring(job_id) ~= ""
      if not self:_current_work(generation) then
        if ok and valid_id then self:_kill_job({ id = tostring(job_id) }, values) end
        return
      end
      if not ok then
        self:_answer_call(call, false, nil, err)
        return
      end
      -- A 2xx /exec reply must carry a usable job id. If it does not (a
      -- mis-answered or partial bridge reply), answering the call here beats
      -- leaving the session stuck in the poll state forever — which is what
      -- happened when a missing job_id fell through _poll()'s `not job.id`
      -- guard with nothing ever scheduled again. The id may be a string or a
      -- number: downstream (Client.job, Client.kill, DeviceExec.is_device_job)
      -- all use tostring on it, so a numeric id is perfectly pollable and is
      -- only normalized here, never rejected.
      local usable_id = tostring(job_id or "")
      if not valid_id then
        self:_answer_call(call, false, nil,
          "the bridge started the command but did not return a job id")
        return
      end
      self.job = {
        id = usable_id,
        call = call,
        started = os.time(),
        stdout_offset = 0,
        stderr_offset = 0,
        stdout = {},
        stderr = {},
        decision = decision,
      }
      self.state = "poll"
      self:_remember_job(self.job)
      self:snapshot_to_disk(nil, true)
      self:status("running " .. short, nil, "poll")
      self:start_ticking("running " .. short, "poll")
      self:_poll()
    end, self.schedule)
    return
  end

  self.state = "running"
  self:status(decision.summary, nil, "running")
  local completed, request = false, {}
  self._tool_request = request
  if call.name == "edit_file" then call.edit_bridge = Client.base_url(values) end
  local cancel_tool = self.tools.run(values, call, function(ok, data, err)
    if completed or not self:_current_work(generation) or self._tool_request ~= request then return end
    completed = true
    self._tool_request = nil
    self.tool_cancel = nil
    self:_answer_call(call, ok, data, err)
  end, self.schedule, { bridge_down = self.bridge_down,
    bridge_search = self.policy_data and self.policy_data.search })
  if not completed then
    if self:_current_work(generation) and self._tool_request == request then
      self.tool_cancel = cancel_tool
    elseif cancel_tool then
      pcall(cancel_tool)
    end
  end
end

--- A question for the reader, answered by tapping. The model is blocked until
--- they do, so everything here is about keeping that one tap short: the choices
--- become buttons, the question is capped to what an e-ink dialog can show, and
--- the ways out (type your own, stop) are always there.
---
--- Three endings, all honest to the model:
---   * they tapped an option, or typed something → that text is the tool result;
---   * they closed the dialog without answering → "no answer", with the
---     instruction to decide and say what it assumed (better than a model that
---     waits forever for a tap that is not coming);
---   * they stopped the session → the session ends, as anything else does.
function Loop:ask_the_reader(call)
  if self.cancelled or not self:can_act() then return end
  local args = call.args or {}
  local question = Util.trim(tostring(args.question or ""))
  if question == "" then
    self:_answer_call(call, false, nil, "ask_reader was called without a question")
    return
  end
  if #question > 400 then question = question:sub(1, 400) .. "..." end
  local options = {}
  for _, option in ipairs(type(args.options) == "table" and args.options or {}) do
    local text = Util.trim(tostring(option or ""))
    if text ~= "" then
      if #text > 120 then text = text:sub(1, 120) .. "..." end
      options[#options + 1] = text
    end
  end
  local context = tostring(args.context or "")
  if #context > 200 then context = context:sub(1, 200) .. "..." end

  self:note("note", "asking you: " .. Util.one_line(question, 120))
  if #options > 0 then
    self:note("note", "the choices offered: " .. Util.one_line(
      table.concat(options, " | "), 200))
  end
  self.state = "asking"
  self:status("asking you: " .. Util.one_line(question, 60), nil, "question")

  local session = self
  local generation, answered = self._work_generation, false
  local function answer(data, text)
    if answered or not session:_current_work(generation) or not session:can_act() then return end
    answered = true
    if text then session:note("user", text) end
    session:_answer_call(call, true, data)
  end

  local ask = self.dialogs and self.dialogs.ask_choice
  if type(ask) ~= "function" then
    -- No way to ask (an injected dialogs table, a screen-less run): say so
    -- rather than blocking a session on a question nobody was shown.
    answer({ no_answer = "there is no screen to ask on in this session" })
    return
  end

  ask({
    question = question,
    options = options,
    context = context,
  }, {
    answer = function(text) answer({ answer = text }) end,
    typed = function(text) answer({ answer = text }, text) end,
    stop = function()
      if answered or not session:_current_work(generation) then return end
      answered = true
      session:cancel(_("stopped at a question"))
    end,
    closed = function(reason) answer({ no_answer = tostring(reason or "no answer") }) end,
  })
end

--- ----------------------------------------------------------------- polling

function Loop:_poll()
  if self.cancelled or not self:can_act() then return end
  local job = self.job
  if not job or not job.id then return end
  if self._poll_request then return end
  local generation, request, completed = self._work_generation, {}, false
  self._poll_request = request
  -- A snapshot that lost the call (or was written by an older build) must not
  -- nil-index: one plain line replaces the command name where it is missing.
  local call = job.call
  if not call then
    call = { id = tostring(job.id), name = "run_shell",
      args = { command = "that command" } }
  end
  local command_text = (call.args and call.args.command) or "that command"
  -- A device job keeps its output in files on this reader; a bridge job is
  -- polled over HTTP. The two answers are shaped alike, so one callback serves
  -- both from here on.
  local function on_poll(ok, data, err)
    if completed or not self:_current_work(generation) or self.job ~= job or self._poll_request ~= request then return end
    completed = true
    self._poll_request = nil
    if not ok then
      self:_answer_call(call, false, nil, err)
      return
    end
    if type(data) ~= "table" then
      self:_answer_call(call, false, nil, "The command returned no job status. Please check it again.")
      return
    end
    if data.stdout and data.stdout ~= "" then job.stdout[#job.stdout + 1] = data.stdout end
    if data.stderr and data.stderr ~= "" then job.stderr[#job.stderr + 1] = data.stderr end
    job.stdout_offset = data.stdout_next or job.stdout_offset
    job.stderr_offset = data.stderr_next or job.stderr_offset

    if data.running then
      local waited = os.time() - job.started
      local budget = tonumber(self.values.job_wait_seconds) or 120
      if self.values.long_run then
        -- Left to work: no patience limit. The command keeps its place on
        -- the machine and polling (with offsets) is cheap; a long build
        -- must not be handed back unfinished just because it is slow.
        budget = math.huge
      end
      if waited >= budget then
        -- Out of patience, not out of job: hand back what there is, with the
        -- job id, so the model can ask about it later instead of guessing.
        self:note("tool", "still running after " .. Util.format_seconds(waited)
          .. " (job " .. tostring(job.id) .. ")")
        self:_answer_call(call, true, self:_job_result(data, true), nil)
        return
      end
      local where = job.device and "on this reader: " or ""
      self:status("running " .. where .. Util.shorten_command(command_text, 40)
        .. " (" .. Util.format_seconds(waited) .. ")", nil, "poll")
      self:_schedule_work(Loop.POLL_INTERVAL, function() self:_poll() end)
      return
    end

    self:_forget_job(job)
    self:_answer_call(call, true, self:_job_result(data, false), nil)
  end

  if job.device then
    self.device_exec.poll(self.values, job.id,
      { stdout = job.stdout_offset, stderr = job.stderr_offset },
      on_poll, self.schedule)
    return
  end
  self.client.job(self.values, job.id,
    { stdout = job.stdout_offset, stderr = job.stderr_offset },
    on_poll, self.schedule)
end

--- The command's answer as the model should see it: what it printed, what it
--- complained about, how it ended, and whether anything was cut.
function Loop:_job_result(data, still_running)
  local job = self.job
  local result = {
    job_id = job.id,
    command = data.command,
    status = data.status,
    exit_code = data.exit_code,
    cwd = data.cwd,
    duration = data.duration,
    stdout = table.concat(job.stdout),
    stderr = table.concat(job.stderr),
    running = data.running and true or false,
  }
  if data.stdout_truncated or data.stderr_truncated then
    if job.device then
      result.note = "KOShell cut this device output at its cap to keep the reader's "
        .. "memory safe; ask for less with head, tail or grep, or check_job for the part "
        .. "you need"
    else
      result.note = "the bridge cut this output; ask for less with head, tail or grep, or "
        .. "read the parts you need with check_job and offsets"
    end
  end
  if data.error and data.error ~= "" then result.error = data.error end
  if still_running then
    result.note = "this command is still running. Its job id is " .. tostring(job.id)
      .. "; call check_job to look again (with stdout_since=" .. tostring(job.stdout_offset)
      .. " for only what is new) or kill_job to stop it."
    result.running = true
  end
  return result
end

--- ---------------------------------------------------------------- answers

--- Record the outcome of one call and hand it back to the model. The stored
--- tool message is capped at MAX_TOOL_BYTES: for_model already caps for the
--- model's view, but without a stored cap one huge answer pins the whole
--- conversation over the byte trim forever — every later turn re-encodes and
--- re-sends it and trimming can never catch up. The cut is marked in the
--- stored text itself so the record stays honest.
function Loop:_answer_call(call, ok, data, err)
  if self.cancelled or not self:can_act() then return end
  if ok and type(data) == "table" and (call.name == "kill_job"
      or (call.name == "check_job" and data.running == false)) then
    local id = data.job_id or (call.args or {}).job_id
    self:_forget_job({ id = id, device = data.device or Util.starts_with(tostring(id or ""), "device:") })
  end
  local content, cut
  if ok then
    if call.name == "run_shell" then self._command_repair_attempts = 0 end
    content, cut = self.tools.for_model(call.name, data, self.values)
    if call.repeat_count and call.repeat_count > 1 then
      -- Never refused, always told: the model sees that this exact step
      -- already ran and where its earlier answers are. Refusing repeats was
      -- what made a context-blind model spiral — blocked from re-running a
      -- step and unable to see it ever ran, it had nowhere to go.
      content = "[Note: you have asked for this same step "
        .. tostring(call.repeat_count) .. " time(s) in this session; every "
        .. "earlier answer is in the work log in your instructions. If they "
        .. "already told you what you needed, take the next step, or answer "
        .. "with what you have.]\n" .. tostring(content or "")
    end
    local line = self.tools.outcome_line(call.name, true, data)
    local undo
    if call.name == "edit_file" and type(data) == "table" and type(data.undo_id) == "string" then
      undo = { id = data.undo_id, path = data.path, bridge = call.edit_bridge }
    end
    self:note("tool", "done -- " .. line, undo and { undo = undo })
    local digest = ""
    pcall(function()
      if self.tools.result_digest then
        digest = tostring(self.tools.result_digest(call.name, data) or "")
      end
    end)
    self:_record_done(call, line, digest)
    if cut then
      self:note("note", "that answer was longer than the limit and was cut; the AI was "
        .. "told to ask for less next time")
    end
  else
    content = tostring(err)
    self:note("error", "refused: " .. Util.one_line(err, 160))
  end

  self.messages[#self.messages + 1] = {
    role = "tool",
    tool_call_id = call.id,
    content = Loop._cap_tool_text(content),
    -- Which step this answer belongs to (by call identity). When a trim drops
    -- this message, the step's repeat count is cleared too, so asking for the
    -- step again counts as the new work it genuinely is: the model can no
    -- longer see this answer, after all. Never sent to the provider —
    -- build_body copies only the wire fields.
    ko_identity = Loop._call_identity(call),
  }
  -- Drop the accumulated job chunks: for_model already encoded/capped the
  -- result into `content` above; keeping stdout/stderr tables around for the
  -- whole session is pure retained memory on long chats.
  self.job = nil
  self:_next_tool()
end

--- Cap one stored tool text at MAX_TOOL_BYTES, marking the cut. Used for the
--- stored history only (the model's for_model view has its own cap).
function Loop._cap_tool_text(content)
  content = tostring(content or "")
  if #content > Loop.MAX_TOOL_BYTES then
    content = content:sub(1, Loop.MAX_TOOL_BYTES)
      .. "\n[... stored answer cut at " .. Loop.MAX_TOOL_BYTES
      .. " characters to keep long sessions small ...]"
  end
  return content
end

--- ----------------------------------------------------------------- ending

function Loop:_finish(answer)
  if self._chat_detached or self.cancelled or self:is_over() then return end
  self.state = "done"
  self:_invalidate_work()
  self.queue, self.steering = {}, {}
  self.answer = answer or ""
  if Util.is_empty(self.answer) then
    self.answer = "(the AI sent no text answer)"
  end
  self:note("assistant", Util.trim(self.answer))
  self:status("done", "done", "done")
  if self.dialogs and self.dialogs.finished then
    self.dialogs.finished(self)
  end
  if self.on_finish then self.on_finish(self, nil) end
end

function Loop:_fail(message)
  if self._chat_detached or self.cancelled or self:is_over() then return end
  self.state = "failed"
  self:_invalidate_work()
  self.queue, self.steering = {}, {}
  self.error = message
  self:note("error", message)
  self:status("stopped", "error", "failed")
  Log.warn("session failed:", Util.one_line(message, 200))
  if self.dialogs and self.dialogs.failed then
    self.dialogs.failed(self, message)
  end
  if self.on_finish then self.on_finish(self, message) end
end

--- True while this session can still act. A card left standing over a window
--- that has since answered, failed or been stopped (the reader tapping "Run
--- again" a minute later, a sheet that outlived the round it belonged to) must
--- not start anything: that session has already put its work away. Before
--- this guard, a second tap on a surviving card re-ran an answered step and
--- began a whole new round behind the reader's back.
function Loop:can_act()
  if self.cancelled or self._chat_detached or self.awaiting_wake then return false end
  local state = self.state
  return state ~= "done" and state ~= "failed" and state ~= "cancelled"
end

-- The raw transport must finish even after Stop, especially when a command's
-- start response arrives after its generation was retired.
function Loop:_kill_job(job, values)
  if not job or not job.id then return end
  local transport = job.device and self.device_exec or self.client
  local ok, err = pcall(transport.kill, values or self.values, job.id,
    function(killed, data, kill_err)
      Log.dbg("kill job on stop:", tostring(killed), tostring(kill_err))
    end, self.schedule)
  if not ok then Log.warn("could not stop a command:", tostring(err)) end
end

local function job_key(job)
  return (job.device and "device/" or "bridge/") .. tostring(job.id)
end

function Loop:_remember_job(job)
  if not job or not job.id then return end
  self.active_jobs[job_key(job)] = { id = job.id, device = job.device and true or false }
end

function Loop:_forget_job(job)
  if job and job.id then self.active_jobs[job_key(job)] = nil end
end

function Loop:_stop_owned_jobs()
  if self.job and self.job.id then self:_remember_job(self.job) end
  local jobs = self.active_jobs
  self.active_jobs, self.job = {}, nil
  for _, job in pairs(jobs) do self:_kill_job(job) end
end

--- Stop the session: cancel the request in flight, stop any running command,
--- and show what there is. Whatever was already done is reported, not hidden.
function Loop:cancel(reason)
  if self.cancelled and not self.interrupted then return end
  self.cancelled = true
  self.interrupted, self.awaiting_wake = nil, false
  self.state = "cancelled"
  self:_invalidate_work()
  self.queue, self.steering, self.round_allow = {}, {}, nil
  self:_stop_owned_jobs()
  self:note("note", reason or "Stopped.")
  self:status("stopped", "error", "stopped")
  if self.dialogs and self.dialogs.finished then
    self.dialogs.finished(self)
  end
  if self.on_finish then self.on_finish(self, reason or "stopped") end
end

--- Is the conversation at a point where the reader (or a retry note) may add a
--- turn? False in the one case the API rejects: an assistant turn whose tool
--- calls have not all been answered yet.
function Loop._can_add_user_turn(messages)
  -- Walk back to the last thing the model said. If it answered in plain text,
  -- anything may follow. If it asked for tools, every one of them must have its
  -- result below it: a half-answered round is exactly the case the API refuses.
  for index = #messages, 1, -1 do
    local message = messages[index]
    if type(message) ~= "table" then return true end
    if message.role == "assistant" then
      local calls = Loop._assistant_calls(message)
      if calls == 0 then return true end
      local answered = {}
      for later = index + 1, #messages do
        local following = messages[later]
        if type(following) == "table" and following.role == "tool" and following.tool_call_id ~= nil then
          answered[following.tool_call_id] = true
        end
      end
      for _, call in ipairs(message.tool_calls) do
        if type(call) ~= "table" or call.id == nil or not answered[call.id] then return false end
      end
      return true
    end
  end
  return true
end

--- Say something to a session that is already working. The text is held until
--- the current round's tool calls have all been answered — the API rejects a user
--- turn wedged between an assistant's tool_calls and their results — and then it
--- goes in as the reader's own turn, so the model reads it before its next step
--- and can change course without throwing away what it has already done.
---
--- Returns true when it was taken, false (with a reason) when there is nothing
--- running to take it.
function Loop:steer(text)
  text = tostring(text or "")
  if Util.is_empty(text) then return false, "nothing to say" end
  if not self:can_act() then
    return false, "this session is not running"
  end
  self:note("user", text)
  self.steering = self.steering or {}
  self.steering[#self.steering + 1] = text
  -- A parked session is waiting for the wake-up call, and _think() reads the
  -- steering list when it fires, so nothing else is needed here.
  return true
end

--- Try a failed session again. "Again" has to mean again: the round count, the
--- "you have used all your rounds" notice and the refusal count are all cleared,
--- because a retry that kept them would hand the model a conversation it cannot
--- act in and finish empty-handed a moment later — which is exactly what the
--- button used to do. The transcript, the conversation, what was already learned
--- about the machine and what the session has spent are all kept.
---
--- Returns false when there is nothing to retry (the session never failed).
function Loop:retry()
  if self._chat_detached then return false end
  if self.state ~= "failed" and self.state ~= "cancelled" then return false end
  self:_invalidate_work()
  self.cancelled = false
  self.interrupted = nil
  self.error = nil
  self.queue, self.steering = {}, {}
  self.round = 0
  self.final_notice_sent = false
  self.final_disobedience = 0
  -- Trying again starts from the provider the reader chose, with a fresh set of
  -- retries: the network that failed a minute ago may be back, and "try again"
  -- should mean the whole attempt, not the corner it ended in.
  self:_use_chosen_provider()
  self.awaiting_wake = false
  self.no_progress = 0
  self.refused_streak = 0
  self.refused_identity = nil
  self._tool_argument_recovery = nil
  self._command_repair_attempts = 0
  -- A fresh attempt starts the "have I seen this step already" count again, so
  -- a retried run is not told "you already did this" for its very first step.
  self.call_counts = {}
  self:note("note", "trying again")
  if self._startup_resume or #self.messages < 2 then
    return self:start(self.prompt, { wait_for_network = true, record_user = false })
  end
  self:_close_open_calls()
  if Loop._can_add_user_turn(self.messages) then
    self.messages[#self.messages + 1] = { role = "user",
      content = "That attempt failed. Carry on from where it stopped, using what you "
        .. "have already learned, and do not restart the steps that already succeeded." }
  end
  self.state = "thinking"
  self:_think()
  return true
end

--- Is there a conversation here worth continuing? A chat that ended — the
--- answer shown, a stop, a failure, a restart — counts: continuing it is what
--- "the chat" means everywhere else, and the reader asked for exactly that.
function Loop:is_continuable()
  if self._chat_detached then return false end
  if self.messages and #self.messages >= 2 then return true end
  return #(self.transcript or {}) > 0
end

--- Answer the tool calls the last assistant turn left open — the shape a stop
--- in the middle of a round leaves behind. The API refuses a user turn while
--- calls are unanswered, and a revived chat always wants one next, so the
--- calls are answered honestly instead: their outcome was not received.
function Loop:_close_open_calls()
  local last, position
  for index = #self.messages, 1, -1 do
    local message = self.messages[index]
    if type(message) == "table" and message.role == "assistant" then
      last, position = message, index
      break
    end
  end
  if not last or type(last.tool_calls) ~= "table" then return end
  local answered = {}
  for index = position + 1, #self.messages do
    local message = self.messages[index]
    if type(message) == "table" and message.role == "tool" and message.tool_call_id ~= nil then
      answered[message.tool_call_id] = true
    end
  end
  for _, call in ipairs(last.tool_calls) do
    local id = type(call) == "table" and call.id or nil
    if id ~= nil and not answered[id] then
      answered[id] = true
      self.messages[#self.messages + 1] = {
        role = "tool", tool_call_id = id,
        content = "The previous attempt stopped before this tool returned a result. "
          .. "It may have started; check the current state before repeating the step. "
          .. "Work with what you already know.",
      }
    end
  end
end

--- Follow-up: keep the conversation (and everything the model already learned)
--- and send another message. A chat that ended — the answer shown, a stop, a
--- failure, a restart — comes back to life here instead of being thrown away:
--- the whole thread is the point. Returns true, or false plus a reason.
function Loop:follow_up(text)
  if self._chat_detached then return false, "this conversation was replaced by a new chat" end
  text = Util.trim(tostring(text or ""))
  if text == "" then return false, "there is nothing to send" end
  if not self:is_continuable() then
    return false, "there is no conversation to continue"
  end
  -- A session that is actively running must not start a second think while
  -- the first request is still in flight: two concurrent LLM requests on a
  -- long chat is what crashed KOReader. The text joins the running round as
  -- steering instead, and the run carries on with everything it knows.
  if not self:is_over() and not self.cancelled and not self.interrupted then
    return self:steer(text)
  end
  self:_invalidate_work()
  if self:is_over() or self.cancelled then
    -- Revive the ended chat: same conversation, same work log, fresh attempt.
    self.cancelled = false
    self.interrupted = nil
    self.error = nil
    self.state = "thinking"
    self:note("note", "the chat continues")
    self:_close_open_calls()
  end
  self:note("user", text)
  if self._startup_resume or #self.messages < 2 then
    return self:start(tostring(self.prompt or "") .. "\n\n" .. text,
      { wait_for_network = true, record_user = false })
  end
  -- Only legal where the API allows a new user turn: never wedged between a
  -- model's tool calls and their answers (the same rule resume and retry
  -- follow).
  if Loop._can_add_user_turn(self.messages) then
    self.messages[#self.messages + 1] = { role = "user", content = text, images = self.pending_images }
    self.pending_images = nil
  end
  self.round = 0
  self.queue = {}
  self.final_notice_sent = false
  self.final_disobedience = 0
  self.llm_retries = 0
  self:_use_chosen_provider()
  -- A new instruction starts its own count: a step taken quickly in the first
  -- half of the conversation is not a loop when this one asks for it again.
  self.steering = {}
  self.call_counts = {}
  self.no_progress = 0
  self.refused_streak = 0
  self.refused_identity = nil
  self._tool_argument_recovery = nil
  self._command_repair_attempts = 0
  self:_think()
  return true
end

return Loop
