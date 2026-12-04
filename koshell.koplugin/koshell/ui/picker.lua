--[[--
Where the AI works: a folder on the machine, chosen here by tapping.

The AI is only as useful as the directory it is pointed at. A task that says
"sort out my recipes" needs somewhere to do it, and "the home directory" is a
poor answer: new files end up scattered next to everything else on the machine.
So this is a folder browser for the machine behind the bridge — tap down into
directories, say "work here", and from that moment every command, read, write and
search happens in that folder. It is the difference between scattered files and
one job kept in one place.

How it behaves:

* It browses by tapping, because typing a path on an e-ink keyboard is nobody's
  idea of a good time. "Type a path" is there for when that is quicker.
* Only folders the bridge already allows are ever offered. Anything outside the
  policy's allowed_dirs, matching a deny rule, or reached through a symlink that
  leaves those directories is not listed at all — so browsing can never widen
  what the machine may touch, and a refusal comes from the bridge in its own
  words rather than from a guess made here.
* The choice is kept on the machine, so it survives a restart. If the policy
  file later stops allowing that folder, the operator's rule wins and the old
  directory comes back.
* It is a browser, not a file manager: folders only, no renaming, no deleting.
]]

local Menu = require("ui/widget/menu")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local Device = require("device")
local _ = require("gettext")
local T = require("ffi/util").template

local Audit = require("koshell.core.audit")
local Client = require("koshell.bridge.client")
local Dialogs = require("koshell.ui.dialogs")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Viewer = require("koshell.ui.viewer")

local Picker = {}
Picker.__index = Picker

