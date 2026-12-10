-- One persistent window. Only its reading area is rebuilt during a run; the
-- input field, keyboard and event owner keep their identity until it closes.
local Chat = require("koshell.ui.chat")
local Composer = require("koshell.ui.composer")
local Controls = require("koshell.ui.controls")
local Commands = require("koshell.ui.commands")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Refresh = require("koshell.ui.refresh")
local Atelier = require("koshell.ui.atelier")
local Process = require("koshell.ui.process")
local _ = require("gettext")
local Workspace = {}

local function free(widget)
  if widget and widget.free then widget:free() end
end

local function running(session)
  return session and not session:is_over() and not session.cancelled and not session.interrupted
end

-- The same public session operations used by the existing task/follow-up boxes.
-- Provider selection, approval rules, resuming and bridge behavior stay there.
function Workspace.submit(plugin, session, text, new_chat, context)
  context = Util.trim(tostring(context or ""))
  if not new_chat and plugin.sync_session_settings then plugin:sync_session_settings(session) end
  local handled, accepted = Commands.run(text, plugin)
  if handled then return accepted ~= false, false end
  if session and not new_chat then
    local follow_text = context ~= "" and "Context for this message:\n" .. context .. "\n\n" .. text or text
    if session.interrupted then
      return plugin:resume_session(follow_text) ~= false
    end
    if session:follow_up(follow_text) then
      require("koshell.ui.dialogs").hide_status()
      if plugin.announce_if_quiet then plugin:announce_if_quiet() end
      return true
    end
  end
  return plugin:run_task(text, context ~= "" and context or nil,
    { new_chat = new_chat and true or false }) ~= false
end

