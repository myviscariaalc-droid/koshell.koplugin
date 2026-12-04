-- A quiet record of actual work. Model reasoning is never a source for this
-- view; completed actions come only from the loop's explicit outcome records.
local Util = require("koshell.core.util")
local Controls = require("koshell.ui.controls")
local _ = require("gettext")
local Process = {}

local labels = {
  connecting = _("Connecting to Wi-Fi"),
  preflight = _("Checking the connection"),
  thinking = _("Thinking"),
  tools = _("Preparing the next action"),
  starting = _("Starting a command"),
  device = _("Starting on this reader"),
  poll = _("Running a command"),
  running = _("Working"),
  read = _("Reading attached files"),
  compacting = _("Shortening conversation history"),
  retry = _("Retrying the connection"),
  switched = _("Connecting to the backup provider"),
  confirming = _("Waiting for your approval"),
  approval = _("Waiting for your approval"),
  asking = _("Waiting for your answer"),
  question = _("Waiting for your answer"),
  resume = _("Resuming the work"),
  done = _("Response ready"),
  failed = _("Could not finish"),
  cancelled = _("Stopped"),
  stopped = _("Stopped"),
  interrupted = _("Ready to resume"),
}
local action_phases = {
  tools = true, starting = true, device = true, poll = true, running = true,
  read = true, confirming = true, approval = true,
}

