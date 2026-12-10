--[[--
Sending files from the machine to this reader: the other half of the bridge.

The workspace picker (ui/picker.lua) chooses a *folder* on the machine. This
one browses the same folders, but to *take things off* the machine: tap a
file and it is streamed to this reader's storage — straight to disk, never
through RAM — and you are offered the book to read straight away. A folder
can be sent as a zip (the bridge's /project/zip).

Working directory: the browser opens at the bridge's working directory,
which on this setup is the machine's home (/home/pi). It then browses
inside whatever the bridge's policy allows, and only inside it.

How it behaves:

* Tapping is the normal way; "Type a path instead" is there for when the
  path is quicker to type than to tap down to.
* A download is written to "<name>.part" first and only renamed to its
  final name when the byte count matches what the bridge said. A cut
  transfer never pretends to be a whole file.
* An existing file is never silently overwritten: it asks first.
* The destination is KOReader's download folder by default, changeable
  here, and remembered in the transfer_dir setting (or in KOReader's own
  download_dir, which this plugin does not override).
* It is a browser and a downloader, not a file manager: nothing on the
  machine is renamed or deleted from here.
]]

local Menu = require("ui/widget/menu")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local Device = require("device")
local _ = require("gettext")
local T = require("ffi/util").template

local Audit = require("koshell.core.audit")
local Client = require("koshell.bridge.client")
local Http = require("koshell.api.http")
local Dialogs = require("koshell.ui.dialogs")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Viewer = require("koshell.ui.viewer")

local Transfer = {}
Transfer.__index = Transfer

--- Extensions a reader can open straight away. A downloaded .zip is still
--- worth having, but "Read now" for it would only be a surprise, so it is
--- offered for these and not for other kinds of file.
Transfer.READABLE_EXTENSIONS = {
  epub = true, pdf = true, djvu = true, fb2 = true,
  txt = true, md = true, chm = true, azw = true, azw3 = true,
}

function Transfer.extension(name)
  return tostring(name or ""):lower():match("%.([^.]+)$") or ""
end

function Transfer.is_readable(name)
  return Transfer.READABLE_EXTENSIONS[Transfer.extension(name)] == true
end

--- Join a folder and a name (planned for tidy paths; no double slash).
function Transfer.join(dir, name)
  dir = tostring(dir or "")
  name = tostring(name or "")
  if dir == "" then return name end
  if dir:sub(-1) == "/" then return dir .. name end
  return dir .. "/" .. name
end

--- The folder a path sits in, or nil when there is no folder above it to
--- offer (the filesystem root).
function Transfer.parent(path)
  path = tostring(path or "")
  if path == "" or path == "/" then return nil end
  local parent = path:match("^(.*)/[^/]+$")
  if parent == "" then parent = "/" end
  if parent == path then return nil end
  return parent
end

--- opts (all optional, injectable for tests): values, client, http, dialogs,
--- viewer (a show function), download (a function(url, dest, on_done)), and
--- on_done, called with the saved path once a download lands.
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

function Transfer.new(plugin, opts)
  opts = opts or {}
  local transfer = setmetatable({}, Transfer)
  transfer.plugin = plugin
  transfer.values = opts.values or Settings.values()
  transfer.client = opts.client or Client
  transfer.http = opts.http or Http
  transfer.dialogs = opts.dialogs or Dialogs
  transfer.show = opts.viewer or function(spec)
    spec.plugin = plugin
    return Viewer.show(spec)
  end
  transfer.on_done = opts.on_done
  transfer.download_fn = opts.download
  transfer.path = nil
  transfer.menu = nil
  return transfer
end

--- Where downloaded files go on this reader: this plugin's own setting
--- first, then KOReader's download folder, then the file manager's home
--- folder. Each is asked at the moment of use, so changing it in KOReader's
--- own folders screen is picked up without a restart.
function Transfer:dest_dir()
  local values = self.values or {}
  local wanted = Util.trim(values.transfer_dir or "")
  if wanted ~= "" then return wanted end
  local ok, reader_settings = pcall(function() return G_reader_settings end)
  if ok and reader_settings and reader_settings.readSetting then
    local downloaded = reader_settings:readSetting("download_dir")
    if type(downloaded) == "string" and Util.trim(downloaded) ~= "" then
      return downloaded
    end
  end
  local ok_util, filemanagerutil = pcall(require, "apps/filemanager/filemanagerutil")
  if ok_util and filemanagerutil and filemanagerutil.getHomeFolder then
    local home = filemanagerutil.getHomeFolder()
    if type(home) == "string" and Util.trim(home) ~= "" then return home end
  end
  local ok_device, device = pcall(require, "device")
  local home_dir = ok_device and device and device.home_dir or nil
  if type(home_dir) == "string" and Util.trim(home_dir) ~= "" then return home_dir end
  local ok_storage, DataStorage = pcall(require, "datastorage")
  if ok_storage and DataStorage and DataStorage.getFullDataDir then
    local dir = DataStorage:getFullDataDir()
    if type(dir) == "string" and Util.trim(dir) ~= "" then return dir end
  end
  return "."
end

--- Is there already a file at this path on this reader?
function Transfer.exists(path)
  local ok, lfs = pcall(require, "libs/libkoreader-lfs")
  if ok and lfs and lfs.attributes then
    return lfs.attributes(path) ~= nil
  end
  local handle = io.open(path, "rb")
  if handle then handle:close() end
  return handle ~= nil
end

--- A full-screen list, the same shape as the workspace picker's: one row
--- per thing, a large tap target per row, no keyboard unless asked for.
function Transfer:show_menu(title, items)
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

--- One row per thing the reader can do with the folder being shown.
function Transfer:show_listing(listing)
  local transfer = self
  local here = tostring(listing.absolute_path or listing.path or ".")
  local items = {}

  local parent = Transfer.parent(here)
  if parent then
    items[#items + 1] = {
      text = _("Up one level"),
      help_text = parent,
      callback = function() transfer:open(parent) end,
    }
  end

  local entries = listing.entries or {}
  local dirs, files = {}, {}
  for _, entry in ipairs(entries) do
    if entry.type == "dir" then
      dirs[#dirs + 1] = entry
    elseif entry.type == "file" then
      files[#files + 1] = entry
    end
  end

  for _, entry in ipairs(dirs) do
    local target = tostring(entry.absolute_path or entry.path or "")
    items[#items + 1] = {
      text = tostring(entry.name or "?") .. "/",
      help_text = target,
      callback = function() transfer:open(target) end,
    }
  end

  -- The loop variable is named `idx`, not `_`: `_` is the gettext function,
  -- and a loop variable named `_` shadows it inside the body, so calling
  -- `_(...)` here crashed on any folder that contains a file.
  for idx, entry in ipairs(files) do
    local target = tostring(entry.absolute_path or entry.path or "")
    local name = tostring(entry.name or "?")
    local size = tonumber(entry.size) or 0
    items[#items + 1] = {
      text = T(_("Send %1 (%2)"), name, Util.format_bytes(size)),
      help_text = _("Save a copy on this reader, in " .. transfer:dest_dir() .. "."),
      callback = function() transfer:ask_send(entry, target) end,
    }
  end

  if #entries == 0 then
    items[#items + 1] = {
      text = _("(nothing to send from this folder)"),
      help_text = _("Go up a level, or type a path instead."),
      callback = function() transfer:open(parent) end,
    }
  end

  if #files > 0 then
    items[#items + 1] = {
      text = T(_("Send every file here (%1)"), #files),
      help_text = _("Each file in this folder, one after another, to this "
        .. "reader's storage. A file already here is asked about first."),
      callback = function() transfer:download_each(files, 1) end,
    }
  end

  items[#items + 1] = {
    text = _("Send this folder as a zip"),
    help_text = _("The whole folder travels as one zip file to this reader."),
    callback = function()
      local folder_name = here:match("([^/]+)$") or "folder"
      transfer:ask_zip(here, folder_name .. ".zip")
    end,
  }

  items[#items + 1] = {
    text = T(_("Save to: %1"), transfer:dest_dir()),
    help_text = _("Where sent files land on this reader. Tap to change it."),
    keep_menu_open = true,
    callback = function() transfer:choose_dest() end,
  }

  items[#items + 1] = {
    text = _("Type a path instead"),
    help_text = _("For when you know the file's path by heart, or it is quicker "
      .. "than tapping down to it. The full path of a file, or of a folder "
      .. "to send as a zip."),
    keep_menu_open = true,
    callback = function() transfer:ask_path(here) end,
  }

  return transfer:show_menu(T(_("Send to this reader — %1"), here), items)
end

--- Open the browser at a directory. `path` nil means "wherever the bridge
--- works now" — on this setup, the machine's home directory (/home/pi).
function Transfer:open(path)
  local transfer = self
  self.path = path
  self.dialogs.status(nil, _("KOShell: reading what is there..."))
  self.client.files_list(self.values, { path = path }, function(ok, listing, err)
    transfer.dialogs.hide_status()
    if not ok then
      transfer.show{
        title = _("That folder cannot be shown"),
        text = tostring(err),
        buttons = {
          { text = _("Where the bridge works now"),
            callback = function() transfer:open(nil) end },
          { text = _("Bridge settings"),
            callback = function()
              if transfer.plugin and transfer.plugin.show_bridge_settings then
                transfer.plugin:show_bridge_settings()
              end
            end },
        },
      }
      return
    end
    listing = listing or {}
    listing.absolute_path = tostring(listing.absolute_path or path or "")
    transfer:show_listing(listing)
  end)
end

--- Ask before overwriting a file that is already on this reader. `on_no` is
--- called when the reader keeps the old file (the batch downloader uses it to
--- advance to the next file).
function Transfer:confirm_overwrite(dest, proceed, on_no)
  if not Transfer.exists(dest) then
    proceed()
    return
  end
  local transfer = self
  if transfer.dialogs and type(transfer.dialogs.confirm) == "function" then
    transfer.dialogs.confirm(
      T(_("A file named %1 is already on this reader. Replace it?"), dest),
      function() proceed() end,
      function() if on_no then on_no() end end)
    return
  end
  transfer.show{
    title = _("Already on this reader"),
    text = T(_("A file named %1 is already here.\n\nReplace it with the one "
      .. "from the machine?"), dest),
    buttons = {
      { text = _("Replace it"), callback = function() proceed() end },
      { text = _("Keep the old one"),
        callback = function() if on_no then on_no() end end },
    },
  }
end

--- A tap on a file: where is it going, and is it already there?
function Transfer:ask_send(entry, source_path)
  local name = tostring(entry.name or "file")
  local dest = Transfer.join(self:dest_dir(), name)
  local expected = tonumber(entry.size) or 0
  self:confirm_overwrite(dest, function()
    self:download(source_path, dest, name, expected, false)
  end)
end

--- A tap on "send this folder": the zip lands beside the file downloads.
function Transfer:ask_zip(source_path, zip_name)
  local dest = Transfer.join(self:dest_dir(), zip_name)
  self:confirm_overwrite(dest, function()
    self:download(source_path, dest, zip_name, 0, true)
  end)
end

--- The download itself. Bytes go to "<dest>.part"; only a matching byte
--- count earns the final name.
function Transfer:download(source_path, dest, name, expected, zipped, on_done)
  local transfer = self
  local url
  if zipped and self.client.project_zip_url then
    url = self.client.project_zip_url(self.values, source_path)
  elseif self.client.download_url then
    url = self.client.download_url(self.values, source_path)
  end
  if not url or url == "" then
    if on_done then on_done(false) end
    transfer.show{
      title = _("That file cannot be sent"),
      text = _("No bridge address is set: open Bridge settings and enter the URL "
        .. "of the machine KOShell should work on."),
    }
    return
  end

  local part = dest .. ".part"
  self.dialogs.status(nil, T(_("KOShell: downloading %1..."), name))
  local function finish(ok, result, err)
    transfer.dialogs.hide_status()
    if not ok then
      pcall(os.remove, part)
      Audit.record({ kind = "transfer", ok = false, file = name,
        error = Util.one_line(tostring(err), 160) })
      if on_done then on_done(false) end
      transfer.show{
        title = _("That file did not arrive"),
        text = tostring(err),
        buttons = {
          { text = _("Back to the files"),
            callback = function() transfer:open(transfer.path) end },
        },
      }
      return
    end
    result = result or {}
    local received = tonumber(result.bytes) or 0
    if expected and expected > 0 and received ~= expected then
      pcall(os.remove, part)
      Audit.record({ kind = "transfer", ok = false, file = name,
        error = "short download: " .. tostring(received) .. " of " .. tostring(expected) })
      if on_done then on_done(false) end
      transfer.show{
        title = _("That file did not finish"),
        text = T(_("Only %1 of %2 arrived, so it was not kept. The connection "
          .. "may have dropped; try again."), Util.format_bytes(received),
          Util.format_bytes(expected)),
        buttons = {
          { text = _("Try again"),
            callback = function() transfer:open(transfer.path) end },
        },
      }
      return
    end
    pcall(os.remove, dest)
    local renamed = os.rename(part, dest)
    if not renamed then pcall(os.remove, dest) end
    local saved = renamed and dest or part
    Audit.record({ kind = "transfer", ok = true, file = name,
      bytes = received, saved = saved })
    if on_done then
      -- A batch download: advance the queue and let the batch own the screen.
      -- Showing the per-file "On this reader" modal here would stack it inside
      -- the batch and hide the closing account.
      on_done(true)
      return
    end
    transfer:show_saved(name, saved, received)
  end

  local start_download
  if self.download_fn then
    start_download = self.download_fn(url, part, finish)
  else
    start_download = self.http.downloadAsync(part, {
      url = url,
      headers = self.client.headers(self.values),
      cafile = self.values.bridge_ca_file,
      timeout = 180,
    }, finish)
  end
  if type(start_download) ~= "function" then return function() end end
  return start_download
end

-- Download a list of files one after another, so a batch never fires N
-- simultaneous requests at the reader's storage or the bridge. Each file is
-- asked about (overwrite) then streamed; when one lands — or is refused — the
-- next begins, and a short account of the batch is shown at the end.
function Transfer:download_each(files, index, account)
  local transfer = self
  local entry = files and files[index]
  if not entry then
    local done, refused = 0, 0
    for _, ok in ipairs(account or {}) do
      if ok == true then done = done + 1 elseif ok == false then refused = refused + 1 end
    end
    transfer.show{
      title = _("Sent to this reader"),
      text = table.concat({
        T(_("%1 of %2 files arrived in %3."), done, #(files or {}),
          transfer:dest_dir()),
        refused > 0 and T(_("%1 could not be sent."), refused) or "",
        _("The ones that arrived are ready in the file browser."),
      }, "\n"),
      buttons = {
        { text = _("Back to the files"),
          callback = function() transfer:open(transfer.path) end },
      },
    }
    return
  end
  local target = tostring(entry.absolute_path or entry.path or "")
  local name = tostring(entry.name or "file")
  local dest = Transfer.join(self:dest_dir(), name)
  account = account or {}
  self:confirm_overwrite(dest, function()
    self:download(target, dest, name, tonumber(entry.size) or 0, false,
      function(ok)
        account[index] = ok and true or false
        transfer:download_each(files, index + 1, account)
      end)
  end, function()
    account[index] = false
    transfer:download_each(files, index + 1, account)
  end)
end

--- What just arrived: where it is, and the two sensible next steps.
function Transfer:show_saved(name, saved, bytes)
  local transfer = self
  local buttons = {}
  if Transfer.is_readable(name) then
    buttons[#buttons + 1] = {
      text = _("Read now"),
      callback = function() transfer:open_book(saved) end,
    }
  end
  buttons[#buttons + 1] = {
    text = _("Find it in the file browser"),
    callback = function() transfer:show_in_browser(saved) end,
  }
  buttons[#buttons + 1] = {
    text = _("Send another file"),
    callback = function() transfer:open(transfer.path) end,
  }
  transfer.show{
    title = _("On this reader"),
    text = table.concat({
      T(_("%1 is saved here."), name),
      "",
      saved,
      "",
      T(_("Size: %1"), Util.format_bytes(tonumber(bytes) or 0)),
    }, "\n"),
    buttons = buttons,
  }
  if transfer.on_done then transfer.on_done(saved) end
end

--- Open a downloaded book in KOReader, the way its own downloads are opened.
function Transfer:open_book(saved)
  local plugin = self.plugin
  local ui = plugin and plugin.ui or nil
  local ok_util, filemanagerutil = pcall(require, "apps/filemanager/filemanagerutil")
  if ok_util and filemanagerutil and filemanagerutil.openFile and ui then
    local ok = pcall(filemanagerutil.openFile, ui, saved)
    if ok then return true end
  end
  if ui then
    if ui.document then
      if ui.switchDocument then ui:switchDocument(saved) return true end
    elseif ui.openFile then
      ui:openFile(saved) return true
    end
  end
  self.show{
    title = _("That file could not be opened here"),
    text = T(_("Saved at:\n\n%1\n\nOpen it from the file browser instead."), saved),
  }
  return false
end

--- Jump the file browser to the folder the file landed in.
function Transfer:show_in_browser(saved)
  local plugin = self.plugin
  local ui = plugin and plugin.ui or nil
  local folder = Transfer.parent(saved)
  if ui and ui.file_chooser and folder then
    ui.file_chooser:changeToPath(folder, saved)
    return true
  end
  self.show{
    title = _("On this reader"),
    text = T(_("Saved at:\n\n%1"), saved),
  }
  return false
end

--- Pick where sent files land, with KOReader's own folder chooser.
function Transfer:choose_dest()
  local transfer = self
  if self.plugin and self.plugin._shell_enabled then
    return self.plugin:ask_text{
      title = _("Save files here"), description = _("Choose a folder on this reader."),
      input = transfer:dest_dir(), paste_replace = true,
      validate = function(path)
        local lfs = require("libs/libkoreader-lfs")
        return lfs.attributes(path, "mode") == "directory", _("Enter an existing folder on this reader.")
      end,
      on_submit = function(path)
        Settings.set("transfer_dir", path)
        transfer.values = Settings.values()
        transfer:open(transfer.path)
        return true
      end,
    }
  end
  local ok, DownloadMgr = pcall(require, "ui/downloadmgr")
  if not ok or not DownloadMgr or not DownloadMgr.new then
    transfer.show{
      title = _("Where sent files land"),
      text = T(_("Now: %1\n\nThe chooser is not available here, so this cannot "
        .. "be changed from this screen. It can be changed in KOReader's own "
        .. "folders screen, or by setting transfer_dir in configuration.lua."),
        transfer:dest_dir()),
    }
    return
  end
  DownloadMgr:new{
    title = _("Choose where sent files are saved"),
    onConfirm = function(path)
      if path and tostring(path) ~= "" then
        Settings.set("transfer_dir", tostring(path))
        transfer.values = Settings.values()
        transfer:open(transfer.path)
      end
    end,
  }:chooseDir(transfer:dest_dir())
end

--- Typing a path, for when that is quicker than tapping down to it.
--- `\` is allowed as a tap-free route to a single file: a path ending in a
--- file name downloads that file; anything else is treated as a folder to
--- browse.
function Transfer:ask_path(current_path)
  local transfer = self
  local dialog
  dialog = show_input(self, {
    title = _("The file or folder to send"),
    description = _("A path on the machine behind the bridge: the full path "
      .. "of a file to download, or of a folder to browse or send as a zip."),
    input = "",
    input_hint = "/home/pi/book.epub",
    allow_newline = false,
    save_callback = function(text)
      local value = Util.trim(text or "")
      UIManager:close(dialog)
      if value == "" then return true end
      transfer.dialogs.status(nil, _("KOShell: reading what is there..."))
      transfer.client.files_list(transfer.values, { path = value },
        function(ok, listing, err)
          transfer.dialogs.hide_status()
          if not ok then
            transfer.show{
              title = _("That path cannot be shown"),
              text = tostring(err),
            }
            return
          end
          listing = listing or {}
          listing.absolute_path = tostring(listing.absolute_path or value or "")
          transfer:show_listing(listing)
        end)
      return true
    end,
  })
  return dialog
end

return Transfer
