--[[--
The window: KOShell as one app, not a menu tree.

A persistent chat window with a narrow header, a reading canvas and an embedded
native text field. Workspace owns its lifecycle; Composer owns the keyboard.
Live updates replace the viewport without replacing its input or window-stack
entry. Settings use the same normal-window layer so their inputs remain visible.

The visual pieces are built from native containers and text widgets with shared
spacing, restrained grayscale surfaces and fixed touch targets. Widgets load
lazily, after KOReader has initialized its screen and fonts.
]]

local Chat = require("koshell.ui.chat")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Markdown = require("koshell.ui.markdown")
local _ = require("gettext")

local App = {}

function App.bind(plugin)
  App._active_plugin = plugin
  plugin._shell_enabled = true
end

function App.active() return App._active_plugin end
function App.context() return App._active_plugin or App._plugin_context end

function App.notice(plugin, opts)
  plugin = plugin or App.context()
  opts = type(opts) == "table" and opts or { text = opts }
  if plugin and (plugin._shell_enabled or plugin._initialized_as_shell) then
    plugin._ui_notice = tostring(opts.text or "")
    local page = plugin._chat_page
    if page and page.set_notice then page:set_notice(plugin._ui_notice) end
    return page
  end
  require("ui/uimanager"):show(require("ui/widget/infomessage"):new(opts))
end

--- How close to the very bottom counts as "still following" a live run. A
--- little slop so a nudged scroll does not flip state on one tick.
App.FOLLOW_SLOP = 16
App.REFRESH_INTERVAL = 2

--- Was the reader down at the newest when this offset was read? max<=0 (a flow
--- too short to scroll) always counts as following.
--- Pure, so the follow-or-hold decision is testable without a live widget.
function App._following_at(offset, max)
  max = tonumber(max) or 0
  offset = tonumber(offset) or 0
  return max <= 0 or offset >= max - App.FOLLOW_SLOP
end

--- The offset the freshly rebuilt window should land on: the bottom when
--- following, otherwise the reader's held place clamped to the newest content
--- (the run may have grown the flow since they scrolled).
--- Pure, so the rebuild target is testable too.
function App._follow_target(following, held_offset, max)
  max = math.max(0, tonumber(max) or 0)
  if following then return max end
  held_offset = tonumber(held_offset) or 0
  return math.max(0, math.min(held_offset, max))
end

