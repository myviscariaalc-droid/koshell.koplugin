-- Compatibility for older callers. Progress belongs inside the conversation.
local Beacon = {}
function Beacon.show() return false end
function Beacon.hide() end
function Beacon.visible() return false end
function Beacon.phase() return nil end
return Beacon
