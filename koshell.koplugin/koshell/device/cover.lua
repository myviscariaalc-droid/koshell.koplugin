--[[--
The cover sensor, held off while KOShell is working.

On a Kindle whose cover has a magnet in it, closing the cover is a hardware
event: the framework reads the hall sensor and answers with a suspend. A suspend
takes the radio down, so a run that is mid-request ends with it — the reader
closes the cover over a working KOShell and the work stops for a reason that has
nothing to do with the work.

While a session runs, this module switches that sensor off and puts it back
exactly as it found it the moment the session ends. Four details are deliberate:

* Nothing is touched on a device without a cover sensor. `hasHallSensor()` is
  asked first, so Kobo, Android, desktop builds and every other KOReader are
  left alone.
* The reader's own preference survives. KOReader's toggle writes the value into
  G_reader_settings as a side effect, so what was there before is put back
  afterwards: KOShell borrows the sensor for a while, it does not change the
  setting.
* A sensor that is already switched off is left off, and nothing is written at
  all — there is nothing to borrow.
* Hold and release are idempotent and cheap. The loop calls them on every status
  change (a few times a minute), and a call that would change nothing does
  nothing.
]]

local _ = require("gettext")

local Log = require("koshell.core.logger")

local Cover = {}

Cover.HELD = "held"      -- borrowed: switch it back when the session ends
Cover.ABSENT = "absent"  -- no cover sensor on this device
Cover.SETTING = "kindle_hall_effect_sensor_enabled"

--- The device's power manager, when it has a cover sensor. nil on anything else,
--- which is the answer for most devices and never an error.
function Cover.powerd()
  local ok, device = pcall(require, "device")
  if not ok or type(device) ~= "table" then return nil end
  if type(device.getPowerDevice) ~= "function" then return nil end
  local got, powerd = pcall(function() return device:getPowerDevice() end)
  if not got or type(powerd) ~= "table" then return nil end
  if type(powerd.hasHallSensor) ~= "function" then return nil end
  local asked, present = pcall(function() return powerd:hasHallSensor() end)
  if not asked or not present then return nil end
  return powerd
end

--- Is the sensor switched on right now (so a closed cover would sleep the
--- reader)? nil when the device cannot say.
function Cover.enabled()
  local powerd = Cover.powerd()
  if not powerd or type(powerd.isHallSensorEnabled) ~= "function" then return nil end
  local ok, enabled = pcall(function() return powerd:isHallSensorEnabled() end)
  if not ok then return nil end
  return enabled and true or false
end

--- The reader's saved preference for the sensor, and whether there was one.
local function saved_preference()
  local store = rawget(_G, "G_reader_settings")
  if type(store) ~= "table" or type(store.readSetting) ~= "function" then
    return nil, false
  end
  local ok, value = pcall(function() return store:readSetting(Cover.SETTING) end)
  if not ok or value == nil then return nil, false end
  return value, true
end

--- Put the reader's saved preference back, including "there was none".
local function restore_preference(present, value)
  local store = rawget(_G, "G_reader_settings")
  if type(store) ~= "table" then return end
  pcall(function()
    if present then
      if type(store.saveSetting) == "function" then
        store:saveSetting(Cover.SETTING, value)
      end
    elseif type(store.delSetting) == "function" then
      store:delSetting(Cover.SETTING)
    end
  end)
end

--- A marker in the reader's own settings that says "KOShell is holding the sensor
--- right now". It exists for the one case the in-memory state cannot cover: a
--- KOReader killed while it held the sensor would otherwise leave the hardware
--- switched off, with nothing left alive to switch it back.
Cover.MARKER = "koshell_cover_sensor_held"

local function marker_set(on)
  local store = rawget(_G, "G_reader_settings")
  if type(store) ~= "table" then return end
  pcall(function()
    if on and type(store.saveSetting) == "function" then
      store:saveSetting(Cover.MARKER, true)
    elseif not on and type(store.delSetting) == "function" then
      store:delSetting(Cover.MARKER)
    end
  end)
end