function Process.summary(session)
  local summary = {
    count = 0, completed_count = 0, actions = {}, detail = "",
    phase = "idle", label = _("Ready"), running = false, finished = false,
  }
  if not session then return summary end
  summary.phase = tostring(session.status_phase or session.state or "")
  if session.interrupted then summary.phase = "interrupted"
  elseif session.cancelled or session.state == "cancelled" then summary.phase = "cancelled"
  elseif session.state == "done" or session.state == "failed" then summary.phase = session.state end
  summary.label = labels[summary.phase] or _("Working")
  summary.finished = session.state == "done" or session.state == "failed"
    or session.state == "cancelled" or session.cancelled or session.interrupted or false
  summary.running = not summary.finished and session.state ~= "idle"

  -- A follow-up has its own process. Stop at its user message, even if the
  -- bounded transcript also contains actions from earlier answers.
  local transcript = type(session.transcript) == "table" and session.transcript or {}
  local newest_action = ""
  local newest_completions = {}
  for index = #transcript, 1, -1 do
    local entry = transcript[index]
    if type(entry) == "table" then
      if entry.kind == "user" then break end
      if entry.kind == "tool" then
        local text = Util.trim(entry.text)
        local completed = text:match("^done%s+%-%-%s+(.+)$")
        if newest_action == "" and text ~= "" then
          newest_action = Util.one_line(completed or text, 120)
        end
        if completed then
          summary.completed_count = summary.completed_count + 1
          if #newest_completions < 4 then
            newest_completions[#newest_completions + 1] = Util.one_line(completed, 120)
          end
        end
      end
    end
  end
  for index = #newest_completions, 1, -1 do
    summary.actions[#summary.actions + 1] = newest_completions[index]
  end
  summary.count = summary.completed_count
  if action_phases[summary.phase] then
    -- Only recorded tool work is shown as live detail. status_plain can carry
    -- provider/model text and is deliberately never rendered here.
    summary.detail = newest_action ~= "" and newest_action
      or summary.actions[#summary.actions] or ""
  end
  return summary
end

function Process.stamp(session, expanded)
  local summary = Process.summary(session)
  return table.concat({ summary.phase, summary.label, summary.detail, summary.count,
    table.concat(summary.actions, "\n"), tostring(expanded and true or false) }, "\0")
end

local function action_count(count)
  return tostring(count) .. " " .. (count == 1 and _("action") or _("actions"))
end

function Process.widget(ui, session, opts)
  opts = opts or {}
  local summary = Process.summary(session)
  local rows = { align = "left" }
  if not session then return ui.VerticalGroup:new(rows) end
  if summary.phase == "done" and summary.count == 0 and not opts.expanded then
    return ui.VerticalGroup:new(rows)
  end
  local collapsed = summary.finished and not opts.expanded
  local padding = ui.scale(opts.compact and 6 or 8)
  local vertical_padding = collapsed and ui.scale(2) or padding
  local background = ui.white
  local width = math.max(1, ui.width - 2 * padding)
  local now = type(opts.now) == "function" and opts.now() or opts.now or os.time()
  local elapsed = Util.format_seconds(math.max(0, now - (tonumber(session.started_at) or now)))
  local count = action_count(summary.count)
  local disclosure = summary.finished and summary.phase == "done"
    and _("Activity") .. " · "
      .. (summary.count > 0 and count or _("Done"))
    or summary.label
  local header = disclosure
  local control_width = opts.on_toggle and ui.scale(40) or 0
  local time_width = summary.running and math.min(ui.scale(74), math.floor(width / 4)) or 0
  local title_width = math.max(1, width - time_width - control_width)
  local line_height = ui.scale(collapsed and 28 or opts.compact and 28 or 32)
  local title = ui.text(header, {
    size = collapsed and 12 or 13, bold = summary.running,
    quiet = not summary.running, width = title_width,
  })
  local label_width = math.min(title_width, title:getSize().w)
  local head = {
    ui.HorizontalGroup:new{
      ui.CenterContainer:new{
        dimen = ui.Geom:new{ w = label_width, h = line_height }, title,
      },
      ui.HorizontalSpan:new{ width = math.max(0, title_width - label_width) },
    },
  }
  if time_width > 0 then
    head[#head + 1] = ui.CenterContainer:new{
      dimen = ui.Geom:new{ w = time_width, h = line_height },
      ui.text(elapsed, { size = 12, quiet = true, width = time_width }),
    }
  end
  if opts.on_toggle then
    head[#head + 1] = Controls.button(ui, opts.expanded and "−" or "+", opts.on_toggle, {
      width = control_width, height = line_height, size = collapsed and 14 or 17, quiet = true,
      subtle = not collapsed,
      label_padding = ui.scale(2),
    })
  end
  rows[#rows + 1] = ui.HorizontalGroup:new(head)
  if summary.running and not opts.compact and (summary.detail ~= "" or summary.count > 0) then
    local detail = summary.detail ~= "" and summary.detail
      or summary.count > 0 and count .. " " .. _("completed")
      or ""
    rows[#rows + 1] = ui.CenterContainer:new{
      dimen = ui.Geom:new{ w = width, h = ui.scale(34) },
      ui.block(detail, width, {
        size = 12, quiet = true, max_height = ui.scale(34), background = background,
      }),
    }
  end
  if opts.expanded then
    if #summary.actions == 0 then
      rows[#rows + 1] = ui.block(summary.phase == "done" and _("The provider returned an answer. No completed tool actions were recorded.")
        or _("No completed actions yet."), width, { size = 12, quiet = true,
          max_height = ui.scale(34), background = background })
    else
      for index, action in ipairs(summary.actions) do
        rows[#rows + 1] = ui.VerticalSpan:new{ width = ui.scale(4) }
        rows[#rows + 1] = ui.block(_("Done: ") .. action, width, {
          size = 12, quiet = true, max_height = ui.scale(34), background = background,
        })
      end
      if summary.count > #summary.actions then
        rows[#rows + 1] = ui.text(_("Showing the latest actions"), { size = 11, quiet = true, width = width })
      end
    end
  end
  local group = ui.VerticalGroup:new(rows)
  local panel = ui.FrameContainer:new{
    width = ui.width, padding = padding, bordersize = 0,
    padding_top = vertical_padding, padding_bottom = vertical_padding,
    radius = 0, background = background, group,
  }
  panel.process_summary = summary
  return panel
end

return Process
