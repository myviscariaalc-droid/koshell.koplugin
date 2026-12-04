--[[--
The activity window: what it is doing, diggable.

The status line is one sentence and the peek is three, which is right when the
reader wants to keep reading — and wrong the moment they want to *look* at what
is going on. This is that screen: one window, opened over the page, that can be
picked apart without leaving it —

    ◐ thinking · 42s
      Now: thinking (step 3)
      🧠 Its own thoughts (18)          ▸  its reasoning, in order, expandable
      ▶ Steps it took (5)               ▸  each command and tool, with its output
      ✋ It is asking you something      ▸  (when it is)
      💾 The conversation (23 messages) ▸  what the model is actually holding
      Steer it / Stop / Pick it up
      Refresh

Everything comes out of the session the reader already has — the transcript it
keeps and the messages the model was sent — so this window can never disagree
with them, and nothing new is held in memory to feed it. A KOReader menu is the
one widget that expands in place, which is exactly what "a window I can dig
into" means here.
]]

local T = require("ffi/util").template

local Util = require("koshell.core.util")
local Icons = require("koshell.ui.icons")
local Phase = require("koshell.ui.phase")

local Activity = {}

--- The one-line state: the glyph, what the state means, how long it has been
--- going, and the freshest sentence the session has.
function Activity.status_line(session, now)
  if not session then return "" end
  now = now or os.time()
  local seconds = Util.format_seconds(now - (session.started_at or now))
  if session.interrupted then
    return Phase.line("parked", Phase.name("interrupted")) .. " · " .. seconds
  end
  local line = Phase.line(session.status_phase or session.state, Phase.name(session.state))
    .. " · " .. seconds
  if session:is_over() then return line end
  local live = tostring(session.status_plain or "")
  if live ~= "" and live ~= Phase.name(session.state) then
    line = line .. " · " .. Util.one_line(live, 60)
  end
  return line
end

