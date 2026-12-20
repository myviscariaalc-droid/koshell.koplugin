-- One entry in KOReader; every existing action remains available here.
local Controls = require("koshell.ui.controls")
local Icons = require("koshell.ui.icons")
local Sessions = require("koshell.core.sessions")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local _ = require("gettext")
local T = require("ffi/util").template
local Navigation = {}

-- Shared action definitions also serve the native-menu fallback.
function Navigation.items(plugin)
  local chat_kind = plugin.last_chat_kind and plugin:last_chat_kind()
  return {
    {
      text = Icons.line("read", _("The whole run (transcript)")),
      help_text = _("Everything it did, as one scrollable page: your words "
        .. "and its answers, with the work between them — commands, its own "
        .. "thinking, notes — indented under the turn they belong to. The "
        .. "plain record of the run, separate from the live window."),
      callback = function() plugin:show_transcript() end,
    },
    {
      text = Icons.line("session", _("Ask KOShell to do something...")),
      help_text = _("It works on the machine behind the bridge, and shows you every "
        .. "command before it runs. Type /help in the box for the commands."),
      callback = function() plugin:ask_task() end,
    },
    {
      text = Icons.line("question", _("Commands (/help)")),
      help_text = _("Everything this menu does, as one line you can type: "
        .. "/model, /status, /stop, /steer, /plan, /long, /terminal, /sessions, "
        .. "… Tap one from the list if typing is no fun on this keyboard."),
      callback = function() plugin:show_commands() end,
    },
    {
      -- The wording is the whole point here: a run stopped by a screen
      -- switch is *waiting* to be carried on, a chat that ended is waiting
      -- for a follow-up, and the entry says which so a tap never surprises.
      text = chat_kind == "parked"
        and Icons.line("parked", _("Pick up the stopped run"))
        or chat_kind == "ended"
        and Icons.line("resume", _("Continue the last chat"))
        or Icons.line("resume", _("Continue the last session")),
      help_text = chat_kind == "parked"
        and T(_("It was stopped when KOReader left its screen (%1). It still "
          .. "remembers everything it did — pick it up and it carries on "
          .. "from there."), Sessions.describe_resume(plugin:parked_snapshot()))
        or chat_kind == "ended"
        and _("The whole conversation is still here, with everything it "
          .. "learned. Ask a follow-up and it carries on — after a stop or "
          .. "a failure too, not only after an answer.")
        or _("Ask another question in the same conversation: KOShell still "
          .. "remembers what it did."),
      enabled_func = function() return plugin:has_continue() end,
      callback = function() plugin:ask_follow_up() end,
    },
    {
      text = Icons.line("stopped", _("Stop")),
      help_text = _("Stops the request in flight and the command running on "
        .. "the machine. The chat is not lost: it stays continuable from "
        .. "the entry above. A run that was waiting to be picked up is "
        .. "dropped instead — what it did stays in the log."),
      enabled_func = function()
        return plugin:session_running() or plugin:session_parked()
      end,
      callback = function() plugin:stop_session() end,
    },
    {
      text = Icons.line("read", _("Ask about the current selection")),
      enabled_func = function()
        return plugin.ui.highlight ~= nil and plugin.ui.document ~= nil
      end,
      callback = function() plugin:choose_selection_action(plugin.ui.highlight) end,
    },
    {
      text = Icons.line("command", _("Terminal: type your own commands")),
      help_text = _("A command line of your own on that machine, with no AI in "
        .. "it: type a command, see its output, type the next one. The bridge's "
        .. "rules and its timeout still apply, and everything is logged the same "
        .. "way."),
      callback = function() plugin:open_terminal() end,
    },
    {
      text = Icons.line("folder", _("New folder + task here...")),
      help_text = _("Make a folder on the machine, then say what to do in it — "
        .. "anything from research to building. Good when one job deserves its "
        .. "own place."),
      callback = function() plugin:start_project("general") end,
    },
    {
      text = Icons.line("folder", _("Working directory: where the AI works")),
      help_text = _("Choose the folder on that machine where the AI should work. "
        .. "This sets the starting directory. The AI can work in other allowed folders too."),
      sub_item_table_func = function() return plugin:workspace_items() end,
    },
    {
      text = Icons.line("read", _("Send files from the machine to this reader")),
      help_text = _("Browse the files on the machine (it opens at the "
        .. "working directory, /home/pi on this setup) and send one to "
        .. "this reader's storage — a book, a document, a folder as a "
        .. "zip. The file is written straight to storage, never through "
        .. "memory, and you are offered the book to read straight away."),
      callback = function() plugin:open_transfer() end,
    },
    {
      text = Icons.line("settings", _("Appearance")),
      help_text = _("Choose monochrome symbols or plain text controls."),
      sub_item_table_func = function() return plugin:appearance_items() end,
    },
    {
      text = _("AI settings"),
      sub_item_table_func = function() return plugin:ai_settings_items() end,
    },
    {
      text = _("Bridge settings"),
      sub_item_table_func = function() return plugin:bridge_settings_items() end,
    },
    {
      text = _("Web search settings"),
      help_text = _("Choose the backend (SearXNG, Tavily, Brave, Serper, Exa, "
        .. "Firecrawl, DuckDuckGo) and type its key here; the machine keeps the key."),
      callback = function() plugin:show_web_search_settings() end,
    },
    {
      text = _("Safety settings"),
      sub_item_table_func = function() return plugin:safety_settings_items() end,
    },
    {
      text = _("Remote machine"),
      help_text = _("What the bridge is, who it runs as, and how it is limited."),
      callback = function() plugin:show_remote_status() end,
    },
    {
      text = _("What the AI may do"),
      callback = function() plugin:show_tools() end,
    },
    {
      text = _("History from the bridge"),
      help_text = _("That machine's own record of what it was asked to do."),
      callback = function() plugin:show_remote_history() end,
    },
    {
      text = _("KOShell's own log"),
      callback = function() plugin:show_local_log() end,
    },
    {
      text = _("Saved sessions"),
      callback = function() plugin:show_sessions() end,
    },
    {
      text = _("About KOShell"),
      callback = function() plugin:show_about() end,
    },
  }
