-- Required answers occupy the app page. Closing resolves them exactly once;
-- a background run can leave an answer pending until the app is opened again.
local App = require("koshell.ui.app")
local Panels = require("koshell.ui.panels")
local Navigation = require("koshell.ui.navigation")
local Util = require("koshell.core.util")
local _ = require("gettext")
local Prompts = {}

local function required(plugin, show)
  if plugin._shell_closed then
    plugin._ui_pending = show
    plugin._ui_notice = _("KOShell is waiting for your answer.")
    return
  end
  return show()
end

function Prompts.approve(plugin, decision, handlers)
  local settled
  local function answer(fn)
    return function()
      if settled then return end
      settled = true
      if fn then fn() end
    end
  end
  return required(plugin, function()
    local buttons = {
      { text = _("Run"), primary = true, callback = answer(handlers.run) },
      { text = _("Skip"), callback = answer(handlers.skip) },
    }
    if handlers.rest and decision.risk ~= "high" then
      buttons[#buttons + 1] = { text = _("Allow this turn"), callback = answer(handlers.rest) }
    end
    if handlers.always then
      buttons[#buttons + 1] = { text = _("Allow this command"), callback = answer(handlers.always) }
    end
    buttons[#buttons + 1] = { text = _("Stop task"), callback = answer(handlers.stop) }
    local details = { tostring(decision.summary or _("Review this step")) }
    if not Util.is_empty(decision.reason) then details[#details + 1] = decision.reason end
    if not Util.is_empty(decision.detail) then details[#details + 1] = decision.detail end
    return Panels.view(plugin, {
      title = _("Review step"), text = table.concat(details, "\n\n"), monospace = true,
      buttons = buttons,
      back = function() App.show(plugin, Navigation.session(plugin), {}) end,
      on_close = function(reason)
        if reason == "close" or reason == "back" then answer(handlers.stop)() end
      end,
    })
  end)
end

function Prompts.choice(plugin, opts, handlers)
  local settled
  local return_to = function() App.show(plugin, Navigation.session(plugin), {}) end
  local function answer(fn, value)
    if settled then return end
    settled = true
    if fn then fn(value) end
  end
  local function close(reason)
    if reason == "close" or reason == "back" then answer(handlers.closed or handlers.stop, "you closed the question") end
  end
  local show
  show = function()
    if settled then return return_to() end
    local items = {}
    for index, option in ipairs(opts.options or {}) do
      if index > 6 then break end
      local value = tostring(option)
      items[#items + 1] = { text = value, callback = function() answer(handlers.answer, value) end }
    end
    items[#items + 1] = { text = _("Type an answer"), callback = function()
      Panels.editor(plugin, {
        title = _("Your answer"), description = opts.question, multiline = true,
        allow_empty = false, submit_text = _("Send"), back = show,
        on_submit = function(text) answer(handlers.typed or handlers.answer, text) return true end,
        on_close = function(reason) if reason == "close" then close(reason) end end,
      })
    end }
    items[#items + 1] = { text = _("Stop task"), callback = function() answer(handlers.stop) end }
    return Panels.menu(plugin, _("Your choice"), items, {
      description = tostring(opts.question or "") .. (opts.context and "\n\n" .. opts.context or ""),
      back = return_to, on_close = close,
    })
  end
  return required(plugin, show)
end

function Prompts.confirm(plugin, text, yes, no)
  local settled
  local function answer(fn)
    return function()
      if settled then return end
      settled = true
      if fn then fn() end
    end
  end
  return Panels.view(plugin, {
    title = _("Confirm"), text = text, copy = false,
    buttons = {
      { text = _("Confirm"), primary = true, callback = answer(yes) },
      { text = _("Cancel"), callback = answer(no), keep_button = true },
    },
    on_close = function(reason)
      if reason == "close" or reason == "back" then answer(no)() end
    end,
  })
end

return Prompts