--- The run's running total, as readable lines. Reuses the chat meter so the
--- same numbers appear whether the reader is looking at the main window or
--- digging in here. Returned empty when the provider reported nothing yet.
function Activity.usage_lines(session)
  local Chat = require("koshell.ui.chat")
  local meter = Chat.usage_line(session)
  if meter == "" then return {} end
  local usage = session.usage or {}
  local lines = { meter }
  if (tonumber(usage.cost or 0) or 0) == 0 then
    lines[#lines + 1] = "The provider reports tokens but no price for these."
  end
  return lines
end

--- The last thing the machine sent back: the output of the most recent tool
--- call that produced one. This is "what it actually got" right now — the
--- freshest non-streamed datum — and one tap away from the feed, without
--- hunting through Steps.
function Activity.last_output(session)
  local steps = Activity.steps(session)
  for index = #steps, 1, -1 do
    local output = steps[index].output
    if output and not Util.is_empty(output) then
      return { text = steps[index].text, output = output }
    end
  end
  return nil
end

--- Its reasoning, oldest first: the transcript keeps every reasoning block the
--- model published, and this hands them over in order.
function Activity.reasoning(session)
  local blocks = {}
  for _, entry in ipairs((session and session.transcript) or {}) do
    if entry.kind == "thinking" and not Util.is_empty(entry.text) then
      blocks[#blocks + 1] = tostring(entry.text)
    end
  end
  return blocks
end

--- The steps it took: each tool line from the transcript, paired with the result
--- the model was given. Both are appended in the same order, so the nth step line
--- belongs to the nth tool message — and if they ever disagree, the output is
--- simply absent rather than being the wrong one.
function Activity.steps(session)
  local steps = {}
  for _, entry in ipairs((session and session.transcript) or {}) do
    if entry.kind == "tool" then
      steps[#steps + 1] = { text = tostring(entry.text or "") }
    end
  end
  local outputs = {}
  for _, message in ipairs((session and session.messages) or {}) do
    if type(message) == "table" and message.role == "tool" then
      outputs[#outputs + 1] = tostring(message.content or "")
    end
  end
  for index, step in ipairs(steps) do step.output = outputs[index] end
  return steps
end

--- The conversation the model is actually holding, as readable lines (newest
--- last), capped so an e-reader is not asked to draw a novel.
function Activity.conversation(session, limit)
  limit = limit or 40
  local lines = {}
  local messages = (session and session.messages) or {}
  for index = math.max(1, #messages - limit + 1), #messages do

    local message = messages[index]
    if type(message) == "table" then
      local text = tostring(message.content or "")
      if message.role == "assistant" and type(message.tool_calls) == "table"
          and #message.tool_calls > 0 then
        local names = {}
        for _, call in ipairs(message.tool_calls) do
          names[#names + 1] = tostring(call.name
            or (call["function"] and call["function"].name) or "?")
        end
        text = text .. " [asked for: " .. table.concat(names, ", ") .. "]"
      end
      lines[#lines + 1] = { role = tostring(message.role or "?"), text = text }
    end
  end
  return lines
end

--- The newest transcript events as a readable feed, newest first: the
--- chat-flow view of the run. Each event carries the glyph for its kind, a
--- title for its full view, and the text itself. Bounded, because this is
--- rebuilt on every live refresh.
Activity.FEED_LIMIT = 24
function Activity.feed(session)
  local feed = {}
  local transcript = (session and session.transcript) or {}
  local icon_for = {
    user = "session", assistant = "session", thinking = "reasoning",
    tool = "tool", error = "failed", note = "waiting",
  }
  for index = #transcript, 1, -1 do
    if #feed >= Activity.FEED_LIMIT then break end
    local entry = transcript[index]
    local text = tostring(entry.text or "")
    if text ~= "" then
      local kind = tostring(entry.kind or "")
      feed[#feed + 1] = {
        kind = kind,
        glyph = Icons.get(icon_for[kind] or "waiting"),
        title = kind,
        text = text,
      }
    end
  end
  return feed
end

--- The window itself, as menu items. `handlers` may carry refresh, steer, stop,
--- resume and answer; `viewer` is the module that shows a page of text.
function Activity.items(session, handlers, viewer)
  handlers = handlers or {}
  viewer = viewer or require("koshell.ui.viewer")
  local items = {}
  local function show(title, text, monospace)
    viewer.show{ title = title, text = text, monospace = monospace }
  end

  items[#items + 1] = {
    text = Icons.line("thinking", Activity.status_line(session)),
    help_text = "Rebuilt from the session every time this window opens.",
    callback = function() if handlers.refresh then handlers.refresh() end end,
  }

  -- The live feed: the newest events of the run, newest first, one line each.
  -- This is the chat-flow view the reader watches while it works — what just
  -- happened is always at the top, and each line opens in full.
  local feed = Activity.feed(session)
  if #feed > 0 then
    items[#items + 1] = {
      text = Icons.line("memory", T("What just happened (%1)", #feed)),
      help_text = "The run's newest events, newest first. Tap one to read it in full.",
      sub_item_table_func = function()
        local list = {}
        for _, event in ipairs(feed) do
          list[#list + 1] = {
            text = event.glyph .. " " .. Util.one_line(event.text, 52),
            help_text = event.kind,
            callback = function() show(event.title, event.text) end,
          }
        end
        return list
      end,
    }
  end

  local reasoning = Activity.reasoning(session)
  items[#items + 1] = {
    text = Icons.line("reasoning", T("Its own thoughts (%1)", #reasoning)),
    help_text = #reasoning > 0
      and "What the model published while it worked, oldest first."
      or "It has published no reasoning in this session.",
    enabled_func = function() return #reasoning > 0 end,
    sub_item_table_func = function()
      local blocks = {}
      for index, text in ipairs(reasoning) do
        blocks[#blocks + 1] = {
          text = T("Thought %1", index) .. " · " .. Util.one_line(text, 40),
          callback = function() show(T("Thought %1", index), text) end,
        }
      end
      return blocks
    end,
  }

  local steps = Activity.steps(session)
  items[#items + 1] = {
    text = Icons.line("command", T("Steps it took (%1)", #steps)),
    help_text = #steps > 0
      and "Every command and tool call, with what came back."
      or "It has not run anything yet.",
    enabled_func = function() return #steps > 0 end,
    sub_item_table_func = function()
      local list = {}
      for index, step in ipairs(steps) do
        list[#list + 1] = {
          text = index .. ". " .. Util.one_line(step.text, 48),
          help_text = step.output and Util.one_line(step.output, 60) or nil,
          callback = function()
            show(T("Step %1", index) .. ": " .. Util.one_line(step.text, 40),
              step.output or step.text, true)
          end,
        }
      end
      return list
    end,
  }

  -- A command running right now: the thing a reader opens this window to see.
  if session and session.job then
    local command = session.job.call and session.job.call.args
      and session.job.call.args.command or "?"
    local output = table.concat(session.job.stdout or {})
    local errors = table.concat(session.job.stderr or {})
    items[#items + 1] = {
      text = Icons.line("command", T("Running now: %1",
        Util.one_line(command, 40))),
      help_text = "Still going on the machine. Its output so far.",
      callback = function()
        show(T("Running: %1", Util.one_line(command, 40)),
          (output ~= "" and output or "(nothing printed yet)")
            .. (errors ~= "" and ("\n\n-- errors --\n" .. errors) or ""), true)
      end,
    }
  end

  -- The running total and the freshest result, while it works — the two
  -- numbers a watcher glances at, Claude Code's meter and its last line.
  local usage_lines = Activity.usage_lines(session)
  if #usage_lines > 0 then
    items[#items + 1] = {
      text = Icons.line("thinking", T("Running total: %1",
        Util.one_line(usage_lines[1], 64))),
      help_text = "What this run has spent so far, while it is still going.",
      callback = function() show("Running total", table.concat(usage_lines, "\n")) end,
    }
  end

  local last_out = Activity.last_output(session)
  if last_out then
    items[#items + 1] = {
      text = Icons.line("memory", T("Last thing it got back: %1",
        Util.one_line(last_out.output, 40))),
      help_text = "The freshest result from a completed step, without hunting through Steps.",
      callback = function()
        show(T("It ran: %1", Util.one_line(last_out.text, 40)),
          last_out.output, true)
      end,
    }
  end

  if session and (session.state == "asking" or session.state == "confirming") then
    items[#items + 1] = {
      text = Icons.line("question", session.state == "asking"
        and "It is waiting for your answer"
        or "It is waiting for your approval"),
      help_text = "That dialog is on the screen: answer it there. Close this "
        .. "window to get back to it.",
      callback = function() if handlers.answer then handlers.answer() end end,
    }
  end

  local conversation = Activity.conversation(session)
  items[#items + 1] = {
    text = Icons.line("memory", T("The conversation (%1 messages)",
      session and #(session.messages or {}) or 0)),
    help_text = "Exactly what the model is holding, newest last — the same thing "
      .. "the provider is sent.",
    enabled_func = function() return #conversation > 0 end,
    sub_item_table_func = function()
      local lines = {}
      for _, line in ipairs(conversation) do
        lines[#lines + 1] = string.upper(line.role) .. "\n" .. line.text .. "\n"
      end
      return { {
        text = T("Read it (%1 lines)", #conversation),
        callback = function() show("The conversation", table.concat(lines, "\n")) end,
      } }
    end,
  }

  if session and session.interrupted and handlers.resume then
    items[#items + 1] = {
      text = Icons.line("resume", "Pick it up"),
      help_text = "It is parked, not working: this continues the same conversation.",
      callback = handlers.resume,
    }
  end
  if handlers.steer and session and not session:is_over() and not session.interrupted
      and session.state ~= "asking" and session.state ~= "confirming" then
    items[#items + 1] = {
      text = Icons.line("steer", "Steer it"),
      callback = handlers.steer,
    }
  end
  if handlers.stop and session and not session:is_over() then
    items[#items + 1] = {
      text = Icons.line("stopped", "Stop"),
      callback = handlers.stop,
    }
  end

  return items
end

return Activity