function Workspace.show(plugin, session, opts, ui, hooks)
  opts = opts or {}
  ui = Util.shallow_copy(ui)
  ui.margin_page = math.min(ui.scale(16), math.floor(ui.Screen:getWidth() / 20))
  local full_width = ui.Screen:getWidth() - 2 * ui.margin_page
  -- Use the reader's width; only wide landscape/tablet views need a limit.
  ui.width = math.min(full_width, ui.scale(660))
  if plugin._chat_new_chat then session = nil end
  local previous = plugin._chat_page
  if previous and plugin._chat_mode == "chat" and plugin._chat_session == session
      and previous._refresh_chat and not opts.force then
    previous:_refresh_chat()
    return true
  end
  -- Close the outgoing keyboard before constructing another field. Its old
  -- parent may otherwise stop the new field's text input during CloseWidget.
  if previous and not previous._close_reason then previous._close_reason = "replace" end
  if previous and previous._before_close then previous:_before_close() end
  if plugin._chat_session ~= session then
    hooks.stop_watching(plugin)
    plugin._chat_follow, plugin._chat_held = true, 0
  end

  local page = ui.page({}, nil)
  page[1].padding_left, page[1].padding_right = ui.margin_page, ui.margin_page
  page.stop_events_propagation = true
  page.key_events.Exit = { { "Back" }, { "Esc" }, { "Ctrl", "W" } }
  page.key_events.SendMessage = { { "Ctrl", "Enter" } }
  page.key_events.NewChat = { { "Ctrl", "N" } }
  page.key_events.ToggleFocus = { { "Ctrl", "Shift", "F" } }
  local layout = page[1][1]
  local composer, rebuild
  local ephemeral = {}
  local flow_widget, flow_stamp, flow_width
  local previous_visual, previous_status, previous_scroll_height, previous_keyboard_height
  local closed = false
  local function live_page() return not closed and plugin._chat_page == page end

  local viewer = ui.viewer
  ui.viewer = { show = function(spec)
    if composer then composer:hide_keyboard() end
    local overlay = {}
    plugin._chat_overlay = overlay
    local on_close = spec.on_close
    spec.on_close = function()
      local owned = plugin._chat_overlay == overlay
      if owned then plugin._chat_overlay = nil end
      if on_close then on_close() end
      if owned then hooks.app.refresh(plugin, session, opts) end
    end
    local ok, result = pcall(viewer.show, spec)
    if not ok then
      if plugin._chat_overlay == overlay then plugin._chat_overlay = nil end
      error(result)
    end
    return result
  end }

  local function send()
    if not live_page() or page._send_pending then return true end
    local draft = composer:text()
    local context = ""
    local text = Util.trim(draft)
    if text == "" then
      page._notice = _("Type a message first.")
      rebuild()
      return true
    end
    page._send_pending = true
    plugin._chat_draft = draft
    -- Starting/resuming can show another screen or synchronously update the
    -- transcript. Finish dispatching the tap before changing those widgets.
    ui.UIManager:nextTick(function()
      if not live_page() then return end
      page._send_pending = false
      local new_chat = plugin._chat_new_chat
      local ok, accepted, consumed_context = pcall(Workspace.submit, plugin, session, text, new_chat, context)
      if ok and accepted then
        -- Do not erase a newer draft if an asynchronous callback changed it.
        if plugin._chat_draft == draft then plugin._chat_draft = "" end
        local current = plugin._chat_composer
        if current and not current.closed and current:text() == draft then
          current:set_text("")
          current:hide_keyboard()
        end
        if live_page() then
          page._notice = nil
          rebuild()
        end
      else
        plugin._chat_new_chat = new_chat
        plugin._chat_draft = draft
        if not ok then
          require("koshell.core.logger").err("chat send failed:", tostring(accepted))
        end
        if live_page() then
          page._notice = _("Could not send. Your message is still here.")
          rebuild()
        end
      end
    end)
    return true
  end
  page.onSendMessage = send

  composer = Composer.new(ui, page, {
    text = plugin._chat_draft or "",
    auto_grow = true,
    inline_clipboard = true,
    on_edit = function(text)
      plugin._chat_draft = text
    end,
    on_close = function() hooks.app.close(plugin) end,
    on_layout = function() if live_page() and rebuild then rebuild() end end,
  })
  page._composer = composer
  plugin._chat_composer = composer
  page.onShow = function()
    if not plugin._chat_focus and ui.Device.hasKeyboard and ui.Device:hasKeyboard() then composer.input:focus() end
  end
  page.onPhysicalKeyboardConnected = page.onShow

  local function keep(widget)
    ephemeral[#ephemeral + 1] = widget
    return widget
  end
  local function vertical(rows)
    rows.align = "left"
    return ui.VerticalGroup:new(rows)
  end
  local function gap(height) return ui.VerticalSpan:new{ width = height or ui.pad_default } end
  local function button(text, callback, options)
    return Controls.button(ui, text, callback, options)
  end
  local function framed(widget, bottom)
    return ui.FrameContainer:new{
      bordersize = 0, padding = 0, padding_bottom = bottom or 0, widget,
    }
  end
  local function route(callback)
    return function()
      ui.UIManager:nextTick(function()
        if not live_page() then return end
        composer:hide_keyboard()
        callback()
      end)
      return true
    end
  end
  page.onNewChat = route(function() hooks.app.new_chat(plugin) end)
  page.onToggleFocus = function()
    plugin._chat_focus = not plugin._chat_focus
    if plugin._chat_focus then composer:hide_keyboard() end
    rebuild()
    return true
  end

  local suggestions = {
    { label = _("Ask a question"), text = _("Help me understand ") },
    { label = _("Check storage"), text = _("Check storage usage and show me which folders use the most space.") },
    { label = _("Find a file"), text = _("Help me find ") },
    { label = _("Write a script"), text = _("Help me write a script that ") },
  }

  rebuild = function()
    if closed then return end
    local old = ephemeral
    local old_scroll = plugin._chat_scroll
    if live_page() and old_scroll and old_scroll[1] then
      local old_max = math.max(0, old_scroll[1]:getSize().h - old_scroll.dimen.h)
      plugin._chat_follow = hooks.app._following_at(old_scroll._scroll_offset_y, old_max)
      plugin._chat_held = old_scroll._scroll_offset_y or 0
    end
    local status_region = Refresh.copy_region(previous_status and previous_status.dimen)
    ephemeral = {}
    local keyboard_height = composer:keyboard_height()
    local vertical_inset = ui.scale(keyboard_height > 0 and 6 or 10)
    local available = ui.Screen:getHeight() - 2 * vertical_inset - keyboard_height
    local tight = available < ui.scale(240)
    if tight and keyboard_height > 0 then vertical_inset = ui.scale(6) end
    page[1].padding_top, page[1].padding_bottom = vertical_inset, vertical_inset
    available = ui.Screen:getHeight() - 2 * vertical_inset - keyboard_height
    local compact = keyboard_height > 0 or available < ui.scale(420)
    composer:resize(compact, tight)

    local header_height = ui.scale(tight and 34 or 42)
    local close_width = math.min(header_height, math.floor(ui.width / 6))
    local settings_width = close_width
    local new_width = close_width
    local show_focus = session ~= nil or plugin._chat_focus
    local focus_width = show_focus and math.min(ui.scale(56), math.floor(ui.width / 5)) or 0
    local title_width = full_width - close_width - settings_width - new_width - focus_width
    local conversation_title = session and Util.one_line(session.title or session.prompt or "", 60) or _("KOShell")
    if conversation_title == "" then conversation_title = _("KOShell") end
    local title = ui.InputContainer:new{
      dimen = ui.Geom:new{ w = title_width, h = header_height },
      vertical_align = "center",
      ui.text(tight and page._notice or conversation_title,
        { bold = true, size = tight and page._notice and 13 or 16, width = title_width - ui.pad_small }),
    }
    local head_controls = {
      button(_("Menu"), route(function() hooks.app.show_menu(plugin) end),
        { width = settings_width, height = header_height, icon = "appbar.menu", icon_size = 19 }),
      title,
    }
    if show_focus then
      head_controls[#head_controls + 1] = button(_("Focus"), page.onToggleFocus,
        { width = focus_width, height = header_height, size = 12, quiet = true,
          label_padding = ui.scale(3), label_text = plugin._chat_focus and _("Write") or _("Focus") })
    end
    head_controls[#head_controls + 1] = button(_("New chat"), page.onNewChat,
      { width = new_width, height = header_height, icon = "edit", icon_size = 20 })
    head_controls[#head_controls + 1] = button(_("Close"), function() hooks.app.close(plugin) end,
      { width = close_width, height = header_height, icon = "close", icon_size = 18 })
    local head_rows = { ui.HorizontalGroup:new(head_controls) }
    local head = keep(framed(vertical(head_rows), tight and 0 or ui.scale(8)))

    local status_rows = {}
    if session and not tight then
      local process = Process.widget(ui, session, {
        compact = compact, expanded = plugin._chat_process_expanded,
        now = hooks.now(opts), on_toggle = function()
          plugin._chat_process_expanded = not plugin._chat_process_expanded
          rebuild()
        end,
      })
      if process then status_rows[#status_rows + 1] = process end
    end
    local status = keep(framed(vertical(status_rows), #status_rows > 0 and ui.pad_small or 0))

    local values = session and session.values or Settings.values()
    local target = Settings.run_target(values)
    local destination = target == "chat" and _("Chat & web") or target == "device" and _("This reader")
      or target == "bridge" and _("Computer") or _("Both")
    local mode = values.plan_mode and _("Plan") or values.long_run and _("Long run") or _("Agent")
    local foot_rows = {}
    if page._notice and not tight then
      foot_rows[#foot_rows + 1] = keep(ui.block(page._notice, ui.width,
        { size = 14, max_height = ui.touch_height }))
    end
    local action_label, action
    local has_jobs = session and not session.cancelled and session.active_jobs and next(session.active_jobs) ~= nil
    if running(session) or has_jobs then
      action_label, action = _("Stop"), route(function() plugin:stop_session() end)
    elseif session and session.interrupted then
      action_label, action = _("Resume"), route(function() plugin:resume_session() end)
    elseif session and session.state == "failed" then
      action_label, action = _("Retry"), route(function() session:retry() end)
    end
    local toolbar
      toolbar = keep(composer:toolbar{
        compact = compact, tight = tight, mode = mode, model = Settings.model(values), on_send = send,
        destination = destination, on_destination = route(function() hooks.app.show_destination(plugin) end),
        action = action, action_label = action_label,
        on_mode = route(function() hooks.app.show_mode(plugin) end),
        on_model = route(function() hooks.app.show_models(plugin) end),
      })
    page._composer_detached = plugin._chat_focus and true or false
    if not plugin._chat_focus then
      foot_rows[#foot_rows + 1] = composer:panel(toolbar)
    else
      foot_rows = { keep(ui.CenterContainer:new{
        dimen = ui.Geom:new{ w = ui.width, h = ui.scale(30) },
        ui.text(_("Focus mode · Tap Write to return"), { size = 10, quiet = true }),
      }) }
    end
    local landing = not session
      and not plugin._chat_focus
    local function select_shortcut(item)
      plugin._chat_focus = false
      composer:set_text(item.text)
      plugin._chat_draft = item.text
      composer:show_keyboard()
    end
    -- Keep the empty view small. When the keyboard opens, the title and
    -- shortcuts leave the canvas and the field docks directly above the keys.
    local landing_height = 0
    if landing and keyboard_height == 0 then
      local heading = keep(Atelier.heading(ui, { compact = compact }))
      local controls_height = 0
      for _, row in ipairs(foot_rows) do controls_height = controls_height + row:getSize().h end
      local heading_room = available - head:getSize().h - status:getSize().h - controls_height
      if heading_room >= heading:getSize().h + ui.scale(26) then
        table.insert(foot_rows, 1, keep(gap(ui.scale(18))))
        table.insert(foot_rows, 1, heading)
      end
      foot_rows[#foot_rows + 1] = keep(gap(ui.scale(16)))
      foot_rows[#foot_rows + 1] = keep(Atelier.shortcuts(ui, {
        suggestions = suggestions, on_select = select_shortcut,
      }))
    end
    local foot = vertical(foot_rows)
    local spare = math.max(0, available - head:getSize().h - status:getSize().h - foot:getSize().h)
    if landing and keyboard_height == 0 then landing_height = math.floor(spare * 0.57) end
    local scroll_height = math.max(1, spare - landing_height)
    local flow_ui = Util.shallow_copy(ui)
    flow_ui.width = math.max(1, ui.width - ui.scroll_gutter)
    local rows = {}
    local transcript = session and session.transcript or {}
    local last = transcript[#transcript] or {}
    local next_flow_stamp = table.concat({ #transcript, session and session.transcript_version or 0,
      tostring(last.kind or ""), tostring(last.text or ""),
      tostring(session and session.book_source and session.state == "done" and session.answer ~= nil) }, "\0")
    local reuse_flow = session and flow_widget and flow_stamp == next_flow_stamp and flow_width == flow_ui.width
    if session and not reuse_flow then
      for _, spec in ipairs(Chat.cards(session, { reading_only = true })) do
        -- Keep private reasoning out of the normal reading surface. Actual
        -- actions and results still appear in the conversation and full log.
        if spec.kind ~= "thought" then rows[#rows + 1] = ui.turn(spec, flow_ui) end
        if spec.undo then
          local undo = spec.undo
          rows[#rows + 1] = button(_("Undo this edit"), route(function() plugin:review_undo(undo) end), { width = flow_ui.width })
        end
      end
      if session.book_source and session.state == "done" and not Util.is_empty(session.answer) then
        rows[#rows + 1] = button(_("Save answer as a note"), route(function()
          plugin:save_book_note(session.book_source, session.answer)
        end), { width = flow_ui.width })
      end
    end
    if not landing and not reuse_flow and #rows == 0 then
      rows[#rows + 1] = Atelier.welcome(flow_ui, {
        height = scroll_height, compact = compact, tight = tight, suggestions = suggestions,
        on_select = function(item)
                plugin._chat_focus = false
          composer:set_text(item.text)
          plugin._chat_draft = item.text
          composer:show_keyboard()
        end,
      })
    end
    if not reuse_flow then
      flow_widget, flow_stamp, flow_width = vertical(rows), next_flow_stamp, flow_ui.width
    end
    local reuse_scroll = reuse_flow and old_scroll and old_scroll.dimen.w == ui.width
      and old_scroll.dimen.h == scroll_height
    local scroll = keep(reuse_scroll and old_scroll or ui.ScrollableContainer:new{
      flow_widget, dimen = ui.Geom:new{ w = ui.width, h = scroll_height }, show_parent = page,
    })
    local content_height = scroll[1]:getSize().h
    scroll._scroll_offset_y = hooks.app._follow_target(plugin._chat_follow ~= false,
      plugin._chat_held, math.max(0, content_height - scroll_height))
    -- Empty pages begin at their heading, even when the keyboard makes their
    -- suggestions taller than the available reading area.
    if not session then scroll._scroll_offset_y = 0 end
    local function center(widget)
      return ui.CenterContainer:new{
        dimen = ui.Geom:new{ w = full_width, h = widget:getSize().h }, widget,
      }
    end
    layout[1], layout[2], layout[3], layout[4], layout[5] = head,
      center(status), center(scroll), center(foot), gap(landing_height)
    if layout.resetLayout then layout:resetLayout() end
    page.cropping_widget = scroll
    plugin._chat_scroll = scroll
    plugin._chat_stamp = session and hooks.app._stamp(session) or nil
    plugin._chat_last_refresh = hooks.now(opts)
    -- Keep the native viewport on progress updates. When layout changes,
    -- detach a shared flow before disposing of the outgoing viewport.
    if reuse_flow and old_scroll and not reuse_scroll then old_scroll[1] = nil end
    local visual = table.concat({ tostring(compact), tostring(tight), keyboard_height,
      composer.input.height, tostring(composer.last_empty),
      tostring(running(session)), tostring(session and session.interrupted), page._notice or "",
      tostring(session and session.values and session.values.model or ""),
      tostring(plugin._chat_focus), conversation_title }, "\0")
    local status_only = reuse_flow and previous_visual == visual and status_region
      and status_region.h and status_region.h > 0
      and previous_scroll_height == scroll_height and previous_status:getSize().h == status:getSize().h
    local clear_keyboard = previous_keyboard_height and previous_keyboard_height > 0 and keyboard_height == 0
    previous_visual, previous_status, previous_scroll_height, previous_keyboard_height = visual, status, scroll_height, keyboard_height
    -- Native ScrollableContainer:free() only frees its children. Its full
    -- screen C buffer is released by CloseWidget, which a live replacement
    -- never receives. Waiting for Lua GC let each update retain another 2 MB.
    if old_scroll and not reuse_scroll and old_scroll.onCloseWidget then old_scroll:onCloseWidget() end
    for _, widget in ipairs(old) do if widget ~= scroll then free(widget) end end
    if live_page() then Refresh.request(page, status_only and status_region or nil, clear_keyboard) end
  end
  page._refresh_chat = rebuild
  page._notice = plugin._ui_notice
  page.set_notice = function(_, text)
    if page._notice == text then return end
    page._notice = text
    rebuild()
  end
  page._before_close = function()
    if closed then return end
    plugin._chat_draft = composer:text()
    closed = true
    composer:close()
  end
  page.onCloseWidget = function(widget)
    if not closed then widget:_before_close() end
    -- Focus mode detaches the composer from the paint tree. It still owns a
    -- native text viewport and keyboard which need their normal close hook.
    if page._composer_detached and composer.input.onCloseWidget then composer.input:onCloseWidget() end
    for _, item in ipairs(ephemeral) do free(item) end
    ephemeral = {}
    if plugin._chat_page == widget then
      plugin._chat_page, plugin._chat_scroll, plugin._chat_composer = nil, nil, nil
      plugin._chat_mode = nil
      hooks.stop_watching(plugin)
    end
  end

  rebuild()
  plugin._chat_page, plugin._chat_session = page, session
  plugin._chat_mode, plugin._chat_return_session = "chat", nil
  plugin._ui_route = function() hooks.app.show(plugin, session, opts) end
  if previous then ui.UIManager:close(previous) end
  -- The outgoing field's CloseWidget stops native text input. Refocus only
  -- after that cleanup when restoring a draft on a physical keyboard.
  ui.UIManager:show(page)
  Refresh.page(plugin, page)
  require("koshell.ui.dialogs").hide_status()
  if session and not plugin._chat_watch_handler then
    local previous_update = session.on_update
    local handler = function(updated)
      if previous_update then pcall(previous_update, updated) end
      hooks.app.refresh(plugin, session, opts)
    end
    plugin._chat_previous_update = previous_update
    plugin._chat_watch_handler = handler
    session.on_update = handler
  end
  return true
end

return Workspace
