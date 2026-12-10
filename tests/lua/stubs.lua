--[[--
Enough of KOReader for KOShell's modules to run outside KOReader.

These are *test* stubs: they make the plugin's own logic testable on a desktop
with plain LuaJIT, which is where the agent loop, the policy gates, the tool
wiring and the settings layers get exercised. They are not a KOReader emulator,
and nothing here is loaded on a device.

Three things are real rather than fake:

* json          - a small, complete JSON codec, so the plugin talks to the real
                  Python bridge over real HTTP.
* socket.http   - implemented over curl (which a desktop has), so
                  Http.request() genuinely speaks HTTP.
* ffi/util      - deliberately *without* the subprocess helpers, which puts the
                  plugin on its documented fallback path (requests made from a
                  scheduled callback) instead of forking.

Loaded first by run_tests.lua; every stub goes through package.preload so the
plugin's own `require` calls find them.
]]

local M = {}

-- --------------------------------------------------------------------- json

local json = {}

local escape_map = {
  ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
  ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}

local function escape_char(char)
  return escape_map[char] or string.format("\\u%04x", char:byte())
end

local function is_array(value)
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" then return false end
    count = count + 1
  end
  if count == 0 then return true end
  for index = 1, count do
    if value[index] == nil then return false end
  end
  return true
end

local encode_value

