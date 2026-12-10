-- Settings are rendered one category at a time. Opening the page never
-- changes a preference; edits retain the category's scroll position.
local Navigation = require("koshell.ui.navigation")
local Controls = require("koshell.ui.controls")
local Toggle = require("koshell.ui.toggle")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local _ = require("gettext")
local Preferences = {}

Preferences.categories = {
  { id = "ai", label = "AI & models", help = "Provider, model, keys and response style." },
  { id = "connections", label = "Connections & folders", help = "The bridge and where files are stored." },
  { id = "permissions", label = "Permissions", help = "Where commands run and what KOShell may change." },
  { id = "behavior", label = "Behavior", help = "Conversation memory, long tasks and saved chats." },
  { id = "appearance", label = "Appearance", help = "Symbols and progress display." },
  { id = "search", label = "Web search", help = "Search service, key and result count." },
  { id = "limits", label = "Limits & diagnostics", help = "Timeouts, output limits and debug logging." },
}

local category_keys = {
  ai = { "model", "api_key", "base_url", "cloudflare_account_id", "backup_model", "backup_base_url",
    "temperature", "reasoning_effort", "preflight_connection", "parallel_tool_calls" },
  connections = { "bridge_url", "bridge_token", "bridge_ca_file", "work_dir", "device_work_dir", "transfer_dir" },
  permissions = { "confirm_commands", "confirm_writes", "confirm_reads", "allow_writes", "allow_remove",
    "allow_sudo", "allow_network_commands", "allow_web", "allow_device_commands", "long_auto_reads", "long_auto_writes" },
  behavior = { "no_context_compaction", "plan_mode", "long_run", "keep_awake_while_running", "hold_cover_while_running",
    "open_live_window", "save_sessions", "save_sessions_remote" },
  appearance = { "icon_style", "show_progress_popups" },
  search = { "search_provider", "search_api_key", "search_searxng_url", "search_max_results" },
  limits = { "max_rounds", "request_timeout", "job_wait_seconds", "poll_seconds", "max_result_chars",
    "max_context_bytes", "long_max_rounds", "device_command_timeout", "debug" },
}
Preferences.category_keys = category_keys

function Preferences.metadata(App)
  local metadata = {}
  for _, kind in ipairs({ "SWITCHES", "NUMBERS", "TEXTS", "CHOICES" }) do
    for _, item in ipairs(App[kind]) do
      metadata[item.key] = { kind = kind, item = item }
    end
  end
  return metadata
end

