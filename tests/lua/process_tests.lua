local Runner = require("runner")
local Process = require("koshell.ui.process")
local Chat = require("koshell.ui.chat")

Runner.group("Response process: honest activity and private reasoning")

Runner.test("a long sequence of actions keeps the question in the reading canvas", function(t)
  local session = { transcript = { { kind = "user", text = "Organize my reading notes" } } }
  for index = 1, 200 do
    session.transcript[#session.transcript + 1] = { kind = "tool", text = "done -- action " .. index }
  end
  session.transcript[#session.transcript + 1] = { kind = "reasoning", text = "PRIVATE" }
  session.transcript[#session.transcript + 1] = { kind = "assistant", text = "Your notes have a clear home." }
  local reading = Chat.cards(session, { reading_only = true })
  t:eq(#reading, 2)
  t:eq(reading[1].body, "Organize my reading notes")
  t:eq(reading[2].body, "Your notes have a clear home.")
  t:eq(#Chat.cards(session), Chat.CARD_LIMIT, "the full event view retains its existing bounded behavior")
end)

Runner.test("process counts completions rather than approvals and attempts", function(t)
  local session = { state = "done", status_phase = "done", transcript = {
    { kind = "user", text = "Check storage" },
    { kind = "tool", text = "run_shell: df -h -- you approved it" },
    { kind = "tool", text = "done -- df -h returned storage information" },
    { kind = "tool", text = "remove_file: notes.txt -- refused here: not allowed" },
    { kind = "assistant", text = "Your storage has room." },
  } }
  local summary = Process.summary(session)
  t:eq(summary.count, 1)
  t:eq(#summary.actions, 1)
  t:eq(summary.actions[1], "df -h returned storage information")
  t:eq(summary.running, false)
  t:eq(summary.finished, true)
end)

Runner.test("each response process begins at its own user turn", function(t)
  local summary = Process.summary({ state = "thinking", status_phase = "thinking", transcript = {
    { kind = "user", text = "Earlier question" },
    { kind = "tool", text = "done -- earlier action" },
    { kind = "assistant", text = "Earlier answer" },
    { kind = "user", text = "Follow-up question" },
    { kind = "tool", text = "done -- latest action" },
  } })
  t:eq(summary.count, 1)
  t:eq(summary.actions[1], "latest action")
end)

Runner.test("model reasoning and thinking status are never process details", function(t)
  local session = { state = "thinking", status_phase = "thinking", status_plain = "PRIVATE STATUS",
    transcript = {
      { kind = "tool", text = "list_files: notes/" },
      { kind = "thinking", text = "PRIVATE REASONING" },
    } }
  local summary = Process.summary(session)
  t:eq(summary.label, "Thinking")
  t:eq(summary.detail, "")
  t:eq(summary.count, 0)
  t:not_contains(Process.stamp(session, true), "PRIVATE")
  session.status_phase = "poll"
  t:eq(Process.summary(session).detail, "list_files: notes/")
end)

Runner.test("the expanded process retains only four newest completion labels", function(t)
  local session = { state = "done", transcript = {} }
  for index = 1, 100 do
    session.transcript[#session.transcript + 1] = { kind = "tool", text = "done -- action " .. index }
  end
  local summary = Process.summary(session)
  t:eq(summary.count, 100)
  t:eq(#summary.actions, 4)
  t:eq(summary.actions[1], "action 97")
  t:eq(summary.actions[4], "action 100")
end)

Runner.test("interrupted and cancelled sessions override stale busy phases", function(t)
  local session = { state = "thinking", status_phase = "thinking", interrupted = true }
  t:eq(Process.summary(session).phase, "interrupted")
  t:eq(Process.summary(session).running, false)
  session.interrupted, session.cancelled = false, true
  t:eq(Process.summary(session).label, "Stopped")
  t:eq(Process.summary(nil).running, false)
end)
