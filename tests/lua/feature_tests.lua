local R = require("runner")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Codec = require("koshell.core.base64")
local Llm = require("koshell.api.llm")
local Sessions = require("koshell.core.sessions")
local Tools = require("koshell.agent.tools")
local lfs = require("libs/libkoreader-lfs")
local PNG = "\137PNG\r\n\26\n" .. "image-test-bytes"
local root = Sessions.dir .. "/feature-tests"
Sessions.ensure_dir()
lfs.mkdir(root)

local function values(overrides) return Util.merge(Settings.defaults, overrides or {}) end
R.group("Model management and persistent chats")

R.test("binary codec round trips arbitrary bytes and rejects malformed input", function(t)
  for _, text in ipairs({ "", "a", "ab", "abc", "hello", "\0\255\127" }) do
    t:eq(Codec.decode(Codec.encode(text)), text)
  end
  t:eq(Codec.encode("hello"), "aGVsbG8=")
  t:eq(Codec.decode("bad!"), nil)
  t:eq(Codec.decode("A==="), nil)
end)

R.test("snapshot budgets include images and preserve the original request", function(t)
  local session = { state = "thinking", prompt = "Look at this",
    values = values({ no_context_compaction = false }),
    messages = { { role = "system", content = "sys" },
      { role = "user", content = "Look at this", ko_original = true,
        images = { { url = string.rep("x", 200000) } } },
      { role = "assistant", content = "The result" } },
    transcript = { { kind = "user", text = "Look at this" } } }
  t:eq(Sessions.save_resume(session), true)
  local snapshot = Sessions.load_resume()
  t:contains(snapshot.messages[2].content, "Look at this")
  t:contains(snapshot.messages[2].content, "Reattach")
  t:eq(snapshot.messages[2].images, nil)
  t:eq(#session.messages[2].images[1].url, 200000, "saving does not mutate the active conversation")
  session.values.no_context_compaction = true
  t:eq(Sessions.save_resume(session), true)
  snapshot = Sessions.load_resume()
  t:eq(#snapshot.messages[2].images[1].url, 200000)
  Sessions.remove_resume()
end)


R.test("removed shipped models stay hidden until explicitly added again", function(t)
  local set = Settings.set
  local writes = {}
  Settings.set = function(key, value) writes[key] = value end
  local ok, err = pcall(function()
    local v = values({ provider = "groq", model = "custom-model", hidden_models = {}, picked_models = {} })
    local id = Settings.models(v)[1].id
    Settings.remove_model(v, id)
    for _, entry in ipairs(Settings.models(v)) do t:check(entry.id ~= id) end
    Settings.add_picked_model(v, "groq", id)
    t:eq(Settings.models(v)[1].id, id)
    Settings.add_picked_model(v, "groq", "custom-model")
    t:eq(Settings.models(v)[1].id, "custom-model")
  end)
  Settings.set = set
  if not ok then error(err) end
end)

R.test("saving sixty chats keeps every chat and re-saving a conversation updates its record", function(t)
  local old = Sessions.dir
  Sessions.dir = root .. "/chats"
  local ok, err = pcall(function()
    for i = 1, 60 do
      t:check(Sessions.save({ title = "Topic " .. i, transcript = { { kind = "user", text = "question" } }, state = "done" }, { id = "chat-" .. i }) ~= nil)
    end
    t:eq(#Sessions.list(), 60)
    local session = { title = "Disk usage diagnosis", transcript = { { kind = "user", text = "check storage" } }, state = "done" }
    local id = Sessions.save(session)
    t:eq(Sessions.save(session), id)
    t:eq(Sessions.load(id).title, "Disk usage diagnosis")
    Sessions.rename(id, "Storage on the Pi", { bridge_url = "" }, function(ok) t:eq(ok, true) end)
    t:eq(Sessions.load(id).title, "Storage on the Pi")
    for _, record in ipairs(Sessions.list()) do Sessions.delete(record.id, { bridge_url = "" }) end
  end)
  Sessions.dir = old
  if not ok then error(err) end
end)

R.test("removed image generation is unavailable and malformed command aliases normalize", function(t)
  local v = values({ image_keys = { cloudflare = "secret" }, image_account = string.rep("b", 32), bridge_url = "" })
  local offered = {}
  for _, spec in ipairs(Tools.for_api(v, nil, { bridge_down = true })) do offered[spec["function"].name] = true end
  t:eq(offered.generate_image, nil)
  t:eq(offered.name_chat, true)
  t:eq(offered.run_shell, nil)
  local calls = Llm.tool_calls_of({ tool_calls = { { name = "run_shell", input = { cmd = "pwd" } } } })
  t:eq(calls[1].args.command, "pwd")
  t:eq(calls[1].args.cmd, nil)
end)


R.test("all saved chats are accessible through pages and title search", function(t)
  local here = debug.getinfo(1, "S").source:sub(2):match("(.*/)")
  local dir = os.getenv("KOSHELL_PLUGIN_DIR") or here .. "../../koshell.koplugin"
  local plugin = setmetatable({ ui = {} }, { __index = assert(loadfile(dir .. "/main.lua"))() })
  local old_list, old_values = Sessions.list, Settings.values
  local records, menu, opened = {}, nil, nil
  for i = 1, 65 do records[i] = { id = "id-" .. i, title = "Topic " .. i, started = "2026-11-15" } end
  Sessions.list = function() return records end
  Settings.values = function() return values({ bridge_url = "", save_sessions_remote = false }) end
  plugin.show_items_menu = function(_, title, items) menu = { title = title, items = items } end
  plugin.open_saved_chat = function(_, record) opened = record.id end
  local ok, err = pcall(function()
    plugin:show_sessions()
    t:contains(menu.title, "65")
    t:contains(menu.title, "1/3")
    t:eq(#menu.items, 33)
    menu.items[#menu.items - 1].callback()
    t:contains(menu.title, "2/3")
    menu.items[#menu.items - 1].callback()
    t:contains(menu.title, "3/3")
    menu.items[6].callback()
    t:eq(opened, "id-65")
    plugin:show_sessions("Topic 65")
    t:contains(menu.title, "(1)")
    menu.items[3].callback()
    t:eq(opened, "id-65")
  end)
  Sessions.list, Settings.values = old_list, old_values
  if not ok then error(err) end
end)



R.test("chat page jump reaches old conversations and validates page numbers", function(t)
  local dir = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
  local p = setmetatable({}, { __index = assert(loadfile(dir .. "/main.lua"))() })
  local old_list, old_values = Sessions.list, Settings.values
  local records, menu, input, toast = {}, nil, nil, nil
  for i = 1, 95 do records[i] = { id = "chat-" .. i, title = "Topic " .. i } end
  local ok, err = pcall(function()
    Sessions.list = function() return records end
    Settings.values = function() return values({ bridge_url = "", save_sessions_remote = false }) end
    p.show_items_menu = function(_, title, items) menu = { title = title, items = items } end
    p.ask_text = function(_, options) input = options end
    p.show_toast = function(_, text) toast = text end
    p:show_sessions()
    menu.items[#menu.items].callback()
    input.on_submit("4")
    t:contains(menu.title, "4/4")
    input.on_submit("5"); t:contains(toast, "1 and 4")
    t:contains(menu.title, "4/4")
  end)
  Sessions.list, Settings.values = old_list, old_values
  if not ok then error(err) end
end)

R.test("attachment controls and API are removed", function(t)
  local dir = os.getenv("KOSHELL_PLUGIN_DIR") or "/home/pi/koshell.koplugin"
  local p = setmetatable({}, { __index = assert(loadfile(dir .. "/main.lua"))() })
  t:eq(p.show_attachments, nil)
  t:eq(p.generate_image, nil)
  t:eq(lfs.attributes(dir .. "/koshell/ui/attachments.lua"), nil)
end)