function Preferences.show(plugin, ui, App, category)
  local content_ui = Navigation.content_ui(ui)
  local values = Settings.values()
  local provider = Settings.provider(values)
  local backup = Settings.backup(values)
  local metadata = Preferences.metadata(App)
  local rows, title = {}, _("Settings")
  local function rebuild() App.show_switches(plugin, category) end
  local function row(spec) return Navigation.row(content_ui, spec) end
  local function dispatch(callback) return Navigation.dispatch(plugin, ui, callback) end
  local function action(label, help, callback, value)
    rows[#rows + 1] = row{ label = _(label), help = _(help), value = value, action = dispatch(callback) }
  end
  local function picker(label, items)
    if plugin._shell_enabled then
      return require("koshell.ui.panels").menu(plugin, label, items, { back = rebuild })
    end
    local owner = plugin._chat_page
    local menu = plugin:show_items_menu(label, items)
    if not menu then return end
    local original = menu.onCloseWidget
    menu.onCloseWidget = function(widget)
      if original then original(widget) end
      ui.UIManager:nextTick(function()
        if plugin._chat_page == owner then rebuild() end
      end)
    end
  end
  local found
  for _, candidate in ipairs(Preferences.categories) do
    if category == candidate.id then found = candidate end
  end
  if not found then
    category = nil
    for _, candidate in ipairs(Preferences.categories) do
      local choice = candidate
      action(choice.label, choice.help, function() App.show_switches(plugin, choice.id) end)
    end
  else
    title = _(found.label)
    if category == "ai" then
      action("Provider", "Choose the AI service.", function()
        picker(_("AI provider"), plugin:provider_items())
      end, Settings.describe(values))
      action("Backup provider", "Use another service when the first is unavailable.", function()
        picker(_("Backup provider"), plugin:backup_provider_items())
      end, Settings.describe_backup(values))
    elseif category == "permissions" then
      local choices = {
        { id = "chat", label = _("Chat & web"), help = _("Answer questions and search the web without shell or file access.") },
        { id = "device", label = _("This reader") },
        { id = "bridge", label = _("Computer") },
        { id = "both", label = _("Both") },
      }
      metadata.run_target = { kind = "CHOICES", item = {
        key = "run_target", label = "Commands run on", help = "Choose where terminal commands may run.", options = choices,
      } }
      local target = metadata.run_target
      -- Render the destination before the permissions it depends on.
      local keys = { "run_target" }
      for _, key in ipairs(category_keys.permissions) do keys[#keys + 1] = key end
      target.keys = keys
    end

    local keys = category == "permissions" and metadata.run_target.keys or category_keys[category]
    for index, key in ipairs(keys) do
      local entry = assert(metadata[key], "unclassified setting: " .. key)
      local item = entry.item
      local visible = key ~= "cloudflare_account_id" or provider.requires_account_id
      if key == "backup_model" or key == "backup_base_url" then visible = backup ~= nil end
      if visible and entry.kind == "SWITCHES" then
        local flip = dispatch(function()
          Settings.set(key, not (Settings.values()[key] and true or false))
          if key == "debug" then require("koshell.core.logger").set_debug(Settings.values().debug) end
          rebuild()
        end)
        rows[#rows + 1] = row{
          label = _(item.label), help = _(item.help), action = flip,
          trailing = Toggle.widget(values[key] and true or false, flip),
          value = values[key] and _("On") or _("Off"),
        }
      elseif visible and entry.kind == "TEXTS" then
        local raw = tostring(values[key] or "")
        if key == "api_key" then raw = Settings.api_key(values) end
        if key == "search_api_key" then raw = Settings.search_key(values) end
        local display = raw == "" and _("Not set") or item.secret and _("Saved") or raw
        if key == "model" then display = Settings.model(values) end
        action(item.label, item.help, function()
          if key == "model" then
            picker(_("AI model"), plugin:model_items())
          else
            plugin:edit_text(key, { title = _(item.label), description = _(item.help),
              input = raw, hint = item.hint, secret = item.secret, on_saved = rebuild,
              save = key == "api_key" and function(value)
                Settings.set_api_key_for(Settings.values(), provider.id, value)
              end or key == "search_api_key" and function(value)
                Settings.set_search_key(Settings.values(), value)
              end or nil })
          end
        end, Util.one_line(display, 60))
      elseif visible and entry.kind == "NUMBERS" then
        local temperature = key == "temperature"
        local value = tonumber(values[key]) or (temperature and item.default / 100 or item.default)
        local display = temperature and string.format("%.2f", value)
          or item.fmt and item.fmt(value) or tostring(value)
        action(item.label, item.help, function()
          plugin:edit_number(key, {
            title = _(item.label), description = _(item.help), min = item.min, max = item.max,
            step = item.step, hold_step = item.hold_step, default = item.default,
            value = temperature and math.floor(value * 100 + 0.5) or value,
            scale = temperature and 100 or nil,
            save = temperature and function(spin) Settings.set(key, spin / 100) end or nil,
            on_saved = rebuild,
          })
        end, display)
      elseif visible then
        local options, choice_rows = item.options, { align = "left" }
        local width = content_ui.width - 2 * (content_ui.pad_default + content_ui.border_thin)
        local columns = math.min(#options, math.max(1, math.floor(width / ui.scale(150))))
        if columns > 2 and #options % columns == 1 and #options % (columns - 1) ~= 1 then
          columns = columns - 1
        end
        local gap = ui.pad_small
        local choice_width = math.floor((width - gap * (columns - 1)) / columns)
        choice_rows[#choice_rows + 1] = ui.block(_(item.label), width, { size = 18, bold = true })
        choice_rows[#choice_rows + 1] = ui.block(_(item.help), width, { size = 13, quiet = true, max_height = ui.scale(42) })
        choice_rows[#choice_rows + 1] = ui.VerticalSpan:new{ width = gap }
        local current = key == "run_target" and Settings.run_target(values) or tostring(values[key] or "")
        local buttons = {}
        for index, option in ipairs(options) do
          buttons[#buttons + 1] = Controls.button(ui, _(option.label), dispatch(function()
            if key == "run_target" and plugin.set_run_target then plugin:set_run_target(option.id)
            elseif key == "search_provider" then Settings.set_search_provider(option.id)
            else Settings.set(key, option.id) end
            rebuild()
          end), { width = choice_width, primary = current == option.id, subtle = current ~= option.id, size = 15 })
          if #buttons >= columns * 2 - 1 or index == #options then
            choice_rows[#choice_rows + 1] = ui.HorizontalGroup:new(buttons)
            choice_rows[#choice_rows + 1] = ui.VerticalSpan:new{ width = gap }
            buttons = {}
          else
            buttons[#buttons + 1] = ui.HorizontalSpan:new{ width = gap }
          end
        end
        rows[#rows + 1] = ui.FrameContainer:new{
          width = content_ui.width, padding = content_ui.pad_default, bordersize = ui.border_thin,
          radius = ui.radius_card, color = ui.outline, background = ui.white,
          ui.VerticalGroup:new(choice_rows),
        }
      end
    end
    if category == "ai" then
      action("More AI options", "Connection tests, account sign-in and provider details.", function()
        picker(_("AI options"), plugin:ai_settings_items())
      end)
    elseif category == "search" then
      action("Search connection & options", "Test the search service and configure its details.", function()
        plugin:show_web_search_settings()
      end)
    elseif category == "appearance" then
      action("Refresh screen", "Clear lingering ink from this page.", function()
        require("koshell.ui.refresh").clean(plugin)
      end)
      action("Preview icons", "See the symbols this reader can display.", function() plugin:show_icon_preview() end)
    end
  end
  return Navigation.page(plugin, ui, {
    key = "settings:" .. tostring(category or "home"), title = title, rows = rows, mode = "settings",
    route = rebuild,
    back = function()
      if category then App.show_switches(plugin) else App.show_menu(plugin) end
    end,
  })
end

return Preferences