--- opts (all optional, injectable for tests): values, client, dialogs, viewer,
--- on_choose (called with the bridge's answer once a folder has been chosen).
local function show_input(owner, options)
  local Panels = require("koshell.ui.panels")
  if Panels.owner(owner.plugin) then
    options.on_submit = options.save_callback
    options.paste_replace = true
    return Panels.editor(owner.plugin, options)
  end
  local dialog = InputDialog:new(options)
  UIManager:show(dialog)
  if dialog.activate then dialog:activate() end
  return dialog
end

function Picker.new(plugin, opts)
  opts = opts or {}
  local picker = setmetatable({}, Picker)
  picker.plugin = plugin
  picker.values = opts.values or Settings.values()
  picker.client = opts.client or Client
  picker.dialogs = opts.dialogs or Dialogs
  picker.show = opts.viewer or function(spec)
    spec.plugin = plugin
    return Viewer.show(spec)
  end
  picker.on_choose = opts.on_choose
  picker.hidden = false
  picker.path = nil
  picker.menu = nil
  return picker
end

--- A full-screen list, which is what an e-ink screen wants: one folder per row,
--- a large target per row, and no keyboard unless you ask for one.
function Picker:show_menu(title, items)
  if self.plugin and self.plugin._shell_enabled then
    self._back_route = self._back_route or self.plugin._ui_route
    self.menu = require("koshell.ui.panels").menu(self.plugin, title, items, { back = self._back_route })
    return self.menu
  end
  local screen = Device.screen
  if self.menu then UIManager:close(self.menu) end
  self.menu = Menu:new{
    title = title,
    item_table = items,
    width = screen:getWidth(),
    height = screen:getHeight(),
    is_borderless = true,
    is_popout = false,
  }
  UIManager:show(self.menu)
  return self.menu
end

--- One row per thing the reader can do, in the order they usually want it:
--- stay here, go up, go down, then the odds and ends.
function Picker:show_listing(listing)
  local picker = self
  local here = tostring(listing.relative or listing.path or ".")
  if here == "" then here = "." end
  local items = {}

  items[#items + 1] = {
    text = listing.is_workspace
      and T(_("The AI works here: %1"), here)
      or T(_("Work in this folder: %1"), here),
    help_text = _("Point KOShell's commands, file reads, file writes and searches "
      .. "at this folder — the project folder for whatever you are building."),
    checked_func = function() return listing.is_workspace end,
    callback = function() picker:choose(listing.path, here) end,
  }

  if listing.parent then
    items[#items + 1] = {
      text = _("Up one level"),
      help_text = _("The folder this one sits in."),
      callback = function() picker:open(listing.parent) end,
    }
  end

  local dirs = listing.dirs or {}
  if #dirs == 0 then
    items[#items + 1] = {
      text = _("(no folders inside this one)"),
      help_text = _("There is nothing to go down into here; you can still work "
        .. "in this folder."),
      callback = function() picker:choose(listing.path, here) end,
    }
  end
  -- A huge home tree can return thousands of dirs; cap the rows so
  -- the menu never builds thousands of widgets on an e-reader.
  local max_dirs = 300
  local shown = 0
  -- `dir_idx` not `_`: `_` is the gettext function, and a loop variable
  -- named `_` shadows it inside the body — calling `_(...)` here crashed
  -- on any folder the bridge marks read-only.
  for dir_idx, dir in ipairs(dirs) do
    if shown >= max_dirs then break end
    shown = shown + 1
    local name = tostring(dir.name or "?")
    items[#items + 1] = {
      text = dir.readable and (name .. "/")
        or T(_("%1/ (read-only for the bridge)"), name),
      help_text = tostring(dir.relative or name),
      callback = function() picker:open(dir.path) end,
    }
  end
  if #dirs > shown then
    items[#items + 1] = {
      text = T(_("%1 more folders (too many to list)"), tostring(#dirs - shown)),
      help_text = _("Type a path instead: it is quicker than scrolling thousands "
        .. "of rows on e-ink."),
      callback = function() picker:ask_path() end,
    }
  end

  if (listing.skipped or 0) > 0 then
    items[#items + 1] = {
      text = T(_("%1 not shown"), tostring(listing.skipped)),
      help_text = _("Hidden folders, or folders outside what this bridge allows. "
        .. "Nothing here can reach them."),
      callback = function()
        picker.show{
          title = _("What is not shown"),
          text = _("Some folders in this directory are left out:\n\n"
            .. "  - folders of software (node_modules, .git and the like) and other "
            .. "hidden folders, unless you switch hidden folders on,\n"
            .. "  - anything outside the folders this bridge is allowed to touch,\n"
            .. "  - anything a deny rule in its policy file covers.\n\n"
            .. "That last part is the bridge's own rule, not this screen's, and it "
            .. "applies to every command the AI runs too."),
        }
      end,
    }
  end

  items[#items + 1] = {
    text = picker.hidden and _("Hidden folders: shown") or _("Hidden folders: hidden"),
    help_text = _("Folders whose names start with a dot. Useful when the project "
      .. "folder itself is a hidden one."),
    keep_menu_open = true,
    callback = function()
      picker.hidden = not picker.hidden
      picker:open(listing.path)
    end,
  }

  items[#items + 1] = {
    text = _("A new folder in here"),
    help_text = _("Make a folder for a new project — a website, a plugin, an app — "
      .. "and start the AI off in it."),
    keep_menu_open = true,
    callback = function() picker:new_folder(here) end,
  }

  items[#items + 1] = {
    text = _("Type a path instead"),
    help_text = _("For when you know the folder's path by heart, or it is quicker "
      .. "than tapping down to it."),
    keep_menu_open = true,
    callback = function() picker:ask_path(listing.path) end,
  }

  items[#items + 1] = {
    text = _("Where this bridge may work"),
    help_text = _("The folders its policy file allows. Everything the AI does is "
      .. "kept inside them."),
    keep_menu_open = true,
    callback = function()
      local allowed = listing.allowed_dirs or {}
      picker.show{
        title = _("What the bridge allows"),
        text = T(_("This bridge may only work inside:\n\n  %1\n\n"
          .. "Choosing a folder here never changes that: folders outside it are "
          .. "not shown, and the bridge would refuse them anyway."),
          table.concat(allowed, "\n  ")),
      }
    end,
  }

  return picker:show_menu(T(_("Where the AI works — %1"), here), items)
end

--- Open the browser at a directory. `path` nil means "wherever the AI works now".
function Picker:open(path)
  local picker = self
  self.path = path
  self.dialogs.status(nil, _("KOShell: reading the folders..."))
  self.client.dirs(self.values, path, self.hidden, function(ok, listing, err)
    picker.dialogs.hide_status()
    if not ok then
      -- The bridge's own sentence: it names the limit that was hit.
      picker.show{
        title = _("That folder cannot be shown"),
        text = tostring(err),
        buttons = {
          { text = _("Where the AI works now"),
            callback = function() picker:open(nil) end },
          { text = _("Bridge settings"),
            callback = function()
              if picker.plugin and picker.plugin.show_bridge_settings then
                picker.plugin:show_bridge_settings()
              end
            end },
        },
      }
      return
    end
    picker:show_listing(listing)
  end)
end

--- Ask the machine to work in `path`, and say honestly what happened.
function Picker:choose(path, label)
  local picker = self
  self.dialogs.status(nil, _("KOShell: telling the machine..."))
  self.client.set_workspace(self.values, path, function(ok, result, err)
    picker.dialogs.hide_status()
    result = result or {}
    if not ok then
      -- The bridge's own sentence: it says which rule refused, or what is wrong
      -- with the path. Nothing here invents a reason of its own.
      picker.show{
        title = _("That folder cannot be used"),
        text = tostring(err),
        buttons = {
          { text = _("Choose another folder"),
            callback = function() picker:open(picker.path) end },
        },
      }
      return
    end

    local where = tostring(result.relative or label or result.cwd or path)
    local lines = {
      result.changed and T(_("The AI now works in %1."), where)
        or T(_("The AI already worked in %1."), where),
      "",
      tostring(result.cwd or path),
      "",
      _("Every command it runs, every file it reads or writes and every search it "
        .. "does happens there from now on — until you choose another folder here."),
    }
    if result.note then
      lines[#lines + 1] = ""
      lines[#lines + 1] = tostring(result.note)
    end

    Audit.record({
      kind = "workspace",
      cwd = tostring(result.cwd or path),
      changed = result.changed and true or false,
      saved = result.saved ~= false,
    })
    if picker.plugin and picker.plugin.refresh_menu then picker.plugin:refresh_menu() end
    if picker.on_choose then picker.on_choose(result) end

    picker.show{
      title = _("Where the AI works"),
      text = table.concat(lines, "\n"),
      buttons = {
        { text = _("Start a task"),
          callback = function()
            if picker.plugin and picker.plugin.ask_task then picker.plugin:ask_task() end
          end },
        { text = _("Back to the folders"),
          callback = function() picker:open(result.cwd or path) end },
      },
    }
  end)
end

--- A new folder inside this one, created on the machine. Building something from
--- nothing usually starts here: make the project folder, then work in it. The
--- machine's own rules decide whether it may be created at all.
function Picker:new_folder(current_relative)
  local picker = self
  local dialog
  dialog = show_input(self, {
    title = _("A new folder in here"),
    description = _("Its name. The machine creates it, and the AI starts working "
      .. "there."),
    input = "",
    input_hint = "my-site",
    allow_newline = false,
    save_callback = function(text)
      local name = Util.trim(text or "")
      UIManager:close(dialog)
      if name == "" then return true end
      local path = name
      if current_relative and current_relative ~= "" and current_relative ~= "." then
        path = tostring(current_relative) .. "/" .. name
      end
      picker.dialogs.status(nil, _("KOShell: creating the folder..."))
      picker.client.files_mkdir(picker.values, { path = path }, function(ok, result, err)
        picker.dialogs.hide_status()
        if not ok then
          picker.show{
            title = _("That folder could not be created"),
            text = tostring(err),
            buttons = {
              { text = _("Back to the folders"),
                callback = function() picker:open(picker.path) end },
            },
          }
          return
        end
        result = result or {}
        local created = tostring(result.absolute_path or result.path or path)
        picker:choose(created, tostring(result.path or path))
      end)
      return true
    end,
  })
  return dialog
end

--- Typing a path, for when that is quicker than tapping down to the folder.
function Picker:ask_path()
  local picker = self
  local dialog
  dialog = show_input(self, {
    title = _("The folder to work in"),
    description = _("A path on the machine behind the bridge. It has to be inside "
      .. "what that bridge allows."),
    input = "",
    input_hint = "/home/pi/my-site",
    allow_newline = false,
    save_callback = function(text)
      local value = Util.trim(text or "")
      UIManager:close(dialog)
      if value == "" then return true end
      picker:choose(value, value)
      return true
    end,
  })
  return dialog
end

return Picker