local function encode_table(value)
  if is_array(value) then
    local parts = {}
    for index = 1, #value do
      parts[#parts + 1] = encode_value(value[index])
    end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  local parts = {}
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = tostring(key) end
  table.sort(keys)
  for _, key in ipairs(keys) do
    parts[#parts + 1] = json.encode_string(key) .. ":" .. encode_value(value[key])
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

encode_value = function(value)
  local kind = type(value)
  if value == nil then return "null" end
  if kind == "string" then return json.encode_string(value) end
  if kind == "number" then
    if value ~= value or value == math.huge or value == -math.huge then return "null" end
    if value == math.floor(value) and math.abs(value) < 1e15 then
      return string.format("%d", value)
    end
    return string.format("%.14g", value)
  end
  if kind == "boolean" then return value and "true" or "false" end
  if kind == "table" then return encode_table(value) end
  return "null"
end

function json.encode_string(text)
  return '"' .. tostring(text):gsub('[%z\1-\31\\"]', escape_char) .. '"'
end

function json.encode(value)
  return encode_value(value)
end

package.preload["json"] = function() return json end
M.json = json

-- ------------------------------------------------------------- json decoding

local function skip_space(text, position)
  local _, stop = text:find("^[ \t\r\n]*", position)
  return (stop or position - 1) + 1
end

local decode_value

local function decode_string(text, position)
  local out, index = {}, position + 1
  while index <= #text do
    local char = text:sub(index, index)
    if char == '"' then
      return table.concat(out), index + 1
    elseif char == "\\" then
      local next_char = text:sub(index + 1, index + 1)
      if next_char == "u" then
        local code = tonumber(text:sub(index + 2, index + 5), 16)
        if not code then error("bad \\u escape") end
        if code < 128 then
          out[#out + 1] = string.char(code)
        elseif code < 2048 then
          out[#out + 1] = string.char(192 + math.floor(code / 64), 128 + code % 64)
        else
          out[#out + 1] = string.char(224 + math.floor(code / 4096),
            128 + math.floor(code / 64) % 64, 128 + code % 64)
        end
        index = index + 6
      else
        local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
                      ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
        out[#out + 1] = map[next_char] or next_char
        index = index + 2
      end
    else
      out[#out + 1] = char
      index = index + 1
    end
  end
  error("unterminated string")
end

local function decode_number(text, position)
  local number_text = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", position)
  local value = tonumber(number_text)
  if not value then error("bad number at " .. position) end
  return value, position + #number_text
end

decode_value = function(text, position)
  position = skip_space(text, position)
  local char = text:sub(position, position)
  if char == "{" then
    local object = {}
    position = skip_space(text, position + 1)
    if text:sub(position, position) == "}" then return object, position + 1 end
    while true do
      position = skip_space(text, position)
      local key
      key, position = decode_string(text, position)
      position = skip_space(text, position)
      if text:sub(position, position) ~= ":" then error("expected :") end
      object[key], position = decode_value(text, position + 1)
      position = skip_space(text, position)
      local separator = text:sub(position, position)
      if separator == "," then
        position = position + 1
      elseif separator == "}" then
        return object, position + 1
      else
        error("expected , or } in object")
      end
    end
  elseif char == "[" then
    local array = {}
    position = skip_space(text, position + 1)
    if text:sub(position, position) == "]" then return array, position + 1 end
    while true do
      local value
      value, position = decode_value(text, position)
      array[#array + 1] = value
      position = skip_space(text, position)
      local separator = text:sub(position, position)
      if separator == "," then
        position = position + 1
      elseif separator == "]" then
        return array, position + 1
      else
        error("expected , or ] in array")
      end
    end
  elseif char == '"' then
    return decode_string(text, position)
  elseif text:sub(position, position + 3) == "true" then
    return true, position + 4
  elseif text:sub(position, position + 4) == "false" then
    return false, position + 5
  elseif text:sub(position, position + 3) == "null" then
    return nil, position + 4
  elseif char == "" then
    error("unexpected end of JSON")
  end
  return decode_number(text, position)
end

function json.decode(text)
  if type(text) ~= "string" then return nil end
  local value = decode_value(text, 1)
  return value
end

-- ------------------------------------------------------- ltn12 and socket.http

--- ltn12, enough for the plugin: a table sink and a string/file source.
local ltn12 = {}

ltn12.sink = {}
function ltn12.sink.table(target) return target end
function ltn12.sink.file(handle)
  return function(chunk)
    if chunk then handle:write(chunk) end
    return 1
  end
end

ltn12.source = {}
function ltn12.source.string(text)
  local sent = false
  return function()
    if sent then return nil end
    sent = true
    return text
  end
end
function ltn12.source.file(handle)
  return function()
    return handle:read(8192)
  end
end

package.preload["ltn12"] = function() return ltn12 end

--- socket.http over curl. Each request is one curl process: slow, but it is a
--- real HTTP client, and it keeps this harness free of LuaSocket.
local http = {}
http.TIMEOUT = 120

local function drain(source)
  if not source then return nil end
  local parts = {}
  while true do
    local chunk = source()
    if not chunk then break end
    parts[#parts + 1] = chunk
  end
  return table.concat(parts)
end

local function shell_quote(text)
  return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

function http.request(options)
  local url = options.url
  if type(url) == "table" then url = url[1] end

  local body_file = os.tmpname()
  local body = drain(options.source)
  if body then
    local handle = io.open(body_file, "wb")
    handle:write(body)
    handle:close()
  end

  local args = { "curl", "-sS", "--max-time", tostring(http.TIMEOUT),
                 "-X", options.method or (body and "POST" or "GET") }
  for name, value in pairs(options.headers or {}) do
    args[#args + 1] = "-H"
    args[#args + 1] = name .. ": " .. tostring(value)
  end
  if body then
    args[#args + 1] = "--data-binary"
    args[#args + 1] = "@" .. body_file
  end
  args[#args + 1] = "-D"
  args[#args + 1] = "-"
  args[#args + 1] = url

  local command = {}
  for _, value in ipairs(args) do command[#command + 1] = shell_quote(value) end
  local pipe = io.popen(table.concat(command, " ") .. " 2>&1", "r")
  local output = pipe:read("*a") or ""
  local ok = pipe:close()
  os.remove(body_file)

  if not ok then
    return nil, output
  end

  local headers_end = output:find("\r\n\r\n", 1, true)
  local header_text, response_body = output, ""
  if headers_end then
    header_text = output:sub(1, headers_end - 1)
    response_body = output:sub(headers_end + 4)
  end
  local status = tonumber(header_text:match("HTTP/%d%.%d%s+(%d+)"))
  if not status then
    return nil, header_text
  end

  local header_table = {}
  for line in header_text:gmatch("[^\r\n]+") do
    local name, value = line:match("^([%w%-]+):%s*(.*)$")
    if name then header_table[name] = value end
  end

  -- ltn12 sinks are plain tables here, so append the body to the table.
  if type(options.sink) == "table" then
    options.sink[1] = response_body
  elseif type(options.sink) == "function" then
    options.sink(response_body)
  end

  return 1, status, header_table, header_text:match("^(HTTP/%d%.%d%s+%d+[^\r\n]*)")
end

package.preload["socket.http"] = function() return http end

--- socketutil: KOReader's own timeout setter. Only the calls are recorded —
--- the stub transport (curl) has timeouts of its own — so a test can prove
--- that a dead network fails fast (connect) while a slow answer is still
--- waited for patiently (receive).
M.socketutil_calls = {}
package.preload["socketutil"] = function()
  return {
    set_timeout = function(_self, connect_timeout, receive_timeout)
      M.socketutil_calls[#M.socketutil_calls + 1] =
        { connect = connect_timeout, receive = receive_timeout }
    end,
  }
end
M.http = http
M.ltn12 = ltn12

-- ------------------------------------------------------------ KOReader stubs

local settings_dir = os.getenv("KOSHELL_TEST_SETTINGS") or "/tmp/koshell-test-settings"
os.execute("mkdir -p " .. settings_dir)
M.settings_dir = settings_dir

local function shell_quote(text)
  return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

M.shell_quote = shell_quote

--- A very small lfs: enough for the plugin's existence checks and listings.
local lfs = {}

--- Kind, modification time and size in one shell call: the plugin calls this on
--- every settings read, and one subprocess per attribute would make the suite
--- crawl. The times and sizes are what tells anything that caches a file whether
--- it still holds the current version.
function lfs.attributes(path, what)
  -- Numbers first, the kind last: `%F` says "regular file", with a space in it.
  local stat = jit.os == "OSX" and "stat -f '%m %z %HT' " or "stat -c '%Y %s %F' "
  local pipe = io.popen(stat .. shell_quote(path) .. " 2>/dev/null")
  local line = pipe:read("*l") or ""
  pipe:close()
  local modification, size, kind = line:match("^(%d+)%s+(%d+)%s+(.+)$")
  if not modification then return nil end
  local mode = (kind:lower() == "directory") and "directory" or "file"
  if what == "mode" then return mode end
  return { mode = mode, modification = tonumber(modification), size = tonumber(size) }
end

function lfs.dir(path)
  local names = {}
  local pipe = io.popen("ls -a " .. shell_quote(path) .. " 2>/dev/null")
  for line in pipe:lines() do names[#names + 1] = line end
  pipe:close()
  local index = 0
  return function()
    index = index + 1
    return names[index]
  end
end

function lfs.mkdir(path)
  os.execute("mkdir -p " .. shell_quote(path))
  return true
end

package.preload["libs/libkoreader-lfs"] = function() return lfs end
M.lfs = lfs

--- LuaSettings, kept in memory for the run (enough to test the layers).
local stored = {}
M.settings_store = stored

local LuaSettings = {}
LuaSettings.__index = LuaSettings

function LuaSettings:open(path)
  local instance = setmetatable({ path = path }, LuaSettings)
  stored[path] = stored[path] or {}
  return instance
end

function LuaSettings:readSetting(key, default)
  local value = stored[self.path][key]
  if value == nil then return default end
  return value
end

function LuaSettings:saveSetting(key, value)
  stored[self.path][key] = value
end

function LuaSettings:delSetting(key)
  stored[self.path][key] = nil
end

function LuaSettings:has(key)
  return stored[self.path][key] ~= nil
end

function LuaSettings:flush() end

package.preload["luasettings"] = function() return LuaSettings end

--- KOReader's global settings, as a global: KOShell's cover module reads the
--- reader's own preference for the cover sensor from it and puts it back
--- afterwards, and that round trip is worth testing.
_G.G_reader_settings = LuaSettings:open("G_reader_settings")

function M.set_reader_preference(value)
  stored["G_reader_settings"]["kindle_hall_effect_sensor_enabled"] = value
end

function M.reader_preference()
  return stored["G_reader_settings"]["kindle_hall_effect_sensor_enabled"]
end

--- Any key in KOReader's own global settings, for the few the plugin keeps there.
function M.global_setting(key)
  return stored["G_reader_settings"][key]
end

function M.set_global_setting(key, value)
  stored["G_reader_settings"][key] = value
end

package.preload["datastorage"] = function()
  return { getSettingsDir = function() return settings_dir end }
end

package.preload["gettext"] = function()
  return setmetatable({}, { __call = function(_, text) return text end })
end

--- ------------------------------------------------------------------- fonts
--
-- A double for KOReader's font modules, so the icon probe can be tested for
-- real: which codepoints each face has, which fonts are in the fallback chain,
-- and which font files are on the "device". The probe in koshell/ui/icons.lua is
-- exactly what decides whether an emoji is drawn or a symbol or plain ASCII, so
-- these tests are the difference between "it should work on the reader" and
-- knowing which of the three the reader will get.

M.font_chain_coverage = {}    -- face name -> set of codepoints it can draw
M.font_on_disk = {}           -- path -> font name (as fontlist would report it)

--- Decode UTF-8 into a set of codepoints. Deliberately its own little decoder:
--- a stub that borrowed the code under test would agree with its bugs.
local function coverage_of(text)
  local set = {}
  local index, length = 1, #text
  while index <= length do
    local byte = text:byte(index)
    local size, code = 1, byte
    if byte >= 240 then size, code = 4, byte - 240
    elseif byte >= 224 then size, code = 3, byte - 224
    elseif byte >= 192 then size, code = 2, byte - 192 end
    for offset = 1, size - 1 do
      local next_byte = text:byte(index + offset)
      if not next_byte then size, code = 1, byte break end
      code = code * 64 + (next_byte - 128)
    end
    set[code] = true
    index = index + size
  end
  return set
end
M.coverage_of = coverage_of

local face_for = function(set)
  return {
    orig_size = 16,
    ftsize = {
      hasGlyph = function(_, code) return set and set[code] and true or false end,
    },
  }
end

--- Every printable ASCII character, as a string: the "plain" tier of every glyph
--- chain is ASCII, so a test font that is meant to be able to draw the plainest
--- fallback has to contain these.
M.ASCII = (function()
  local parts = {}
  for code = 32, 126 do parts[#parts + 1] = string.char(code) end
  return table.concat(parts)
end)()

--- What the "device" has. `base` is the text font (cfont), `fallbacks` is
--- KOReader's chain, `on_disk` is what a font list would show.
---   M.install_fonts{ base = stubs.ASCII .. "✓", fallbacks = { ["Noto Emoji"] = "🧠💭" },
---                    on_disk = { ["/fonts/NotoEmoji.ttf"] = "Noto Emoji" } }
function M.install_fonts(spec)
  spec = spec or {}
  M.font_chain_coverage = { cfont = coverage_of(spec.base or "") }
  for name, text in pairs(spec.fallbacks or {}) do
    M.font_chain_coverage[name] = coverage_of(text)
  end
  M.font_on_disk = spec.on_disk or {}
  M.fontlist.install()
end

--- No fonts at all to look at: what a build without the font module looks like.
function M.remove_fonts()
  M.font_chain_coverage = nil
  M.font_on_disk = nil
end

local Font = {}
Font.fallbacks = {}
Font.additional_fallback_max_nb = 4
Font.fontmap = { cfont = "cfont" }

function Font:getFace(name, size)
  if not M.font_chain_coverage then return nil end
  local set = M.font_chain_coverage[name]
  if not set then return nil end
  return face_for(set)
end

package.preload["ui/font"] = function() return Font end
M.Font = Font

--- Rebuilt on every install_fonts so the chain matches the coverage table.
local function sync_chain()
  Font.fallbacks = {}
  if not M.font_chain_coverage then return end
  for name in pairs(M.font_chain_coverage) do
    if name ~= "cfont" then Font.fallbacks[#Font.fallbacks + 1] = name end
  end
end
M.sync_font_chain = sync_chain

M.fontlist = {
  fontinfo = {},
  getFontList = function()
    local paths = {}
    for path in pairs(M.font_on_disk or {}) do paths[#paths + 1] = path end
    table.sort(paths)
    return paths
  end,
  --- KOReader's own module is required at load time by other modules, so the
  --- table is handed out once and mutated in place.
  install = function()
    M.fontlist.fontinfo = {}
    for path, name in pairs(M.font_on_disk or {}) do
      M.fontlist.fontinfo[path] = { name = name, path = path }
    end
    sync_chain()
  end,
}
package.preload["fontlist"] = function() return M.fontlist end

local verbose = os.getenv("KOSHELL_TEST_VERBOSE") == "1"
package.preload["logger"] = function()
  local function emit(level)
    return function(...)
      if not verbose then return end
      local parts = {}
      for index = 1, select("#", ...) do
        parts[#parts + 1] = tostring((select(index, ...)))
      end
      io.stderr:write("[" .. level .. "] " .. table.concat(parts, " ") .. "\n")
    end
  end
  return { dbg = emit("dbg"), info = emit("info"), warn = emit("warn"), err = emit("err") }
end

package.preload["util"] = function()
  local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, child in pairs(value) do result[key] = copy(child) end
    return result
  end
  return {
    tableDeepCopy = copy,
    cleanupSelectedText = function(text) return (tostring(text):gsub("%s+", " ")) end,
    getFriendlySize = function(bytes) return tostring(bytes) .. " B" end,
  }
end

--- The device. `screen` is all most modules need. The power manager is here so
--- the cover sensor (koshell/device/cover.lua) can be driven from a test: there is
--- no cover sensor unless a test installs one, which is the truth about most
--- devices and keeps every other test from writing to anything.
local device = {
  screen = { getWidth = function() return 600 end,
            getHeight = function() return 800 end },
}
M.device = device

--- Install a fake power manager with a cover sensor. `enabled` is what
--- isHallSensorEnabled reports; `writes` counts the calls that changed it, so a
--- test can tell "read and left alone" from "switched".
function M.install_cover_sensor(enabled)
  local sensor = {
    enabled = enabled and true or false,
    writes = 0,
  }
  function sensor:hasHallSensor() return true end
  function sensor:isHallSensorEnabled() return self.enabled end
  function sensor:onToggleHallSensor(toggle)
    self.writes = self.writes + 1
    if toggle == nil then
      self.enabled = not self.enabled
    else
      self.enabled = toggle and true or false
    end
    -- KOReader's own toggle also writes the reader's preference as a side
    -- effect, so the fake does too: the module has to put it back.
    stored["G_reader_settings"]["kindle_hall_effect_sensor_enabled"] = self.enabled
  end
  device.getPowerDevice = function() return sensor end
  return sensor
end

function M.remove_cover_sensor()
  device.getPowerDevice = nil
end

package.preload["device"] = function() return device end

package.preload["ui/network/manager"] = function()
  return { runWhenConnected = function(_, fn) fn() end }
end

package.preload["ffi/util"] = function()
  return {
    template = function(text, ...)
      local args = { ... }
      -- The pattern captures the number in %1, %2 ... (gsub returns two values,
      -- so the result is wrapped before tonumber sees it).
      return (tostring(text):gsub("%%(%-?%d)", function(number_text)
        return tostring(args[tonumber(number_text)])
      end))
    end,
    -- No runInSubProcess/getNonBlockingReadSize on purpose: the harness runs the
    -- plugin's documented fallback path instead of forking.
  }
end

--- WidgetContainer, just enough for `WidgetContainer:extend{}` and instance methods.
local WidgetContainer = {}
WidgetContainer.__index = WidgetContainer

function WidgetContainer:extend(fields)
  fields = fields or {}
  fields.__index = fields
  fields.new = function(self, given)
    local instance = given or {}
    setmetatable(instance, fields)
    return instance
  end
  return setmetatable(fields, { __index = WidgetContainer })
end

function WidgetContainer:init() end
function WidgetContainer:extendMethod() end

M.WidgetContainer = WidgetContainer
package.preload["ui/widget/container/widgetcontainer"] = function() return WidgetContainer end

--- UIManager: a fake clock instead of real timers, so a session that schedules a
--- one-second status tick settles in milliseconds.

M.clock = 0
M.pending = {}
M.shown = {}
M.next_handle = 0

local sequence = 0

local UIManager = {}

function UIManager:scheduleIn(delay, callback)
  sequence = sequence + 1
  M.next_handle = (M.next_handle or 0) + 1
  M.pending[#M.pending + 1] = {
    at = M.clock + (tonumber(delay) or 0),
    callback = callback,
    sequence = sequence,
  }
  return M.next_handle
end

function UIManager:unschedule() end
function UIManager:nextTick(callback) return self:scheduleIn(0, callback) end

function UIManager:show(widget)
  M.shown[#M.shown + 1] = widget
  M.last_shown = widget
  return widget
end

function UIManager:close(widget)
  if widget then widget._closed = true end
  M.last_closed = widget
end

M.dirty_calls = {}
function UIManager:setDirty(widget, refreshtype, refreshregion)
  -- Record the exact (widget, type) so a test can assert the repaint path:
  -- a field that types through a parent UIManager actually knows about is
  -- the difference between text appearing instantly and after minutes.
  local entry = {
    widget = widget,
    type = tostring(type(refreshtype) == "function" and "ui" or (refreshtype or "ui")),
    is_shown = false,
  }
  for _, shown in ipairs(M.shown) do
    if shown == widget then entry.is_shown = true break end
  end
  M.dirty_calls[#M.dirty_calls + 1] = entry
end
function UIManager:forceRePaint() end
function UIManager:tickAfterNext() end
function UIManager:askForRestart()
  M.restart_asked = true
end

package.preload["ui/uimanager"] = function() return UIManager end
M.UIManager = UIManager

--- Run scheduled work until the session settles. The clock moves to the time of
--- the next scheduled item, so a 1s status tick costs nothing but a step.
--- `session` may be nil, in which case it runs everything up to the horizon.
function M.drain(session, options)
  options = options or {}
  local limit = options.limit or 400
  local horizon = options.horizon or 600
  local steps = 0

  while true do
    local next_index, next_item = nil, nil
    for index, item in ipairs(M.pending) do
      if item.at <= horizon and (not next_item or item.at < next_item.at
          or (item.at == next_item.at and item.sequence < next_item.sequence)) then
        next_index, next_item = index, item
      end
    end
    if not next_item then break end

    table.remove(M.pending, next_index)
    M.clock = math.max(M.clock, next_item.at)
    next_item.callback()
    steps = steps + 1

    if session and (session.state == "done" or session.state == "failed"
        or session.state == "cancelled") then
      -- The session is over: drop what it left behind so the next test starts
      -- clean, and stop.
      M.pending = {}
      break
    end
    if steps > limit then
      error("the session did not settle after " .. limit .. " steps (state "
        .. tostring(session and session.state) .. ")")
    end
  end
  return steps
end

function M.reset_ui()
  local app = package.loaded["koshell.ui.app"]
  if type(app) == "table" then app._active_plugin, app._plugin_context = nil, nil end
  M.pending = {}
  M.shown = {}
  M.clock = 0
  M.last_shown = nil
  M.last_closed = nil
  M.inputdialog_crashes = {}
  M.restart_asked = false
  M.dirty_calls = {}
end

--- Drop everything the scheduler still holds, without touching the clock or
--- what was shown. A test that ends while its session is still running leaves
--- that session's ticker behind, and a later test that drains the queue
--- *without* a session would spin on that ticker for ever.
function M.clear_pending()
  M.pending = {}
end

--- Every InputDialog the plugin built with a nav bar on a one-line sheet. It
--- should always be empty: see the guard below.
M.inputdialog_crashes = {}

--- Widgets: instances that record what was passed to them, so a test can check
--- what a dialog would have shown.
local function widget_class(name)
  local class = {}
  class.__index = class
  -- The short name, so a test can ask for "buttondialog" rather than the full
  -- module path.
  class._kind = name:match("([^/]+)$") or name

  function class:new(fields)
    local instance = fields or {}
    setmetatable(instance, class)
    -- Stand in for the one thing in KOReader's InputDialog that really raises:
    -- its init() ends by looking the "go" button up and calling setText on it,
    -- and that button is only built for a fullscreen dialog. Adding the nav bar
    -- to a one-line sheet therefore died with "attempt to index a nil value"
    -- inside InputDialog:new{}, before the sheet was ever shown — which is
    -- exactly how "it crashes when I steer it or type a command in the
    -- terminal" looked on the reader. Modelling it here means a regression is
    -- caught by this suite instead of by KOReader crashing mid-tap.
    if instance.add_nav_bar and not instance.fullscreen then
      M.inputdialog_crashes[#M.inputdialog_crashes + 1] = tostring(instance.title or name)
      error("attempt to index a nil value (local 'go_button')", 0)
    end
    return instance
  end

  function class:onClose()
    self._closed = true
  end

  -- What the reader typed. The real widget reads it back out of its input
  -- widget; here it is the text the dialog was built with, so a test can put
  -- something in a box and press its Send or Run button.
  function class:getInputText()
    return self.input
  end

  function class:activate()
    self._activated = true
  end

  function class:setDirty() end
  function class:reinit() end

  return class
end

local widgets = {
  "ui/widget/textviewer",
  "ui/widget/buttondialog",
  "ui/widget/infomessage",
  "ui/widget/inputdialog",
  "ui/widget/spinwidget",
  "ui/widget/menu",
  "ui/widget/confirmbox",
  -- The pieces the corner mark is built from: a glyph and the frame around it.
  "ui/widget/textwidget",
  "ui/widget/container/framecontainer",
}
for _, name in ipairs(widgets) do
  local class = widget_class(name)
  M[name] = class
  package.preload[name] = function() return class end
end

--- Find the last shown widget of a kind (e.g. "buttondialog").
function M.last_widget_of(name)
  for index = #M.shown, 1, -1 do
    local widget = M.shown[index]
    if widget and widget._kind == name then return widget end
  end
  return nil
end

--- The text of a button dialog: its title plus every button label, so a test can
--- assert that the command really is shown to the reader before it runs. A kit
--- sheet is read too — its title, its body labels' texts, and its pill labels —
--- so the same assertions cover the kit path and the stock fallback.
function M.dialog_text(dialog)
  if not dialog then return "" end
  if dialog._kit_sheet then
    -- The kit sheet's shape: its own title field, body labels' texts, and
    -- the button list in the {text, callback} form — so the kit path's
    -- assertions read exactly like the stock fallback's.
    local parts = { tostring(dialog.sheet_title or "") }
    for _, widget in ipairs(dialog._body_texts or {}) do
      parts[#parts + 1] = tostring(widget)
    end
    for _, button in ipairs(dialog._buttons or {}) do
      parts[#parts + 1] = tostring(button.text or "")
    end
    return table.concat(parts, "\n")
  end
  local parts = { tostring(dialog.title or "") }
  for _, row in ipairs(dialog.buttons or {}) do
    for _, button in ipairs(row) do
      parts[#parts + 1] = tostring(button.text or "")
    end
  end
  return table.concat(parts, "\n")
end

return M