local function marker_present()
  local store = rawget(_G, "G_reader_settings")
  if type(store) ~= "table" then return false end
  if type(store.isTrue) == "function" then
    local ok, value = pcall(function() return store:isTrue(Cover.MARKER) end)
    if ok then return value and true or false end
  end
  if type(store.readSetting) == "function" then
    local ok, value = pcall(function() return store:readSetting(Cover.MARKER) end)
    return ok and value == true
  end
  return false
end

local function toggle(powerd, on)
  if type(powerd.onToggleHallSensor) ~= "function" then return false end
  local ok = pcall(function() powerd:onToggleHallSensor(on) end)
  return ok and true or false
end

--- Switch the cover sensor off for the duration of a session.
--- Returns true when the sensor is (or already was) off, false when this device
--- has nothing to switch.
function Cover.hold()
  if Cover.state then return Cover.state == Cover.HELD end
  local powerd = Cover.powerd()
  if not powerd then
    Cover.state = Cover.ABSENT
    return false
  end
  Cover.state = Cover.HELD
  Cover.borrowed = false
  if Cover.enabled() ~= true then
    -- Already off, or unreadable: nothing to borrow and nothing to give back.
    return true
  end
  -- Read the reader's preference *before* switching: KOReader's toggle writes it
  -- as a side effect, so anything read afterwards is our value, not theirs.
  Cover.preference, Cover.preference_present = saved_preference()
  if not toggle(powerd, false) then
    Cover.state = Cover.ABSENT
    return false
  end
  -- Write the reader's own preference straight back. The hardware is off because
  -- we borrowed it, but what is *saved* should always say what the reader chose:
  -- that way a KOReader killed mid-run leaves the sensor off and the preference
  -- intact, and the next start reads the preference and puts it right.
  restore_preference(Cover.preference_present, Cover.preference)
  marker_set(true)
  Cover.borrowed = true
  Log.dbg("cover sensor switched off while KOShell works")
  return true
end

--- Give the sensor back, exactly as it was. Safe to call at any time, however
--- many times: a session that held nothing releases nothing.
function Cover.release()
  local state = Cover.state
  Cover.state = nil
  if state ~= Cover.HELD or not Cover.borrowed then return false end
  Cover.borrowed = false
  marker_set(false)
  local powerd = Cover.powerd()
  if powerd then toggle(powerd, true) end
  restore_preference(Cover.preference_present, Cover.preference)
  Cover.preference, Cover.preference_present = nil, nil
  Log.dbg("cover sensor switched back on")
  return true
end

--- A previous KOReader was killed while a session was holding the sensor, so the
--- hardware is off with nothing left alive to switch it back. Called when the
--- plugin loads: the marker in the reader's settings says it happened, and the
--- sensor goes back on. Nothing is done when no marker is there, which is every
--- normal start.
function Cover.recover()
  if not marker_present() then return false end
  marker_set(false)
  Cover.reset()
  local powerd = Cover.powerd()
  -- A reader who wants the sensor off keeps it off: we only ever borrow one that
  -- was on, so the preference saying off means it is not ours to switch.
  if powerd and Cover.enabled() == false then
    local preference = saved_preference()
    if preference ~= false then toggle(powerd, true) end
  end
  Log.warn("a previous run was cut short while holding the cover sensor; it is switched back on")
  return true
end

--- Is the sensor off right now because of a session?
function Cover.holding()
  return Cover.state == Cover.HELD and Cover.borrowed == true
end

--- One line about the sensor for a settings or about screen, or nil when this
--- device has no cover sensor to talk about.
function Cover.describe()
  if not Cover.powerd() then return nil end
  if Cover.holding() then
    return _("Switched off right now: a task is running and the cover cannot sleep the reader.")
  end
  if Cover.enabled() == false then
    return _("Already switched off, so a closed cover does nothing at all.")
  end
  return _("On, and switched off for as long as a task is running.")
end

--- Forget everything without writing anything. Used when a session is torn down
--- without a chance to release, so the next hold starts from the truth.
function Cover.reset()
  Cover.state, Cover.borrowed = nil, false
  Cover.preference, Cover.preference_present = nil, nil
end

return Cover
