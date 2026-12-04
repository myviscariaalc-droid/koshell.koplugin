-- Restrict physical e-ink updates to the pixels that changed. Ordinary updates
-- stay non-flashing; occasional page changes clean accumulated ghosting.
local Refresh = { CLEAN_EVERY = 8 }

function Refresh.request(page, region, clean)
  if not page then return end
  require("ui/uimanager"):setDirty(page, clean and "flashui" or "ui", region)
end

function Refresh.page(plugin, page)
  plugin._ui_page_changes = (plugin._ui_page_changes or 0) + 1
  Refresh.request(page, nil, plugin._ui_page_changes % Refresh.CLEAN_EVERY == 0)
end

function Refresh.clean(plugin)
  plugin._ui_page_changes = 0
  Refresh.request(plugin._chat_page, nil, true)
end

function Refresh.copy_region(region)
  if not region then return nil end
  return require("ui/geometry"):new{ x = region.x, y = region.y, w = region.w, h = region.h }
end

return Refresh