--- A bounded transcript can change without growing. Include its revision and
--- newest entry, as well as the live fields the window actually displays.
function App._stamp(session)
  local transcript = session.transcript or {}
  local last = transcript[#transcript] or {}
  local usage = session.usage or {}
  local fields = {
    #transcript, session.transcript_version or 0, last.kind or "", last.text or "",
    session.status_text or "", session.status_plain or "", session.status_phase or "",
    session.state or "", session.round or 0, session.job and session.job.id or "",
    session.interrupted and "parked" or "", session.cancelled and "cancelled" or "",
    usage.prompt or 0, usage.completion or 0, usage.turns or 0, usage.cost or 0,
    session.title or "", session.prompt or "",
  }
  for index, value in ipairs(fields) do
    value = tostring(value)
    fields[index] = #value .. ":" .. value
  end
  return table.concat(fields)
end

local function clock(opts)
  return opts and opts.now and opts.now() or os.time()
end

local function cancel_refresh(plugin)
  local pending = plugin._chat_refresh_pending
  plugin._chat_refresh_pending = nil
  if pending then
    pcall(function() require("ui/uimanager"):unschedule(pending) end)
  end
end

local function stop_watching(plugin)
  cancel_refresh(plugin)
  plugin._chat_overlay = nil
  local session = plugin._chat_session
  -- Restore an existing watcher only when this window still owns the hook.
  if session and session.on_update == plugin._chat_watch_handler then
    session.on_update = plugin._chat_previous_update
  end
  plugin._chat_session = nil
  plugin._chat_watch_handler = nil
  plugin._chat_previous_update = nil
end

--- Lazily required, so a build without the widgets degrades to the menus
--- instead of failing. A failure is logged, never swallowed: a silent nil here
--- is what made "the live window never opens, it falls back to the activity
--- list" invisible for a whole session.
---
--- The real trap: KOReader loads plugins *early*, before CanvasContext/bidi
--- finish setting up, so a widget touched at plugin-load time fails (e.g.
--- textwidget needs CanvasContext:isKindle()). On this LuaJIT a failed load
--- leaves a NON-TABLE sentinel (a stray number) in package.loaded, which is
--- truthy enough that every later pcall(require) returns the stale error and
--- the module never loads again — so the live window could never build and
--- silently fell back to the activity list. Fix: when a require fails in a
--- live KOReader, drop every poisoned ui/* entry (only the non-table sentinels
--- are dropped; a real module is a table and is left alone) and retry once.
local function clear_poisoned_ui_modules()
  local cleared = 0
  for key, value in pairs(package.loaded) do
    if type(value) == "number" and tostring(key):find("^ui/") then
      package.loaded[key] = nil
      cleared = cleared + 1
    end
  end
  return cleared
end

local function require_widget(path)
  local ok, value = pcall(require, path)
  if ok then return value end
  -- Retry, only when a screen/device is present (i.e. a live KOReader). The
  -- poisoning cascades (textwidget -> font -> fontlist), so clearing one layer
  -- can expose the next; clear-and-retry a few times until it either loads or
  -- stops clearing anything.
  local live = false
  pcall(function()
    local Device = require("device")
    live = Device ~= nil and Device.screen ~= nil
  end)
  if live then
    for _ = 1, 4 do
      if clear_poisoned_ui_modules() == 0 then break end
      local ok2, value2 = pcall(require, path)
      if ok2 then return value2 end
      value = value2
    end
  end
  pcall(function()
    local Log = require("koshell.core.logger")
    Log.warn("koshell: could not load widget " .. tostring(path) .. ": "
      .. tostring(value))
  end)
  return nil
end

--- Every boolean setting in Settings.defaults, as a switch in the sheet. The
--- categories cover these plus the values and choices below.
App.SWITCHES = {
  { key = "no_context_compaction", label = "Keep the whole conversation",
    help = "Nothing is dropped on its own. Your request and the newest turns survive any trim." },
  { key = "long_run", label = "Long-run mode",
    help = "For jobs you leave working: more rounds, fewer stops to ask." },
  { key = "plan_mode", label = "Plan mode",
    help = "It may look and read, but not change anything." },
  { key = "show_progress_popups", label = "Detailed progress",
    help = "Show the current command below the task status in KOShell." },
  { key = "keep_awake_while_running", label = "Keep awake while working",
    help = "Long-run jobs hold the reader's sleep timer off." },
  { key = "hold_cover_while_running", label = "Ignore the cover while working",
    help = "Closing the cover cannot sleep the reader mid-request." },
  { key = "confirm_commands", label = "Ask before every command",
    help = "On by default. This is the dialog that shows the exact command line." },
  { key = "confirm_writes", label = "Ask before file changes",
    help = "Every write and edit waits for your tap." },
  { key = "confirm_reads", label = "Ask before reading files and the web",
    help = "Off by default: reading changes nothing, so it does not interrupt you." },
  { key = "allow_writes", label = "Let it change files",
    help = "Off means the AI cannot write or edit anything, and the write tools are not even offered to it." },
  { key = "allow_remove", label = "Let it delete files",
    help = "Off by default, and it always asks first even when on." },
  { key = "allow_sudo", label = "Let it use sudo",
    help = "Off by default. The bridge refuses sudo unless its own policy allows it too." },
  { key = "allow_network_commands", label = "Let it run network commands",
    help = "curl, wget, ssh and the like. Off also takes the web tools away, since they need network access on the bridge." },
  { key = "allow_web", label = "Web search",
    help = "Let it search the web and read pages, through the bridge." },
  { key = "allow_device_commands", label = "Let it run commands on this reader",
    help = "On by default. A build on the reader can fill its flash or heat it; with this off, This reader and Both cannot run a command there." },
  { key = "preflight_connection", label = "Check the connection before starting",
    help = "A quick TCP probe before the first AI request, so a dead network fails in seconds, not after a long timeout." },
  { key = "parallel_tool_calls", label = "Several commands in one answer",
    help = "On for providers that handle batches cleanly; off is best where batched answers drop arguments." },
  { key = "long_auto_reads", label = "Long-run: let read-only steps run",
    help = "On by default in long-run mode: looking around runs without asking, since nobody is there to answer." },
  { key = "long_auto_writes", label = "Long-run: let file changes run",
    help = "Off by default: commands and edits that change the machine still wait for you." },
  { key = "open_live_window", label = "Open the live window when a task starts",
    help = "Open the conversation when starting a task. Results stay in the chat." },
  { key = "save_sessions_remote", label = "Keep the saved sessions on the machine",
    help = "Finished sessions are stored behind the bridge and re-read from there, so this reader never decodes a transcript for you." },
  { key = "save_sessions", label = "Keep a record of finished sessions",
    help = "Saved next to KOReader's settings, so you can read what was done later." },
  { key = "debug", label = "Debug logging",
    help = "Adds KOShell's own lines to KOReader's log." },
}

--- The numeric settings, as tappable rows that open a spin dialog. `min`,
--- `max`, `step` and `hold_step` are the dialog's own, `default` its own
--- default, and `fmt` paints the value on the sheet.
App.NUMBERS = {
  { key = "max_rounds", label = "Rounds of tool use",
    help = "How many think-and-act rounds before it must answer with what it has.",
    min = 1, max = 1000, step = 1, hold_step = 5, default = 12 },
  { key = "temperature", label = "Temperature",
    help = "Lower is more careful. 0.2 suits work on a machine.",
    min = 0, max = 200, step = 5, hold_step = 25, default = 20,
    fmt = function(v) return string.format("%.2f", (v or 0) / 100) end },
  { key = "request_timeout", label = "AI request timeout",
    help = "How long one AI request may run before the session retries and reports.",
    min = 10, max = 600, step = 10, hold_step = 60, default = 180,
    fmt = function(v) return (v or 0) .. "s" end },
  { key = "job_wait_seconds", label = "Wait for one command",
    help = "A command still running after this comes back with its job id, so it is not lost.",
    min = 10, max = 900, step = 10, hold_step = 60, default = 120,
    fmt = function(v) return (v or 0) .. "s" end },
  { key = "poll_seconds", label = "How often to check a running command",
    help = "Seconds between checks while a command is running.",
    min = 1, max = 30, step = 1, hold_step = 5, default = 1 },
  { key = "max_result_chars", label = "Answer size limit",
    help = "How much of one tool answer is kept in the conversation. Anything cut is marked as cut.",
    min = 1000, max = 100000, step = 1000, hold_step = 10000, default = 12000 },
  { key = "max_context_bytes", label = "Conversation size limit",
    help = "Older turns are dropped to make room once the conversation is this big.",
    min = 16384, max = 4194304, step = 16384, hold_step = 65536, default = 524288 },
  { key = "long_max_rounds", label = "Long-run rounds limit",
    help = "How many rounds one long-run task may use. 150 is a solid working session.",
    min = 25, max = 1000, step = 25, hold_step = 50, default = 200 },
  { key = "device_command_timeout", label = "Device command timeout",
    help = "How long one command on this reader may run before KOShell stops it.",
    min = 30, max = 86400, step = 60, hold_step = 600, default = 900,
    fmt = function(v) return (v or 0) .. "s" end },
  { key = "search_max_results", label = "Web results per search",
    help = "How many results one web search brings back.",
    min = 1, max = 20, step = 1, hold_step = 5, default = 8 },
}

--- The text settings, as tappable rows that open a text field. `secret` masks
--- the value on the sheet; `hint` is what the field suggests.
App.TEXTS = {
  { key = "bridge_url", label = "Bridge address",
    help = "The URL of the machine. Set up with setup_pi.sh on that machine.",
    hint = "http://host:8788" },
  { key = "bridge_ca_file", label = "Bridge CA certificate",
    help = "Optional path to the private CA PEM file on this reader. Leave empty to use the bundled authorities." },
  { key = "bridge_token", label = "Bridge token", secret = true,
    help = "The shared secret from the bridge. Without it the bridge refuses every request." },
  { key = "model", label = "Model",
    help = "The model id. Empty means the provider's own default." },
  { key = "api_key", label = "API key", secret = true,
    help = "Paste or type the key for this provider. It stays hidden until you choose Show." },
  { key = "base_url", label = "Endpoint",
    help = "Only needed for a proxy, a mirror or your own server." },
  { key = "cloudflare_account_id", label = "Cloudflare account id",
    help = "Only for Cloudflare Workers AI: the account id goes in its endpoint path." },
  { key = "backup_base_url", label = "Backup endpoint",
    help = "The backup provider's endpoint, when it is not its own default." },
  { key = "backup_model", label = "Backup model",
    help = "The backup provider's model. Empty means its own default." },
  { key = "search_api_key", label = "Search API key", secret = true,
    help = "For the selected search backend. Automatic can use a Tavily key; DuckDuckGo needs none." },
  { key = "search_searxng_url", label = "SearXNG address",
    help = "An address this reader can reach, for example http://raspberrypi.local:8888." },
  { key = "work_dir", label = "Working directory on the machine",
    help = "Where work happens by default on the machine behind the bridge." },
  { key = "device_work_dir", label = "Working directory on this reader",
    help = "Where a device command starts; empty means beside KOReader's settings." },
  { key = "transfer_dir", label = "Where sent files are saved",
    help = "Empty means KOReader's own download folder." },
}

--- The choice settings, as segmented groups. The reader's Run target
--- ("Commands run on") is its own group above; these are the rest of the
--- choices the plugin has.
App.CHOICES = {
  { key = "icon_style", label = "Icons",
    help = "What KOShell's glyphs look like on this reader.",
    options = {
      { id = "symbols", label = "Symbols" },
      { id = "plain", label = "Plain" },
    } },
  { key = "reasoning_effort", label = "Reasoning effort",
    help = "How hard a reasoning model thinks. Only sent when set.",
    options = {
      { id = "", label = "Default" },
      { id = "high", label = "High" },
      { id = "xhigh", label = "Extra high" },
      { id = "medium", label = "Medium" },
      { id = "low", label = "Low" },
      { id = "max", label = "Max" },
      { id = "none", label = "Off" },
    } },
  { key = "search_provider", label = "Web search backend",
    help = "Automatic uses computer search when configured, otherwise this reader. DuckDuckGo needs no key.",
    options = {
      { id = "auto", label = "Automatic" },
      { id = "none", label = "Off" },
      { id = "tavily", label = "Tavily" },
      { id = "exa", label = "Exa" },
      { id = "brave", label = "Brave" },
      { id = "serper", label = "Serper" },
      { id = "firecrawl", label = "Firecrawl" },
      { id = "searxng", label = "SearXNG" },
      { id = "duckduckgo", label = "DuckDuckGo" },
    } },
}

--- Build the shared widget kit, or nil when this build has no screen.
local function build_ui(opts)
  opts = opts or {}
  local Device = require_widget("device")
  local Screen = Device and Device.screen
  local Blitbuffer = require_widget("ffi/blitbuffer")
  local FrameContainer = require_widget("ui/widget/container/framecontainer")
  local HorizontalGroup = require_widget("ui/widget/horizontalgroup")
  local RightContainer = require_widget("ui/widget/container/rightcontainer")
  -- RightContainer positions its child inside self.dimen and its paintTo indexes
  -- that dimen directly, so a RightContainer built with only `width` (no dimen)
  -- raises during layout. A raise inside a HorizontalGroup:getSize leaves that
  -- group's cached size set but its _offsets half-filled, and the next paint
  -- then dies at horizontalgroup.lua:51 "attempt to index a nil value" — this is
  -- exactly the crash a reader saw. Every RightContainer needs a real Geom.
  local Geom = require_widget("ui/geometry")
  -- The scroll container moved between KOReader versions: newer trees keep it
  -- at ui/widget/container/scrollablecontainer, some labels point at
  -- ui/widget/scrollablecontainer. Try the real file first, then the old
  -- spelling, so the live window builds on either. (Getting this wrong is what
  -- made the window silently fall back to the activity list for a whole
  -- release — build_ui returned nil and nothing said why.)
  local ScrollableContainer = require_widget("ui/widget/container/scrollablecontainer")
    or require_widget("ui/widget/scrollablecontainer")
  local Size = require_widget("ui/size")
  local TextWidget = require_widget("ui/widget/textwidget")
  local TextBoxWidget = require_widget("ui/widget/textboxwidget")
  local Font = require_widget("ui/font")
  local InputContainer = require_widget("ui/widget/container/inputcontainer")
  local GestureRange = require_widget("ui/gesturerange")
  local UIManager = require_widget("ui/uimanager")
  local VerticalGroup = require_widget("ui/widget/verticalgroup")
  local Button = require_widget("ui/widget/button")
  local CenterContainer = require_widget("ui/widget/container/centercontainer")
  local HorizontalSpan = require_widget("ui/widget/horizontalspan")
  local VerticalSpan = require_widget("ui/widget/verticalspan")
  local InputText = require_widget("ui/widget/inputtext")
  if not (FrameContainer and ScrollableContainer and Size and TextWidget
      and TextBoxWidget and Font and InputContainer and GestureRange and Geom
      and Button and HorizontalGroup and RightContainer and CenterContainer
      and HorizontalSpan and VerticalSpan and InputText
      and UIManager and VerticalGroup and Screen) then
    return nil
  end
  local function scale(value)
    return Screen.scaleBySize and Screen:scaleBySize(value) or value
  end
  local serif, serif_bold = require("koshell.ui.typography").install(Font)
  local inset = math.min(scale(18), math.floor(Screen:getWidth() / 16))
  return {
    Screen = Screen,
    Device = Device,
    FrameContainer = FrameContainer,
    HorizontalGroup = HorizontalGroup,
    RightContainer = RightContainer,
    CenterContainer = CenterContainer,
    HorizontalSpan = HorizontalSpan,
    VerticalSpan = VerticalSpan,
    InputText = InputText,
    Geom = Geom,
    ScrollableContainer = ScrollableContainer,
    TextWidget = TextWidget,
    TextBoxWidget = TextBoxWidget,
    Font = Font,
    serif = serif,
    serif_bold = serif_bold,
    InputContainer = InputContainer,
    GestureRange = GestureRange,
    Button = Button,
    UIManager = UIManager,
    VerticalGroup = VerticalGroup,
    viewer = opts.viewer or require("koshell.ui.viewer"),
    black = Blitbuffer and Blitbuffer.COLOR_BLACK or 0,
    white = Blitbuffer and Blitbuffer.COLOR_WHITE or 15,
    surface = Blitbuffer and (Blitbuffer.COLOR_GRAY_E or Blitbuffer.COLOR_LIGHT_GRAY) or 14,
    outline = Blitbuffer and Blitbuffer.COLOR_DARK_GRAY or 7,
    border_color = Blitbuffer and (Blitbuffer.COLOR_GRAY_B or Blitbuffer.COLOR_DARK_GRAY) or 11,
    ink_muted = Blitbuffer and (Blitbuffer.COLOR_GRAY_5 or Blitbuffer.COLOR_DARK_GRAY) or 5,
    scale = scale,
    radius_card = scale(12),
    radius_pill = scale(8),
    pad_default = scale(10),
    pad_small = scale(6),
    margin_small = (Size.margin and Size.margin.small) or 2,
    margin_page = inset,
    border_thin = (Size.border and Size.border.thin) or 1,
    scroll_gutter = ScrollableContainer.getScrollbarWidth
      and ScrollableContainer:getScrollbarWidth() or 18,
    touch_height = scale(44),
    text_height_limit = math.max(40, math.floor(Screen:getHeight() / 2)),
    width = Screen:getWidth() - inset * 2,
  }
end

--- ------------------------------------------------------------ the pieces

-- KOReader's VerticalGroup defaults to centering each child's measured size.
-- A frame's paint width can be larger than that size, so centering would shift
-- full-width backgrounds beyond the right edge. Keep the app's flow aligned.
local function left_group(ui, rows)
  rows.align = "left"
  return ui.VerticalGroup:new(rows)
end

--- Font names are not font objects. Resolve them here, and constrain every
--- label to the available width so a long translation cannot overflow.
local function text_widget(ui, text, opts)
  opts = opts or {}
  return ui.TextWidget:new{
    text = tostring(text or ""),
    face = ui.Font:getFace(opts.font or "cfont", opts.size),
    bold = opts.bold or false,
    fgcolor = opts.quiet and ui.ink_muted or ui.black,
    max_width = opts.width or ui.width,
  }
end

local function text_block(ui, text, width, opts)
  opts = opts or {}
  local block = ui.TextBoxWidget:new{
    text = tostring(text or ""),
    face = ui.Font:getFace(opts.font or "cfont", opts.size),
    bold = opts.bold or false,
    fgcolor = opts.quiet and ui.ink_muted or ui.black,
    bgcolor = opts.background or ui.white,
    width = math.max(1, width),
    alignment = opts.align or "left",
    justified = false,
    auto_para_direction = true,
    -- TextBoxWidget allocates a bitmap for its whole height at construction.
    -- A newline-heavy message must not allocate an enormous off-screen buffer.
    height = opts.max_height or ui.text_height_limit,
    height_adjust = true,
    height_overflow_show_ellipsis = true,
  }
  if opts.disclosure and block.line_with_ellipsis then
    return left_group(ui, {
      block, text_widget(ui, _("Tap to read the full message"),
        { font = "smallinfofont", width = width }),
    })
  end
  return block
end

local function page_widget(ui, plugin, rows, scroll)
  local page = ui.InputContainer:new{
    dimen = ui.Geom:new{ w = ui.Screen:getWidth(), h = ui.Screen:getHeight() },
    key_events = { Exit = { { "Back" }, { "Esc" }, { "Ctrl", "W" } } },
    cropping_widget = scroll,
    covers_fullscreen = true,
    -- A full-screen view is a normal window. Marking it modal hides normal
    -- InputDialogs/Menus UNDER it while their modal keyboard stays above it.
    -- This produced invisible typing and an inaccessible Cancel button.
    modal = false,
    ui.FrameContainer:new{
      width = ui.Screen:getWidth(), height = ui.Screen:getHeight(),
      background = ui.white, radius = 0, bordersize = 0,
      padding = ui.margin_page,
      left_group(ui, rows),
    },
  }
  page.onExit = function() App.close(plugin) return true end
  page.onClose = page.onExit
  page.propagateEvent = function(widget, event)
    -- CloseWidget propagates to children before the page hook. Unregister the
    -- keyboard and keep the draft BEFORE InputText frees its native buffer.
    if event.handler == "onCloseWidget" and widget._before_close then
      widget:_before_close()
    end
    -- Native InputText consumes otherwise-unhandled keys on SDL/external
    -- keyboards. Window shortcuts must run before that child sees the event.
    if event.handler == "onKeyPress" or event.handler == "onKeyRepeat" then
      local key = event.args[1]
      if type(key) == "table" and key.match then
        for _, name in ipairs({ "SendMessage", "NewChat", "ToggleFocus", "GoBack", "Exit" }) do
          for _, sequence in ipairs(widget.key_events[name] or {}) do
            if key:match(sequence) and widget["on" .. name] then
              return widget["on" .. name](widget)
            end
          end
        end
      end
    end
    return ui.InputContainer.propagateEvent(widget, event)
  end
  return page
end

--- A rounded control with a plain label — the only kind of button the window
--- has. Text, not icons: quiet rows, the way a desktop chat keeps its tools.
local function pill_button(ui, text, callback, opts)
  opts = opts or {}
  return ui.Button:new{
    text = text,
    callback = callback,
    radius = opts.radius or ui.radius_pill,
    bordersize = ui.border_thin,
    padding_h = ui.pad_default,
    padding_v = opts.big and ui.pad_default or ui.pad_small,
    height = ui.touch_height,
    avoid_text_truncation = false,
    background = ui.white,
    text_font_face = "cfont",
    text_font_bold = opts.bold and true or false,
    width = opts.width,
    align = opts.align,
    -- A checked button gets KOReader's own checkmark, so the chosen place is
    -- visible without relying on color (e-ink has none to spare).
    checked_func = opts.checked and function() return true end or nil,
  }
end

--- One turn, desktop-shaped: the reader's words in a card on the right;
--- KOShell's answer as plain text under its name (no bubble around an
--- assistant — that is the desktop look); the work between turns in small
--- bordered cards; notes as quiet lines. A tap opens the full text.
local function turn_widget(spec, ui)
  local built
  if spec.kind == "you" then
    local max_width = math.floor(ui.width * 0.85)
    local bubble_width = max_width
    if not spec.body:find("\n", 1, true) then
      local measure = text_widget(ui, spec.body, { size = 17, width = max_width - 2 * ui.pad_default })
      bubble_width = math.min(max_width, measure:getSize().w + 2 * ui.pad_default)
      measure:free()
    end
    local bubble = ui.FrameContainer:new{
      radius = ui.scale(14),
      bordersize = 0,
      color = ui.black,
      background = ui.surface,
      padding = ui.pad_default,
      text_block(ui, spec.body, bubble_width
        - 2 * ui.pad_default, { disclosure = true, size = 17, background = ui.surface }),
    }
    built = ui.FrameContainer:new{
      width = ui.width,
      bordersize = 0, padding = 0, padding_bottom = ui.pad_default,
      ui.RightContainer:new{
        dimen = ui.Geom:new{ w = ui.width, h = bubble:getSize().h },
        bubble,
      },
    }
  elseif spec.kind == "answer" then
    local rows = {}
    if spec.name and spec.name ~= "KOSHELL" and spec.name ~= "KOShell" then
      rows[#rows + 1] = text_widget(ui, spec.name == "KOSHELL" and "KOShell" or spec.name,
        { font = "smallinfofont", size = 13, bold = true, quiet = true })
    end
    rows[#rows + 1] = Markdown.widget(ui, spec.body, ui.width - 2 * ui.pad_small)
    local Controls = require("koshell.ui.controls")
    local copy = Controls.button(ui, _("Copy"), function()
      local copied = require("koshell.ui.panels").copy(spec.body)
      App.notice(App.context(), { text = copied and _("Copied.") or _("Clipboard unavailable.") })
    end, { width = ui.scale(56), height = ui.scale(32), size = 12, quiet = true })
    local actions = { copy }
    rows[#rows + 1] = ui.HorizontalGroup:new(actions)
    built = ui.FrameContainer:new{
      width = ui.width,
      bordersize = 0,
      padding = ui.pad_small,
      padding_bottom = ui.scale(16),
      left_group(ui, rows),
    }
  elseif spec.kind == "note" then
    built = ui.FrameContainer:new{
      width = ui.width,
      bordersize = 0,
      padding = ui.pad_small,
      text_block(ui, spec.body, ui.width - 2 * ui.pad_small,
        { font = "smallinfofont", disclosure = true }),
    }
  else
    -- Work stays compact, with a quiet monospace line instead of another card.
    local is_error = spec.kind == "error"
    local pieces = {}
    if spec.name then
      pieces[#pieces + 1] = text_widget(ui, spec.name,
        { font = "smallinfofont", size = 13, quiet = not is_error })
    end
    local body_text = tostring(spec.body or "")
    -- Tool/command lines already read "run_shell: ls ~/notes -- you approved it";
    -- show them monospace behind a prompt so a command is visually a command.
    local prompt = is_error and "! " or "> "
    pieces[#pieces + 1] = text_block(ui, prompt .. Util.one_line(body_text, 400),
      ui.width - 2 * (ui.pad_default + ui.border_thin),
      { font = spec.kind == "tool" and "scfont" or "smallinfofont",
        size = 15, quiet = not is_error, max_height = ui.touch_height * 2 })
    local card = ui.FrameContainer:new{
      radius = ui.radius_card,
      bordersize = 0,
      color = ui.black,
      background = ui.white,
      padding = ui.pad_default,
      left_group(ui, pieces),
    }
    built = ui.FrameContainer:new{
      width = ui.width,
      bordersize = 0, padding = 0, padding_bottom = ui.pad_default,
      card,
    }
  end
  -- FrameContainer has no gesture dispatcher: an onTap field there is inert.
  local tappable = ui.InputContainer:new{ built }
  tappable.ges_events = {
    OpenText = { ui.GestureRange:new{
      ges = "tap", range = function() return tappable.dimen end,
    } },
  }
  tappable.onOpenText = function()
    ui.viewer.show{
      title = spec.name == nil and "KOShell" or spec.name,
      text = spec.body,
      monospace = spec.kind == "tool",
    }
    return true
  end
  return tappable
end

--- ------------------------------------------------------------ the screen

--- Show the window for a session — or the welcome page when there is none.
--- Returns true when a screen was actually put on.
function App.new_chat(plugin, opts)
  opts = opts or {}
  if plugin.reset_chat then plugin:reset_chat() end
  local previous = plugin._chat_page
  if previous then
    previous._close_reason = "replace"
    if previous._before_close then previous:_before_close() end
  end
  plugin._chat_new_chat = true
  plugin._chat_draft = opts.draft or ""
  plugin._chat_images, plugin._chat_attachments = nil, nil
  plugin._chat_context, plugin._chat_context_edit = nil, nil
  plugin._chat_context_open, plugin._chat_process_expanded, plugin._chat_focus = false, false, false
  plugin._ui_pending, plugin._ui_notice = nil, nil
  return App.show(plugin, nil, { force = true })
end

function App.show(plugin, session, opts)
  opts = opts or {}
  if plugin._ui_pending then
    local pending = plugin._ui_pending
    plugin._ui_pending = nil
    plugin._shell_closed = false
    return pending()
  end
  local ui = build_ui(opts)
  if not ui then return false end
  App.bind(plugin)
  plugin._shell_closed = false
  ui.text = function(text, options) return text_widget(ui, text, options) end
  ui.block = function(text, width, options) return text_block(ui, text, width, options) end
  ui.turn = turn_widget
  ui.page = function(rows, scroll) return page_widget(ui, plugin, rows, scroll) end
  return require("koshell.ui.workspace").show(plugin, session, opts, ui, {
    app = App, stop_watching = stop_watching, now = clock,
  })
end

--- The settings sheet: every setting in Settings.defaults, drawn as the
--- controls themselves. Every tap flips, spins, types or picks one, and the
--- sheet rebuilds, so what is on screen is always what is set.
local function navigation_ui(plugin)
  local ui = build_ui({})
  if not ui then return nil end
  ui.text = function(text, options) return text_widget(ui, text, options) end
  ui.block = function(text, width, options) return text_block(ui, text, width, options) end
  ui.page = function(rows, scroll) return page_widget(ui, plugin, rows, scroll) end
  return ui
end
App.ui = navigation_ui

function App.show_menu(plugin, section)
  local ui = navigation_ui(plugin)
  if not ui then return false end
  return require("koshell.ui.navigation").show(plugin, ui, section)
end

function App.show_switches(plugin, category)
  local ui = navigation_ui(plugin)
  if not ui then return false end
  return require("koshell.ui.preferences").show(plugin, ui, App, category)
end

local function choices(plugin, title, key, options)
  local ui = navigation_ui(plugin)
  if not ui then return false end
  local Navigation = require("koshell.ui.navigation")
  local content_ui = Navigation.content_ui(ui)
  local function back() App.show(plugin, Navigation.session(plugin), {}) end
  local rows = {}
  for index, option in ipairs(options) do
    local item = option
    rows[#rows + 1] = Navigation.row(content_ui, {
      label = item.label, help = item.help,
      value = item.selected and _("Selected") or nil,
      action = Navigation.dispatch(plugin, ui, function()
        item.choose()
        if plugin.sync_session_settings then plugin:sync_session_settings(Navigation.session(plugin)) end
        back()
      end),
    })
  end
  return Navigation.page(plugin, ui, {
    key = "composer:" .. key, title = title, rows = rows, back = back,
    route = function() choices(plugin, title, key, options) end,
  })
end

function App.show_mode(plugin)
  local values = Settings.values()
  local function choose(plan, long)
    return function()
      Settings.set("plan_mode", plan)
      Settings.set("long_run", long)
    end
  end
  return choices(plugin, _("Mode"), "mode", {
    { label = _("Agent"), help = _("Answer questions and use tools with your permissions."),
      selected = not values.plan_mode and not values.long_run, choose = choose(false, false) },
    { label = _("Plan"), help = _("Inspect and plan before changing files."),
      selected = values.plan_mode, choose = choose(true, false) },
    { label = _("Long run"), help = _("Keep working through a larger task."),
      selected = not values.plan_mode and values.long_run, choose = choose(false, true) },
  })
end

function App.show_destination(plugin)
  local selected = Settings.run_target(Settings.values())
  local options = {}
  for _, spec in ipairs({
    { id = "chat", label = _("Chat & web"), help = _("Answer questions and search the web without shell or file access.") },
    { id = "device", label = _("This reader"), help = _("Run commands on this reader.") },
    { id = "bridge", label = _("Computer"), help = _("Run commands on the connected Raspberry Pi or computer.") },
    { id = "both", label = _("Both"), help = _("Let KOShell use either device when needed.") },
  }) do
    local item = spec
    item.selected = selected == item.id
    item.choose = function()
      if plugin.set_run_target then plugin:set_run_target(item.id)
      else Settings.set("run_target", item.id) end
    end
    options[#options + 1] = item
  end
  return choices(plugin, _("Commands run on"), "destination", options)
end

function App.show_models(plugin)
  if not plugin.model_items then return App.show_switches(plugin, "ai") end
  local Navigation = require("koshell.ui.navigation")
  return require("koshell.ui.panels").menu(plugin, _("AI model"), plugin:model_items(), {
    back = function() App.show(plugin, Navigation.session(plugin), {}) end,
  })
end

--- Refresh the window when it is open. The newest turn is what the reader is
--- watching, so a refresh sends the scroll to the bottom while the reader is
--- following the run; once the reader scrolls up it stops following and their
--- place is kept, and it resumes the moment they scroll back to the bottom.
--- A nothing-changed tick does not repaint at all.
function App.refresh(plugin, session, opts)
  if plugin._shell_closed or not plugin._chat_page or not session or plugin._chat_mode ~= "chat"
      or plugin._chat_session ~= session or plugin._chat_overlay then return end
  local now = clock(opts)
  local stamp = App._stamp(session)
  if plugin._chat_stamp == stamp then return end
  -- Completion, a failure or an approval must appear even if it is the final
  -- update in the throttle window. Ordinary bursts get one trailing repaint.
  local urgent = session:is_over() or session.interrupted or session.cancelled
    or session.state == "confirming" or session.state == "asking"
  local remaining = App.REFRESH_INTERVAL - (now - (plugin._chat_last_refresh or 0))
  remaining = math.min(App.REFRESH_INTERVAL, remaining)
  if remaining > 0 and not urgent then
    if not plugin._chat_refresh_pending then
      local pending
      pending = function()
        if plugin._chat_refresh_pending ~= pending then return end
        plugin._chat_refresh_pending = nil
        App.refresh(plugin, session, opts)
      end
      plugin._chat_refresh_pending = pending
      require("ui/uimanager"):scheduleIn(remaining, pending)
    end
    return
  end
  cancel_refresh(plugin)

  -- Capture where the outgoing window left the reader BEFORE it is rebuilt,
  -- so the new window can decide whether to keep following. Near the bottom
  -- (or never shown yet) means "following"; scrolled up means "hold my place".
  local old = plugin._chat_scroll
  local was_following = true
  local held_offset = 0
  if old then
    pcall(function()
      local offset = old._scroll_offset_y or 0
      local max = old._max_scroll_offset_y or 0
      held_offset = offset
      was_following = App._following_at(offset, max)
    end)
  end
  plugin._chat_follow = was_following
  plugin._chat_held = held_offset

  local ok, err = pcall(App.show, plugin, session, opts)
  if not ok then
    -- A window that will not build must not take the run down with it: the
    -- one-line popups keep the reader informed and the next open tries again.
    print("koshell: the window could not be rebuilt: " .. tostring(err))
    return
  end
end

--- Close the window, wherever it is shown, without watching anything.
function App.close(plugin, opts)
  local transition = opts and opts.transition
  if not transition then
    plugin._shell_closed = true
    if App._active_plugin == plugin then App._active_plugin = nil end
  end
  local page = plugin._chat_page
  if page and not page._close_reason then page._close_reason = transition and "replace" or "close" end
  if page and page._before_close then page:_before_close() end
  stop_watching(plugin)
  if not page then return end
  local UIManager = require_widget("ui/uimanager")
  plugin._chat_page = nil
  plugin._chat_scroll = nil
  plugin._chat_composer = nil
  plugin._chat_overlay = nil
  plugin._chat_mode = nil
  plugin._chat_return_session = nil
  if UIManager then UIManager:close(page) end
end

return App