end

function Navigation.register(plugin, menu_items)
  menu_items.koshell_tools = nil
  menu_items.koshell = {
    text = _("KOShell"), sorting_hint = "tools",
    callback = function() plugin:open_app() end,
  }
end

function Navigation.session(plugin)
  if plugin._chat_new_chat then return nil end
  return plugin._chat_session or (plugin.current_session and plugin:current_session())
end

function Navigation.content_ui(ui)
  local content = {}
  for key, value in pairs(ui) do content[key] = value end
  content.width = math.max(1, ui.width - ui.scroll_gutter)
  return content
end

-- A transition may free the tapped native control. Finish routing its event
-- first, and discard repeated taps once that page is no longer current.
function Navigation.dispatch(plugin, ui, callback)
  return function()
    local owner = plugin._chat_page
    ui.UIManager:nextTick(function()
      if plugin._chat_page == owner then callback() end
    end)
  end
end

-- Full-width rows have one touch target. A nested toggle consumes its own tap.
function Navigation.row(ui, spec)
  local padding = ui.scale(spec.plain and 9 or 12)
  local border = 0
  local surface = spec.selected and ui.surface or ui.white
  local inside = ui.width - 2 * (padding + border)
  local trailing = spec.trailing
  local trailing_width = trailing and trailing:getSize().w
    or spec.value and math.min(ui.scale(130), math.floor(inside * 0.4)) or ui.scale(20)
  local label_width = math.max(1, inside - trailing_width - ui.pad_default)
  local labels = { align = "left",
    ui.block(spec.label, label_width, { size = spec.size or 17, bold = spec.bold,
      quiet = spec.enabled == false, background = surface, max_height = ui.scale(54) }),
  }
  if spec.meta and spec.meta ~= "" then
    labels[#labels + 1] = ui.VerticalSpan:new{ width = ui.scale(5) }
    labels[#labels + 1] = ui.text(spec.meta, { size = 12, quiet = true, width = label_width })
  end
  if spec.help and spec.help ~= "" then
    labels[#labels + 1] = ui.VerticalSpan:new{ width = ui.scale(5) }
    labels[#labels + 1] = ui.block(spec.help, label_width,
      { size = 13, quiet = true, background = surface, max_height = ui.scale(42) })
  end
  local left = ui.VerticalGroup:new(labels)
  if not trailing then
    trailing = ui.text(spec.value or "›", { size = spec.value and 13 or 22,
      quiet = true, width = trailing_width })
  end
  local height = math.max(ui.touch_height, left:getSize().h, trailing:getSize().h)
  local content = ui.HorizontalGroup:new{
    ui.CenterContainer:new{ dimen = ui.Geom:new{ w = label_width, h = height }, left },
    ui.HorizontalSpan:new{ width = ui.pad_default },
    ui.RightContainer:new{ dimen = ui.Geom:new{ w = trailing_width, h = height },
      ui.CenterContainer:new{ dimen = ui.Geom:new{ w = trailing_width, h = height }, trailing } },
  }
  local frame = ui.FrameContainer:new{
    width = ui.width, padding = padding, bordersize = border,
    color = ui.border_color or ui.outline, background = surface, radius = ui.scale(8), content,
  }
  local row = ui.InputContainer:new{ text = spec.label, callback = spec.action, frame }
  row.ges_events = { Activate = { ui.GestureRange:new{
    ges = "tap", range = function() return row.dimen end,
  } } }
  if spec.help and spec.help ~= "" then
    row.ges_events.ReadHelp = { ui.GestureRange:new{
      ges = "hold", range = function() return row.dimen end,
    } }
    row.onReadHelp = function()
      require("koshell.ui.viewer").show{ title = spec.label, text = spec.help }
      return true
    end
  end
  row.onActivate = function()
    if spec.action and spec.enabled ~= false then spec.action() end
    return true
  end
  return row
end

function Navigation.header(plugin, ui, spec)
  local App = require("koshell.ui.app")
  local gap = ui.pad_default
  local back_width = math.min(ui.scale(60), math.floor(ui.width / 4))
  local close_width = ui.touch_height
  local action_width = spec.action and ui.touch_height or 0
  local title_width = ui.width - back_width - close_width - action_width
  local title = ui.InputContainer:new{
    dimen = ui.Geom:new{ w = title_width, h = ui.touch_height }, vertical_align = "center",
    ui.text(spec.title, { font = ui.serif, size = 25, width = title_width }),
  }
  local controls = {
    Controls.button(ui, spec.back_label or _("Back"), spec.back,
      { width = back_width, size = 13, quiet = true, label_padding = ui.scale(4) }),
    title,
  }
  if spec.action then
    controls[#controls + 1] = Controls.button(ui, spec.action.label, spec.action.callback,
      { width = action_width, icon = spec.action.icon, icon_size = 20 })
  end
  controls[#controls + 1] = Controls.button(ui, _("Close"), spec.close or function() App.close(plugin) end,
    { width = close_width, icon = "close", icon_size = 18 })
  return ui.FrameContainer:new{
    padding = 0, padding_bottom = gap, bordersize = 0,
    ui.HorizontalGroup:new(controls),
  }
end

function Navigation.page(plugin, ui, spec)
  local App = require("koshell.ui.app")
  plugin._navigation_positions = plugin._navigation_positions or {}
  App.close(plugin, { transition = true })
  App.bind(plugin)
  plugin._shell_closed = false
  local gap = ui.scale(8)
  local page
  local function go_back()
    if page then page._close_reason = "back" end
    spec.back()
  end
  local header = Navigation.header(plugin, ui, {
    title = spec.title, back_label = spec.back_label,
    back = Navigation.dispatch(plugin, ui, go_back),
    action = spec.header_action,
  })
  local notice_height = ui.scale(42)
  local notice = ui.FrameContainer:new{
    width = ui.width, height = notice_height, padding = 0, bordersize = 0,
    ui.block(plugin._ui_notice or "", ui.width, { size = 13, max_height = notice_height }),
  }
  local footer = ui.VerticalGroup:new(spec.footer or {})
  local rows = { align = "left" }
  for _, row in ipairs(spec.rows) do
    rows[#rows + 1] = row
    rows[#rows + 1] = ui.VerticalSpan:new{ width = gap }
  end
  local scroll = ui.ScrollableContainer:new{
    ui.VerticalGroup:new(rows), dimen = ui.Geom:new{
      w = ui.width, h = math.max(1, ui.Screen:getHeight() - 2 * ui.margin_page
        - header:getSize().h - footer:getSize().h - notice_height),
    },
  }
  page = ui.page({ header, scroll, footer, notice }, scroll)
  page.set_notice = function(_, text)
    if page._notice == text then return end
    page._notice = text
    local old = notice[1]
    notice[1] = ui.block(text, ui.width, { size = 13, max_height = notice_height })
    if old and old.free then old:free() end
    require("koshell.ui.refresh").request(page, notice.dimen)
  end
  scroll.show_parent = page
  local held_offset = plugin._navigation_positions[spec.key] or 0
  page.key_events.GoBack = { { "Back" } }
  page.key_events.Exit = { { "Esc" }, { "Ctrl", "W" } }
  page.onGoBack = function() go_back() return true end
  page._before_close = function()
    plugin._navigation_positions[spec.key] = scroll._scroll_offset_y or 0
  end
  page.onCloseWidget = function(widget)
    if plugin._chat_page == widget then
      plugin._chat_page, plugin._chat_scroll, plugin._chat_composer = nil, nil, nil
      plugin._chat_mode = nil
    end
    if widget.free then widget:free() end
    if spec.on_close then spec.on_close(widget._close_reason or "close") end
  end
  plugin._chat_page, plugin._chat_scroll = page, scroll
  plugin._chat_mode = spec.mode or "menu"
  plugin._ui_route = spec.route or spec.back
  ui.UIManager:show(page)
  require("koshell.ui.refresh").page(plugin, page)
  -- Native initState resets offsets on the first paint. Initialize before
  -- restoring a held position, and clamp it when a category became shorter.
  scroll:initState()
  scroll._scroll_offset_y = math.max(0, math.min(held_offset,
    scroll._max_scroll_offset_y or 0))
  if scroll._updateScrollBars then scroll:_updateScrollBars() end
  return true
end

function Navigation.show(plugin, ui, section)
  local App = require("koshell.ui.app")
  local content_ui = Navigation.content_ui(ui)
  local session = Navigation.session(plugin)
  local function dispatch(fn)
    return Navigation.dispatch(plugin, ui, fn)
  end
  local function action(label, help, method, menu)
    return Navigation.row(content_ui, {
      label = label, help = help,
      action = dispatch(function()
        if menu then plugin:show_items_menu(label, plugin[method](plugin))
        else plugin[method](plugin) end
      end),
    })
  end
  local rows, title, footer = {}, _("KOShell"), nil
  if section == "tools" then
    title = _("Tools")
    local target = Settings.run_target(Settings.values())
    rows = {
      Navigation.row(content_ui, {
        label = _("Commands run on"),
        value = target == "chat" and _("Chat & web") or target == "device" and _("This reader") or target == "bridge" and _("Computer") or _("Both"),
        action = dispatch(function() App.show_destination(plugin) end),
      }),
      action(_("Browse & transfer files"), _("Bring books and documents from your computer to this reader."), "open_transfer"),
      action(_("Terminal"), _("Run a command yourself and read its output."), "open_terminal"),
      action(_("Working folder"), _("Choose where KOShell works on the selected machine."), "workspace_items", true),
      Navigation.row(content_ui, { label = _("New project"), help = _("Give a new task its own folder."),
        action = dispatch(function() plugin:start_project("general") end) }),
      action(_("Available tools"), _("See what KOShell can do with the current permissions."), "show_tools"),
    }
    if plugin.ui and plugin.ui.document and plugin.ui.highlight then
      rows[#rows + 1] = Navigation.row(content_ui, { label = _("Ask about selected text"),
        help = _("Use the current book selection as context."),
        action = dispatch(function() plugin:choose_selection_action(plugin.ui.highlight) end) })
    end
  elseif section == "help" then
    title = _("Help & diagnostics")
    rows = {
      action(_("Commands & shortcuts"), _("Find a command and tap it instead of typing."), "show_commands"),
      action(_("Connection & machine"), _("Check the bridge connection and the computer it reaches."), "show_remote_status"),
      action(_("Recent work on the computer"), _("Read the bridge's history of commands and changes."), "show_remote_history"),
      action(_("Plugin log"), _("View recent messages when something goes wrong."), "show_local_log"),
      action(_("About KOShell"), _("Connections, storage and how KOShell works."), "show_about"),
    }
  else
    title = _("Chats")
    rows = {}
    if session then
      rows[#rows + 1] = Navigation.row(content_ui, {
      label = Util.one_line(session.title or session.prompt or _("Current conversation"), 70),
        value = _("Current"), plain = true, selected = true, size = 16,
        action = dispatch(function() App.show(plugin, session, {}) end),
      })
    end
    rows[#rows + 1] = ui.FrameContainer:new{
      padding = 0, padding_top = ui.scale(12), padding_left = ui.scale(9), bordersize = 0,
      ui.text(_("Recent chats"), { size = 12, bold = true, quiet = true }),
    }
    local records = Sessions.list()
    if #records == 0 then
      rows[#rows + 1] = ui.block(_("Your conversations will appear here."), content_ui.width,
        { size = 14, quiet = true, max_height = ui.scale(44) })
    end
    for index = 1, math.min(#records, 15) do
      local record = records[index]
      -- list() already reads a bounded metadata header. Use only the fields
      -- it returned; opening this drawer never reads a transcript for a preview.
      local started = type(record.started) == "string" and record.started:sub(1, 16) or ""
      local answer = type(record.answer) == "string" and Util.one_line(record.answer, 94) or ""
      rows[#rows + 1] = Navigation.row(content_ui, {
        label = Util.one_line(record.title or _("Conversation"), 70), plain = true, size = 16,
        meta = started, help = answer,
        action = dispatch(function()
          if plugin.open_saved_chat then plugin:open_saved_chat(record)
          else plugin:show_sessions() end
        end),
      })
    end
    local width = math.floor((ui.width - ui.pad_small) / 2)
    footer = {
      ui.HorizontalGroup:new{
        Controls.button(ui, _("Tools"), dispatch(function() App.show_menu(plugin, "tools") end),
          { width = width, size = 14, subtle = true }),
        ui.HorizontalSpan:new{ width = ui.pad_small },
        Controls.button(ui, _("Settings"), dispatch(function() App.show_switches(plugin) end),
          { width = width, size = 14, subtle = true }),
      },
      ui.HorizontalGroup:new{
        Controls.button(ui, _("All chats · Search"), dispatch(function() plugin:show_sessions() end),
          { width = width, size = 14, quiet = true }),
        ui.HorizontalSpan:new{ width = ui.pad_small },
        Controls.button(ui, _("Help"), dispatch(function() App.show_menu(plugin, "help") end),
          { width = width, size = 14, quiet = true }),
      },
    }
    if session then
      rows[#rows + 1] = action(_("Full chat"), _("Read all messages, actions and results."), "show_transcript")
      rows[#rows + 1] = Navigation.row(content_ui, { label = _("Export chat"),
        help = _("Save the conversation as a text file on this reader."),
        action = dispatch(function() plugin:export_current_chat() end) })
    end
  end
  return Navigation.page(plugin, ui, {
    key = "menu:" .. tostring(section or "home"), title = title, rows = rows, footer = footer,
    header_action = not section and { label = _("New chat"), icon = "edit",
      callback = dispatch(function() App.new_chat(plugin) end) } or nil,
    route = function() App.show_menu(plugin, section) end,
    back_label = section and _("Back") or _("Chat"),
    back = function()
      if section then App.show_menu(plugin) else App.show(plugin, Navigation.session(plugin), {}) end
    end,
  })
end

return Navigation
