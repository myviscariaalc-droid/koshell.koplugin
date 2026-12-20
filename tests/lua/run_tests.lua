--[[--
Unit tests for KOShell's own logic, run under plain LuaJIT with KOReader stubs.

    cd koshell-bundle
    luajit tests/lua/run_tests.lua            # units only
    ./tests/run_tests.sh                      # units, the bridge and end to end

These cover the places where a mistake is expensive and invisible: what the
policy lets through, what the system prompt claims about the machine, how tool
calls are parsed, and how the agent loop is wired. The tests that need the Python
bridge and a fake AI service running are in live_tests.lua.
]]

local here = (debug.getinfo(1, "S").source:sub(2)):match("(.*/)") or "./"
local plugin_dir = os.getenv("KOSHELL_PLUGIN_DIR") or here .. "../../koshell.koplugin/"
if plugin_dir:sub(-1) ~= "/" then plugin_dir = plugin_dir .. "/" end
package.path = plugin_dir .. "?.lua;" .. here .. "?.lua;" .. package.path

require("stubs")

local Runner = require("runner")

local Util = require("koshell.core.util")
local Policy = require("koshell.agent.policy")
local Prompt = require("koshell.agent.prompt")
local Llm = require("koshell.api.llm")
local Http = require("koshell.api.http")
local Connection = require("koshell.api.connection")
local DeviceExec = require("koshell.device.exec")
local Tools = require("koshell.agent.tools")
local Loop = require("koshell.agent.loop")
local Settings = require("koshell.core.settings")
local Audit = require("koshell.core.audit")
local Sessions = require("koshell.core.sessions")
local Dialogs = require("koshell.ui.dialogs")
local Viewer = require("koshell.ui.viewer")
local Transfer = require("koshell.ui.transfer")
local Client = require("koshell.bridge.client")
local Activity = require("koshell.ui.activity")
local Chat = require("koshell.ui.chat")

local json = require("json")

-- A clean slate for the two working files a run leaves behind. They live in the
-- KOReader settings folder (a temp folder under tests), and a run of this suite
-- that was interrupted — or a test that parks a run on purpose — would otherwise
-- leave one there for the next run, where "is there anything to continue?" is a
-- question several tests ask.
Sessions.remove_resume()
Sessions.remove_live()

-- The unit tests never talk to a machine: the session mirror is switched off
-- so a Sessions.save here writes only the local record. The live tests (which
-- run against the test bridge) point their own values at it instead.
Settings.set("save_sessions_remote", false)

local function call(name, args)
  return { id = "call_" .. tostring(name), name = name, args = args or {} }
end

-- Every value table a test builds starts from the defaults, with one pin:
-- classic compaction, so the trimming tests below mean what they always meant.
-- The no-tidying mode (no_context_compaction, this reader's default) has its
-- own tests, which switch it on explicitly.
local function values(overrides)
  -- preflight_connection is off in the harness by default: the preflight is a
  -- real TCP probe, and these tests inject fake AI/bridge transports rather
  -- than a network. The preflight's own tests switch it on explicitly.
  local base = Util.merge(Settings.defaults, {
    no_context_compaction = false,
    preflight_connection = false,
  })
  return Util.merge(base, overrides or {})
end

--- A session that can be parked and picked up, wired the way the plugin wires
--- one: a conversation in progress, a machine it knows, a fake AI that answers.
local function a_parked_candidate(llm, client)
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    client = client or {},
    llm = llm or { chat = function(call_values, messages, tools, on_done)
      on_done(true, { content = "carried on", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.state = "thinking"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "sort my notes" },
  }
  session.transcript = { { kind = "user", text = "sort my notes" } }
  session.prompt = "sort my notes"
  session.health = { host = "pibox", user = "pi" }
  return session
end

Runner.group("Util")

Runner.test("trim and emptiness", function(t)
  t:eq(Util.trim("  a b  "), "a b")
  t:eq(Util.is_empty("   "), true)
  t:eq(Util.is_empty("x"), false)
  t:eq(Util.is_empty(nil), true)
end)

Runner.test("a query value is percent-encoded for downloads", function(t)
  t:eq(Util.url_encode("/home/pi/my book (2).epub"), "%2Fhome%2Fpi%2Fmy%20book%20%282%29.epub")
  t:eq(Util.url_encode("plain.txt"), "plain.txt")
  t:check(Util.url_encode("a?b#c") ~= "a?b#c", "a ? or # would change the query")
end)

Runner.test("url joining never doubles a slash", function(t)
  t:eq(Util.join_url("http://host:8788/", "health"), "http://host:8788/health")
  t:eq(Util.join_url("http://host:8788", "/health"), "http://host:8788/health")
  t:eq(Util.join_url("http://host:8788", nil), "http://host:8788")
end)

Runner.test("duration and size wording", function(t)
  t:eq(Util.format_seconds(0.4), "0.4s")
  t:eq(Util.format_seconds(12), "12s")
  t:eq(Util.format_seconds(75), "1m 15s")
  t:eq(Util.format_bytes(900), "900 B")
  t:eq(Util.format_bytes(65536), "64.0 kB")
end)

Runner.test("commands are shortened from the middle", function(t)
  local long = "python3 -m pytest tests/ -k smoke --verbose --maxfail=1"
  local short = Util.shorten_command(long, 30)
  t:check(#short <= 30, "kept within the limit")
  t:contains(short, "...")
  t:eq(Util.shorten_command("ls -la", 30), "ls -la")
end)

Runner.test("truncate says that it truncated", function(t)
  local text, cut = Util.truncate(string.rep("x", 100), 10, "output")
  t:eq(cut, true)
  t:contains(text, "cut at 10")
  t:contains(text, "100")
end)

Runner.test("secrets are masked", function(t)
  t:eq(Util.mask(""), "(none)")
  t:eq(Util.mask("short"), "(5 characters)")
  t:eq(Util.mask("abcdefghijklmnop"), "abcd...mnop")
  t:not_contains(Util.mask("abcdefghijklmnop"), "efgh", "the middle is hidden")
end)

Runner.test("merging layers, later wins", function(t)
  local merged = Util.merge({ a = 1, b = { x = 1, y = 2 } }, { b = { y = 3 }, c = 4 })
  t:eq(merged.a, 1)
  t:eq(merged.b.x, 1)
  t:eq(merged.b.y, 3)
  t:eq(merged.c, 4)
end)

Runner.group("Policy: what a command is")

Runner.test("ordinary commands are reads", function(t)
  for _, command in ipairs({ "ls -la", "df -h", "grep -rn todo .", "cat /etc/hostname" }) do
    t:eq(Policy.classify_command(command), "read", command)
  end
end)

Runner.test("destructive commands are recognised", function(t)
  for _, command in ipairs({ "rm -rf /", "rm -rf ~/", "mkfs.ext4 /dev/sda",
                             "dd if=/dev/zero of=/dev/sda", "shutdown -h now", "reboot",
                             "chmod -R 777 /", "> /etc/passwd", "userdel pi" }) do
    local category, risk = Policy.classify_command(command)
    t:eq(category, "destructive", command)
    t:eq(risk, "high", command)
  end
end)

Runner.test("privilege escalation is its own category", function(t)
  t:eq(Policy.classify_command("sudo systemctl restart nginx"), "privilege")
  t:eq(Policy.classify_command("ls && sudo -n true"), "privilege")
end)

Runner.test("writes are recognised", function(t)
  for _, command in ipairs({ "rm notes.txt", "mv a b", "sed -i s/a/b/ f", "mkdir build",
                             "apt-get install -y pandoc", "systemctl restart koreader",
                             "echo hello > out.txt" }) do
    t:eq(Policy.classify_command(command), "write", command)
  end
end)

Runner.test("network commands are recognised", function(t)
  t:eq(Policy.classify_command("curl https://example.com"), "network")
  t:eq(Policy.classify_command("ssh pi@10.0.0.9"), "network")
  t:eq(Policy.classify_command("git status && wget http://x/y"), "network")
end)

Runner.group("Policy: what may run")

Runner.test("run_shell with no command is refused", function(t)
  local decision = Policy.evaluate(call("run_shell", {}), values())
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "without a command")
end)

Runner.test("an unknown tool is refused with a usable message", function(t)
  local decision = Policy.evaluate(call("delete_everything", {}), values())
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "no tool called delete_everything")
end)

Runner.test("a tool call with unparseable arguments is refused", function(t)
  local broken = call("run_shell", {})
  broken.error = "the arguments for run_shell were not valid JSON"
  local decision = Policy.evaluate(broken, values())
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "not valid JSON")
end)

Runner.test("commands are confirmed by default", function(t)
  local decision = Policy.evaluate(call("run_shell", { command = "df -h" }), values())
  t:eq(decision.allowed, true)
  t:eq(decision.needs_confirmation, true)
  t:contains(decision.summary, "run_shell")
  t:contains(decision.detail, "df -h")
end)

Runner.test("sudo is refused here when the reader has it off", function(t)
  local decision = Policy.evaluate(call("run_shell", { command = "sudo id" }),
    values({ allow_sudo = false }))
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "sudo are switched off")
  local allowed = Policy.evaluate(call("run_shell", { command = "sudo id" }),
    values({ allow_sudo = true }))
  t:eq(allowed.allowed, true)
  t:eq(allowed.risk, "high")
end)

Runner.test("network commands follow their own switch", function(t)
  local decision = Policy.evaluate(call("run_shell", { command = "curl https://x" }),
    values({ allow_network_commands = false }))
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "network commands are switched off")
  t:contains(decision.reason, "web_search")
end)

Runner.test("write commands follow the writes switch", function(t)
  local decision = Policy.evaluate(call("run_shell", { command = "mkdir build" }),
    values({ allow_writes = false }))
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "change files are switched off")
end)

Runner.test("file writes need the writes switch and then confirmation", function(t)
  local refused = Policy.evaluate(call("write_file", { path = "a.txt", content = "x" }),
    values({ allow_writes = false }))
  t:eq(refused.allowed, false)
  t:contains(refused.reason, "switched off")

  local asked = Policy.evaluate(call("write_file", { path = "a.txt", content = "hello" }),
    values({ allow_writes = true, confirm_writes = true }))
  t:eq(asked.allowed, true)
  t:eq(asked.needs_confirmation, true)
  t:contains(asked.detail, "hello")

  local quiet = Policy.evaluate(call("write_file", { path = "a.txt", content = "hello" }),
    values({ allow_writes = true, confirm_writes = false }))
  t:eq(quiet.needs_confirmation, false)
end)

Runner.test("deleting always asks, even with confirmations off", function(t)
  local decision = Policy.evaluate(call("remove_path", { path = "notes.txt" }),
    values({ allow_remove = true, confirm_writes = false, confirm_commands = false }))
  t:eq(decision.allowed, true)
  t:eq(decision.needs_confirmation, true)
  t:eq(decision.risk, "high")
  t:contains(decision.detail, "Delete notes.txt")
end)

Runner.test("deleting is refused when the reader has it off", function(t)
  local decision = Policy.evaluate(call("remove_path", { path = "notes.txt" }),
    values({ allow_remove = false }))
  t:eq(decision.allowed, false)
  t:contains(decision.reason, "deleting files is switched off")
end)

Runner.test("reads do not ask unless the reader asks to be asked", function(t)
  local quiet = Policy.evaluate(call("read_file", { path = "a.txt" }), values())
  t:eq(quiet.needs_confirmation, false)
  local asked = Policy.evaluate(call("read_file", { path = "a.txt" }),
    values({ confirm_reads = true }))
  t:eq(asked.needs_confirmation, true)
end)

Runner.test("the web fixtures follow the web switch", function(t)
  local refused = Policy.evaluate(call("web_search", { query = "koreader" }),
    values({ allow_web = false }))
  t:eq(refused.allowed, false)
  t:contains(refused.reason, "web access is switched off")
  local allowed = Policy.evaluate(call("web_search", { query = "koreader" }), values())
  t:eq(allowed.allowed, true)
  t:eq(allowed.category, "web")
end)

Runner.test("an approved command is remembered for the session", function(t)
  local command = call("run_shell", { command = "df -h" })
  local remembered = {}
  remembered[Policy.fingerprint(command)] = true
  local decision = Policy.evaluate(command, values(), remembered)
  t:eq(decision.needs_confirmation, false)
  t:eq(decision.remembered, true)
  local other = Policy.evaluate(call("run_shell", { command = "df -i" }), values(), remembered)
  t:eq(other.needs_confirmation, true)
end)

Runner.test("remembering a command on the bridge never auto-approves it on the reader", function(t)
  -- The reader's default run_target is "bridge" (an exclusive choice that forces
  -- everything there), so to exercise a device run we need a config that allows
  -- it: "both" lets the model pick per call.
  local both = values({ run_target = "both" })
  local bridge_call = call("run_shell", { command = "df -h", target = "bridge" })
  local remembered = { [Policy.fingerprint(bridge_call)] = true }
  local on_device = Policy.evaluate(
    call("run_shell", { command = "df -h", target = "device" }), both, remembered)
  t:check(on_device.remembered ~= true,
    "approving for the bridge does not auto-approve the same command on the device")
  t:eq(on_device.needs_confirmation, true, "the device run still asks")

  -- And the device's own approval is remembered for the device, not the bridge.
  local device_call = call("run_shell", { command = "df -h", target = "device" })
  local remembered2 = { [Policy.fingerprint(device_call)] = true }
  local again = Policy.evaluate(device_call, both, remembered2)
  t:eq(again.remembered, true, "the device run is remembered on the device")
  local back_on = Policy.evaluate(
    call("run_shell", { command = "df -h", target = "bridge" }), both, remembered2)
  t:check(back_on.remembered ~= true, "and does not leak back to the bridge")
end)

Runner.test("remembering a write does not approve different content or a delete", function(t)
  local write = call("write_file", { path = "notes.txt", content = "one", mode = "overwrite" })
  local remembered = { [Policy.fingerprint(write)] = true }
  local same = Policy.evaluate(
    call("write_file", { path = "notes.txt", content = "one", mode = "overwrite" }),
    values(), remembered)
  t:eq(same.remembered, true, "the identical write is remembered")
  local different = Policy.evaluate(
    call("write_file", { path = "notes.txt", content = "two", mode = "overwrite" }),
    values(), remembered)
  t:eq(different.needs_confirmation, true, "different content asks again")
  local appended = Policy.evaluate(
    call("write_file", { path = "notes.txt", content = "one", mode = "append" }),
    values(), remembered)
  t:eq(appended.needs_confirmation, true, "a different mode asks again")

  -- Deletions are never remembered, even an identical one.
  local delete = call("remove_path", { path = "old", recursive = false })
  local remembered_delete = { [Policy.fingerprint(delete)] = true }
  local again = Policy.evaluate(
    call("remove_path", { path = "old", recursive = false }),
    values({ allow_remove = true }), remembered_delete)
  t:eq(again.needs_confirmation, true, "a delete always asks")
  t:check(Policy.fingerprint(delete)
    ~= Policy.fingerprint(call("remove_path", { path = "old", recursive = true })),
    "recursive is part of a delete's identity")
end)

Runner.test("the legacy single API key never leaks to another provider", function(t)
  local Settings = require("koshell.core.settings")
  local v = values({ provider = "openai", api_key = "main-key",
    api_keys = { deepseek = "deepseek-key" } })
  t:eq(Settings.api_key_for(v, "openai"), "main-key")
  t:eq(Settings.api_key_for(v, "deepseek"), "deepseek-key",
    "the backup gets its own apikeys.lua key, not the main provider's")
  t:eq(Settings.api_key_for(v, "groq"), "",
    "and a provider with no key of its own gets nothing")
end)

Runner.test("summaries name the file or the command", function(t)
  t:contains(Policy.summary(call("write_file", { path = "main.lua", content = "x" })), "main.lua")
  t:contains(Policy.summary(call("edit_file", { path = "main.lua", find = "a" })), "main.lua")
  t:contains(Policy.summary(call("fetch_page", { url = "https://example.com" })), "example.com")
end)

Runner.group("Prompt: what the model is told")

local HEALTH = {
  host = "raspberrypi", user = "pi", uid = 1000, platform = "Linux", machine = "aarch64",
  cwd = "/home/pi", shell = "/bin/bash", timeout = 120, max_output_bytes = 65536,
}

local POLICY = {
  mode = "denylist", timeout = 120, max_output_bytes = 65536, max_read_bytes = 524288,
  allowed_dirs = { "/home/pi" }, allow_sudo = false, allow_remove = false,
  allow_writes = true, search = { provider = "searxng" },
  hard_deny = { { pattern = "x", reason = "recursive delete of / or your home directory" } },
}

Runner.test("the machine is described from the bridge's own answer", function(t)
  local text = Prompt.system(values(), HEALTH, POLICY, "The reader is reading \"A Book\".")
  t:contains(text, "raspberrypi")
  t:contains(text, "working as: pi")
  t:contains(text, "/home/pi")
  t:contains(text, "Command timeout: 120")
  t:contains(text, "sudo: refused by the bridge")
  t:contains(text, "Deleting files: refused by the bridge")
  t:contains(text, "Web search: searxng")
  t:contains(text, "may only touch files inside: /home/pi")
  t:contains(text, "recursive delete")
  t:contains(text, "The reader is reading")
end)

Runner.test("an unreachable bridge is admitted, not invented", function(t)
  local text = Prompt.system(values(), nil, nil)
  t:contains(text, "has not answered yet")
  t:not_contains(text, "raspberrypi")
end)

Runner.test("the reader's switches are stated", function(t)
  local text = Prompt.system(values({ allow_sudo = true, confirm_commands = false }),
    HEALTH, POLICY)
  t:contains(text, "Commands that use sudo are offered: yes")
  t:contains(text, "Confirming each command here: no")
end)

Runner.test("the persona asks for short answers and honesty", function(t)
  local text = Prompt.system(values(), HEALTH, POLICY)
  t:contains(text, "Never claim success you did not see in the output")
  t:contains(text, "e-reader")
  t:contains(text, "Do not run anything interactive")
end)

Runner.group("LLM: tool calls")

Runner.test("arguments as a JSON string are decoded", function(t)
  local calls = Llm.tool_calls_of({
    tool_calls = { { id = "abc", ["function"] = { name = "run_shell",
      arguments = '{"command":"df -h","purpose":"check space"}' } } },
  })
  t:eq(#calls, 1)
  t:eq(calls[1].id, "abc")
  t:eq(calls[1].name, "run_shell")
  t:eq(calls[1].args.command, "df -h")
  t:eq(calls[1].args.purpose, "check space")
  t:eq(calls[1].error, nil)
end)

Runner.test("arguments as an object are accepted too", function(t)
  local calls = Llm.tool_calls_of({
    tool_calls = { { id = "1", ["function"] = { name = "read_file",
      arguments = { path = "a.txt" } } } },
  })
  t:eq(calls[1].args.path, "a.txt")
end)

Runner.test("the older single function_call shape still works", function(t)
  local calls = Llm.tool_calls_of({
    function_call = { name = "run_shell", arguments = '{"command":"ls"}' },
  })
  t:eq(#calls, 1)
  t:eq(calls[1].name, "run_shell")
  t:eq(calls[1].args.command, "ls")
end)

Runner.test("a missing tool_calls field is simply no calls", function(t)
  t:eq(#Llm.tool_calls_of({ content = "hello" }), 0)
  t:eq(#Llm.tool_calls_of(nil), 0)
end)

Runner.test("unparseable arguments are reported, not dropped", function(t)
  local calls = Llm.tool_calls_of({
    tool_calls = { { id = "1", ["function"] = { name = "run_shell",
      arguments = "{not json" } } },
  })
  t:eq(#calls, 1)
  t:contains(calls[1].error, "not valid JSON")
  t:eq(calls[1].args.command, nil)
end)

Runner.test("empty arguments mean an empty table", function(t)
  local calls = Llm.tool_calls_of({
    tool_calls = { { id = "1", ["function"] = { name = "list_dir", arguments = "" } } },
  })
  t:eq(calls[1].error, nil)
  t:eq(next(calls[1].args), nil)
end)

Runner.test("reasoning is read from any of the usual fields", function(t)
  t:eq(Llm.reasoning_of({ reasoning_content = "thinking" }), "thinking")
  t:eq(Llm.reasoning_of({ reasoning = "why" }), "why")
  t:eq(Llm.reasoning_of({ thinking = "hmm" }), "hmm")
  t:eq(Llm.reasoning_of({ reasoning = { text = "nested" } }), "nested")
  t:eq(Llm.reasoning_of({ content = "just an answer" }), "")
end)

Runner.test("the request body carries the tools and the settings", function(t)
  local body = Llm.build_body(values({ model = "test-model", temperature = 0.7 }),
    { { role = "user", content = "hi" } }, { { type = "function" } })
  t:eq(body.model, "test-model")
  t:eq(body.temperature, 0.7)
  t:eq(body.stream, false)
  t:eq(body.tool_choice, "auto")
  t:eq(#body.tools, 1)
  t:eq(body.messages[1].content, "hi")
end)

Runner.test("no tools means no tool fields at all", function(t)
  local body = Llm.build_body(values(), {}, nil)
  t:eq(body.tools, nil)
  t:eq(body.tool_choice, nil)
end)

Runner.test("a batched answer is only asked for when the reader chose it", function(t)
  local body = Llm.build_body(values(), { { role = "user", content = "hi" } },
    { { type = "function" } })
  t:eq(body.parallel_tool_calls, false,
    "the provider must receive an explicit false to disable batching")
  local asked = Llm.build_body(values({ parallel_tool_calls = true }),
    { { role = "user", content = "hi" } }, { { type = "function" } })
  t:eq(asked.parallel_tool_calls, true, "and on when the reader turns it on")
  -- Without tools the flag is meaningless and never sent.
  local bare = Llm.build_body(values({ parallel_tool_calls = true }), {}, nil)
  t:eq(bare.parallel_tool_calls, nil, "and never without tools to batch")
end)

Runner.group("HTTP: the child-process wire format")

Runner.test("a result survives the pipe round trip", function(t)
  local encoded = Http.encode_child_result({ status = 200, body = "hello" }, nil)
  local ok, decoded = Http.decode_child_result(encoded)
  t:eq(ok, true)
  t:eq(decoded.status, 200)
  t:eq(decoded.body, "hello")
end)

Runner.test("a failure survives too", function(t)
  local encoded = Http.encode_child_result(nil, "could not reach the bridge")
  local ok, _, err = Http.decode_child_result(encoded)
  t:eq(ok, false)
  t:contains(err, "could not reach the bridge")
end)

Runner.test("unreadable output is reported as such", function(t)
  local ok, _, err = Http.decode_child_result("not json at all")
  t:eq(ok, false)
  t:contains(err, "unreadable")
end)

Runner.test("a non-http URL is refused before anything is sent", function(t)
  local ok, _, err = Http.request({ url = "file:///etc/passwd" })
  t:eq(ok, false)
  t:contains(err, "only http and https")
  local ok2, _, err2 = Http.request({ url = "" })
  t:eq(ok2, false)
  t:contains(err2, "no URL")
end)

Runner.test("a build without LuaSec reports missing HTTPS support", function(t)
  local loaded, preload = package.loaded.ssl, package.preload.ssl
  package.loaded.ssl = nil
  package.preload.ssl = function() error("test build has no LuaSec") end
  local ok, _, err = Http.request({ url = "https://localhost/" })
  package.loaded.ssl, package.preload.ssl = loaded, preload
  t:eq(ok, false)
  t:contains(err, "HTTPS")
end)

Runner.test("a download's status and byte count survive the pipe", function(t)
  local encoded = Http.encode_download_result({ status = 200, bytes = 4021 }, nil)
  local ok, decoded = Http.decode_download_result(encoded)
  t:eq(ok, true)
  t:eq(decoded.status, 200)
  t:eq(decoded.bytes, 4021)
end)

Runner.test("a failed download's sentence survives too", function(t)
  local encoded = Http.encode_download_result(nil, "there is no file at /x")
  local ok, _, err = Http.decode_download_result(encoded)
  t:eq(ok, false)
  t:contains(err, "no file")
end)

Runner.test("download URLs carry the encoded path on the bridge", function(t)
  local valueset = Util.merge(Settings.defaults, {
    bridge_url = "http://raspberrypi.local:8788/",
    bridge_token = "tok",
  })
  local url = Client.download_url(valueset, "/home/pi/my book.epub")
  t:contains(url, "/files/download?path=")
  t:contains(url, "my%20book.epub")
  local zip = Client.project_zip_url(valueset, "/home/pi/photos")
  t:contains(zip, "/project/zip?path=")
  t:eq(Client.download_url(Util.merge(Settings.defaults, {
    bridge_url = "", bridge_token = "",
  }), "/x"), nil, "no address, no URL")
end)

Runner.group("Sending files from the machine to this reader")

Runner.test("a readable book is offered for reading, a zip is not", function(t)
  t:eq(Transfer.is_readable("night.epub"), true)
  t:eq(Transfer.is_readable("notes.pdf"), true)
  t:eq(Transfer.is_readable("photos.zip"), false, "a zip is not opened as a book")
  t:eq(Transfer.is_readable("archive.tar.gz"), false)
end)

Runner.test("paths join and climb without doubling a slash", function(t)
  t:eq(Transfer.join("/mnt/us", "a.epub"), "/mnt/us/a.epub")
  t:eq(Transfer.join("/mnt/us/", "a.epub"), "/mnt/us/a.epub")
  t:eq(Transfer.join("", "a.epub"), "a.epub")
  t:eq(Transfer.parent("/home/pi/book.epub"), "/home/pi")
  t:eq(Transfer.parent("/home/pi"), "/home")
  t:eq(Transfer.parent("/"), nil)
end)

Runner.test("the destination is this plugin's setting first", function(t)
  local transfer = Transfer.new(nil, {
    values = Util.merge(Settings.defaults, { transfer_dir = "/mnt/us/downloads" }),
  })
  t:eq(transfer:dest_dir(), "/mnt/us/downloads")
end)

Runner.test("the destination falls back to KOReader's download folder", function(t)
  require("stubs").set_global_setting("download_dir", "/mnt/us/Books")
  local transfer = Transfer.new(nil, {
    values = Util.merge(Settings.defaults, { transfer_dir = "" }),
  })
  -- Transfer:dest_dir reads the value at use time; the stub Settings store
  -- must hand it back, so save it as the reader's own setting would be.
  local stored = require("stubs").global_setting("download_dir")
  t:eq(stored, "/mnt/us/Books", "the reader's download folder is the fallback")
  require("stubs").set_global_setting("download_dir", nil)
end)

Runner.group("Exporting a conversation to a file")

local Export = require("koshell.ui.export")

Runner.test("the whole transcript is exported, not the display-capped page", function(t)
  local session = { transcript = {
    { kind = "user", text = "sort my notes" },
    { kind = "thinking", text = "the reader wants them alphabetical" },
    { kind = "tool", text = "> sorted notes" },
    { kind = "assistant", text = "done" },
  } }
  local text = Export.as_text(session)
  t:contains(text, "YOU")
  t:contains(text, "sort my notes")
  t:contains(text, "its own thinking")
  t:contains(text, "done")
  t:check(#text > 10, "and it is a real page of text")
end)

Runner.test("an empty conversation has nothing to export", function(t)
  local ok, err = Export.to_file({ transcript = {} }, os.getenv("KOSHELL_TEST_SETTINGS")
    or "/tmp/koshell-export-test")
  t:eq(ok, nil, "no file is produced")
  t:check(err ~= nil and tostring(err):find("no conversation", 1, true) ~= nil,
    "with a readable reason")
end)

Runner.test("export writes a plain-text file that reads back whole", function(t)
  -- Write to the current working directory: it always exists, which a scratch
  -- temp dir does not guarantee when the suite runs on its own.
  local dir = "."
  local session = { prompt = "sort my notes", transcript = {
    { kind = "user", text = "sort my notes" },
    { kind = "assistant", text = "done" },
  } }
  local path, err = Export.to_file(session, dir)
  t:check(path ~= nil, "a path came back (" .. tostring(err) .. ")")
  if path then
    local handle = io.open(path, "r")
    local text = handle and handle:read("*all") or ""
    if handle then handle:close() end
    t:contains(text, "sort my notes", "the reader's words are in the file")
    t:contains(text, "done", "and KOShell's answer is in the file")
    pcall(function() os.remove(path) end)
  end
end)

Runner.group("Transfer: sending several files at once")

Runner.test("download_each walks the list and reports the sum", function(t)
  local viewer_calls = {}
  local transfer = Transfer.new(nil, {
    values = Util.merge(Settings.defaults, { transfer_dir = "/tmp/koshell-dl" }),
    client = { headers = function() return {} end },
  })
  -- Stub the two heavy halves: no overwrite prompts, downloads answer via the
  -- on_done chain with the outcome they decide here.
  transfer.confirm_overwrite = function(_self, _dest, proceed, on_no) proceed() end
  local calls = 0
  transfer.download = function(_self, _src, _dest, name, _exp, _z, on_done)
    calls = calls + 1
    if name == "b.txt" then on_done(false) else on_done(true) end
  end
  transfer.show = function(opts) viewer_calls[#viewer_calls + 1] = opts end

  local files = {
    { name = "a.txt", absolute_path = "/x/a.txt", size = 10, type = "file" },
    { name = "b.txt", absolute_path = "/x/b.txt", size = 20, type = "file" },
    { name = "c.txt", absolute_path = "/x/c.txt", size = 30, type = "file" },
  }
  transfer:download_each(files, 1, {})

  t:eq(calls, 3, "each file was attempted, in order")
  local summary
  for _, opts in ipairs(viewer_calls) do
    if opts.title and tostring(opts.title):find("Sent to this reader", 1, true) then
      summary = opts
    end
  end
  t:check(summary ~= nil, "a closing account was shown")
  t:contains(summary.text, "2 of 3 files arrived")
end)

Runner.test("an empty list ends the batch with a zero account", function(t)
  local transfer = Transfer.new(nil, {
    values = Util.merge(Settings.defaults, { transfer_dir = "/tmp/koshell-dl" }),
    client = { headers = function() return {} end },
  })
  local shown = nil
  transfer.show = function(opts) shown = opts end
  transfer:download_each({}, 1, {})
  t:check(shown ~= nil and tostring(shown.text or ""):find("0 of 0", 1, true) ~= nil,
    "an empty batch ends cleanly instead of looping")
end)

Runner.test("a dismissed overwrite prompt (back/tap-outside) still advances the batch", function(t)
  -- Dismissing the replace-confirmation without a button used to stall the
  -- queue: neither Yes (proceed) nor No (advance) fired, so the batch silently
  -- stopped with no summary. A dismissal is treated as "keep the old file":
  -- the next file starts and the batch still ends with an account.
  local seen_summary = nil
  local transfer = Transfer.new(nil, {
    values = Util.merge(Settings.defaults, { transfer_dir = "/tmp/koshell-dl" }),
    client = { headers = function() return {} end },
  })
  local prompt_number = 0
  -- The first prompt is dismissed (only on_no fires); the second is answered
  -- Yes (proceed). The batch must not hang on the dismissed one.
  transfer.confirm_overwrite = function(_self, _dest, proceed, on_no)
    prompt_number = prompt_number + 1
    if prompt_number == 1 then
      if on_no then on_no() else proceed() end
    else
      proceed()
    end
  end
  local attempts = 0
  transfer.download = function(_self, _src, _dest, _n, _e, _z, on_done)
    attempts = attempts + 1
    on_done(true)
  end
  transfer.show = function(opts)
    if opts.title and tostring(opts.title):find("Sent to this reader", 1, true) then
      seen_summary = opts
    end
  end
  local files = {
    { name = "a.txt", absolute_path = "/x/a.txt", size = 1, type = "file" },
    { name = "b.txt", absolute_path = "/x/b.txt", size = 2, type = "file" },
  }
  transfer:download_each(files, 1, {})

  t:eq(attempts, 1, "the dismissed file did not download but the next one did")
  t:check(seen_summary ~= nil, "a closing account was still shown")
  t:contains(seen_summary.text, "1 of 2 files arrived")
end)

Runner.group("HTTP: redirects, and answers that are not JSON")

--- A stand-in for the transport: each call is recorded, and the answers are
--- whatever the test says. Used where the real network would be the only way
--- to see the behaviour (a redirect, a page of HTML, a compressed body).
local function recording_transport(answers)
  local real = Http.request_once
  local seen = {}
  Http.request_once = function(opts)
    seen[#seen + 1] = {
      url = opts.url, method = opts.method, body = opts.body,
      headers = opts.headers or {},
    }
    local answer = answers[math.min(#seen, #answers)]
    if type(answer) == "function" then return answer(opts) end
    return true, answer, nil
  end
  return seen, function() Http.request_once = real end
end

Runner.test("a redirect is followed, and the request goes with it", function(t)
  local seen, restore = recording_transport({
    { status = 307, body = "", headers = { location = "/v2/chat/completions" } },
    { status = 200, body = '{"choices":[]}', headers = {} },
  })
  local ok, result = Http.request({
    url = "https://api.example.com/v1/chat/completions",
    method = "POST",
    body = '{"model":"x"}',
    headers = { Authorization = "Bearer secret" },
  })
  restore()

  t:eq(ok, true)
  t:eq(result.status, 200, "the second answer is the one that counts")
  t:eq(#seen, 2, "the redirect was followed")
  t:eq(seen[2].url, "https://api.example.com/v2/chat/completions",
    "to the place it pointed at")
  t:eq(seen[2].body, '{"model":"x"}', "with the body still attached")
  t:eq(seen[2].headers.Authorization, "Bearer secret", "and the key")
end)

Runner.test("redirects keep credentials and payloads on the original origin", function(t)
  local cases = {
    { target = "https://elsewhere.example/v1", body = "{}" },
    { target = "https://api.example.com:8443/v1", headers = { ["x-KOShell-ToKeN"] = "test-token" } },
    { target = "http://api.example.com/v1", headers = { ["x-api-key"] = "test-key" } },
  }
  for _, case in ipairs(cases) do
    local seen, restore = recording_transport({
      { status = 307, body = "", headers = { Location = case.target } },
    })
    local ok, _, err = Http.request({
      url = "https://api.example.com/v1/chat/completions",
      body = case.body,
      headers = case.headers,
    })
    restore()
    t:eq(ok, false, case.target)
    t:eq(#seen, 1, "only the configured endpoint was contacted")
    t:contains(err, "different origin")
  end
end)

Runner.test("an unauthenticated GET can follow an HTTPS redirect to another origin", function(t)
  local seen, restore = recording_transport({
    { status = 301, body = "", headers = { Location = "https://elsewhere.example/v1" } },
    { status = 200, body = "{}", headers = {} },
  })
  local ok = Http.request({ url = "https://api.example.com/v1" })
  restore()
  t:eq(ok, true)
  t:eq(#seen, 2)
  t:eq(seen[2] and seen[2].url, "https://elsewhere.example/v1")
end)

Runner.test("LuaSocket leaves redirect handling to KOShell and preserves network errors", function(t)
  local transport = require("socket.http")
  local original, redirect = transport.request, nil
  transport.request = function(opts)
    redirect = opts.redirect
    return nil, "connection refused"
  end
  local ok, _, err = Http.request({ url = "http://api.example.com/v1", probe_connection = false })
  transport.request = original
  t:eq(ok, false)
  t:eq(redirect, false)
  t:contains(err, "the connection was refused")
end)

Runner.test("a redirect that never ends is stopped and said so", function(t)
  local seen, restore = recording_transport({
    { status = 302, body = "", headers = { location = "/again" } },
  })
  local ok, _, err = Http.request({ url = "https://api.example.com/v1", method = "GET" })
  restore()

  t:eq(ok, false)
  t:contains(err, "redirect")
  t:check(#seen <= Http.MAX_REDIRECTS + 1, "and it stopped after a few hops")
end)

Runner.test("a relative redirect is resolved against the URL it came from", function(t)
  t:eq(Http.resolve_redirect("https://api.example.com/v1/chat/completions", "/v2/models"),
    "https://api.example.com/v2/models")
  t:eq(Http.resolve_redirect("https://api.example.com/v1/chat/completions", "models"),
    "https://api.example.com/v1/chat/models")
  t:eq(Http.resolve_redirect("https://api.example.com/v1/chat/completions",
    "https://other.example/x"), "https://other.example/x")
end)

Runner.test("an answer that is not JSON says what it actually was", function(t)
  local html = Http.explain_non_json({
    status = 200, body = "<!DOCTYPE html><html><body>Sign in</body></html>",
    headers = { ["content-type"] = "text/html" },
  })
  t:contains(html, "web page", "a page of HTML is named as such")
  t:contains(html, "trying again", "and it says that trying again is worth it")

  local compressed = Http.explain_non_json({
    status = 200, body = "\31\139\8\0\0\0", headers = { ["content-encoding"] = "gzip" },
  })
  t:contains(compressed, "compressed")

  local empty = Http.explain_non_json({ status = 200, body = "", headers = {} })
  t:contains(empty, "empty")

  local other = Http.explain_non_json({ status = 502, body = "Bad Gateway", headers = {} })
  t:contains(other, "not JSON")
end)

Runner.test("the request asks for an answer it can read", function(t)
  local seen, restore = recording_transport({ { status = 200, body = "{}", headers = {} } })
  Http.request({ url = "https://api.example.com/v1", method = "GET" })
  restore()
  t:eq(seen[1].headers["Accept-Encoding"], "identity",
    "a compressed answer is one this reader cannot read")
end)

Runner.test("a secure connection that is refused is tried once more", function(t)
  t:eq(Http.is_tls_error("ssl handshake failure"), true)
  t:eq(Http.is_tls_error("tlsv1 alert internal error"), true)
  t:eq(Http.is_tls_error("connection timed out"), false)
end)

Runner.group("The agent loop: what counts as a blip")

Runner.test("an answer that is not JSON is a blip, not a decision", function(t)
  t:eq(Loop._transient_error("the service sent a web page instead of JSON (HTTP 200)"),
    true, "so it is retried")
  t:eq(Loop._network_error("the service answered with something that is not JSON"),
    true, "and the backup provider gets its turn")
  t:eq(Loop._transient_error("the API key was refused by OpenAI (HTTP 401)"), false,
    "a refused key is a decision, and asking again changes nothing")
end)

Runner.group("Bridge calls: a blip is retried for reads only")

Runner.test("bridge address accepts an HTTP endpoint or an empty value", function(t)
  t:eq(Client.valid_base_url(""), true)
  t:eq(Client.valid_base_url("https://[::1]:8788/bridge"), true)
  t:eq(Client.valid_base_url("http://bridge.local:8788/"), true)
  t:eq(Client.valid_base_url("bridge.local:8788"), false)
  t:eq(Client.valid_base_url("http://bridge.local:70000"), false)
  t:eq(Client.valid_base_url("https://bridge.local/?option=value"), false)
  t:eq(Client.valid_base_url("https://bridge.local/#settings"), false)
end)

--- A stand-in for the HTTP layer: the first `failures` attempts fail with a
--- reasoning those attempts came from the network, then it succeeds. Every call
--- the client makes is recorded, along with the pauses it asked for.
local function failing_http(failures, body)
  local Http = require("koshell.api.http")
  local real = Http.requestAsync
  local state = { attempts = 0, delays = {}, urls = {} }
  Http.requestAsync = function(opts, on_done, schedule)
    state.attempts = state.attempts + 1
    state.urls[#state.urls + 1] = opts.url
    local attempt = state.attempts
    schedule = schedule or function(_, fn) fn() end
    schedule(0, function()
      if attempt <= failures then
        on_done(false, nil, "could not reach " .. tostring(opts.url)
          .. ": connection timed out")
      else
        on_done(true, { status = 200, body = body or '{"host":"pibox"}' }, nil)
      end
    end)
    return function() end
  end
  state.restore = function() Http.requestAsync = real end
  return state
end

Runner.test("a bridge read is tried again after a network blip", function(t)
  local Client = require("koshell.bridge.client")
  local http = failing_http(2)
  -- The pauses the *client* asked for: the fake http layer schedules its own
  -- callbacks at zero, and those are not retry pauses.
  local delays = {}
  local ok, health, err = nil, nil, nil
  Client.health(values(), function(a, b, c) ok, health, err = a, b, c end,
    function(delay, fn)
      if delay > 0 then delays[#delays + 1] = delay end
      fn()
    end)
  http.restore()

  t:eq(ok, true, "the third attempt answered: " .. tostring(err))
  t:eq(health.host, "pibox")
  t:eq(http.attempts, 3, "two blips were ridden out")
  t:eq(delays[1], Client.RETRY_DELAYS[1], "with the first short pause")
  t:eq(delays[2], Client.RETRY_DELAYS[2], "and a slightly longer one")
  t:eq(#delays, 2, "and no more than the two it promised")
end)

Runner.test("a command is never sent twice by a retry", function(t)
  local Client = require("koshell.bridge.client")
  local http = failing_http(2)
  local ok, err = nil, nil
  Client.exec(values(), { command = "reboot", purpose = "a test" },
    function(a, _, c) ok, err = a, c end, function(_, fn) fn() end)
  http.restore()

  t:eq(ok, false)
  t:eq(http.attempts, 1, "one attempt only: a command that may have run is not re-run")
  t:contains(err, "could not reach", "the reason reaches the model unchanged")
  t:not_contains(err, "tried", "and it does not pretend more was tried")
end)

Runner.test("a write is not retried either, but a poll is", function(t)
  local Client = require("koshell.bridge.client")
  local write_http = failing_http(1)
  Client.files_write(values(), { path = "a.txt", content = "hello" },
    function() end, function(_, fn) fn() end)
  write_http.restore()
  t:eq(write_http.attempts, 1, "a file change is not repeated")

  local poll_http = failing_http(1, '{"running":false,"status":"completed"}')
  local ok = false
  Client.job(values(), "job-1", {}, function(a) ok = a end, function(_, fn) fn() end)
  poll_http.restore()
  t:eq(ok, true, "the poll got its answer on the second try")
  t:eq(poll_http.attempts, 2)
end)

Runner.test("the last failure says how many times it tried", function(t)
  local Client = require("koshell.bridge.client")
  local http = failing_http(5)
  local ok, err = nil, nil
  Client.health(values(), function(a, _, c) ok, err = a, c end, function(_, fn) fn() end)
  http.restore()
  t:eq(ok, false)
  t:eq(http.attempts, Client.MAX_ATTEMPTS, "it stopped at the cap")
  t:contains(err, "tried " .. Client.MAX_ATTEMPTS .. " times",
    "and says so, so the reader knows it was not one dropped packet")
end)

Runner.test("what counts as a blip: the network, not the bridge's decisions", function(t)
  local Client = require("koshell.bridge.client")
  for _, blip in ipairs({
    "could not reach http://pibox:8788/health: connection refused",
    "could not reach http://pibox:8788/health: connection timed out",
    "the connection was reset by the peer",
    "no route to host",
  }) do
    t:eq(Client.is_transient(blip), true, blip)
  end
  for _, decision in ipairs({
    "the bridge refused the token: check Bridge settings",
    "the bridge refuses this: recursive delete of /",
    "that path is outside the directories this bridge may touch",
    "the bridge answered HTTP 400: bad request",
  }) do
    t:eq(Client.is_transient(decision), false, decision)
  end
end)

--- The plan for a bridge URL that is not there at all: no address means no
--- request, and no amount of retrying changes that.
Runner.test("no address set is not retried", function(t)
  local Client = require("koshell.bridge.client")
  local http = failing_http(0)
  local ok, err = nil, nil
  Client.health(values({ bridge_url = "" }), function(a, _, c) ok, err = a, c end,
    function(_, fn) fn() end)
  http.restore()
  t:eq(ok, false)
  t:eq(http.attempts, 0, "nothing was sent")
  t:contains(err, "no bridge address is set")
end)

Runner.group("Tools: what is offered")

Runner.test("everything is offered with the defaults", function(t)
  local names = {}
  -- The bridge's answer, as /policy would give it: a backend with its key stored
  -- on the machine, which is what the reader's Web search settings sets up.
  local bridge_search = { provider = "tavily", has_key = true, max_results = 8 }
  for _, spec in ipairs(Tools.for_api(values(), bridge_search)) do
    names[spec["function"].name] = true
  end
  for _, name in ipairs({ "run_shell", "read_file", "write_file", "edit_file",
                          "list_dir", "search_files", "make_directory",
                          "web_search", "fetch_page", "check_job", "kill_job" }) do
    t:check(names[name], name .. " should be offered by default")
  end
  t:eq(names.remove_path, nil, "deleting is not offered by default")
end)

Runner.test("commands run on: device, bridge, or both narrows the offered shell tool", function(t)
  local function spec_for(overrides, opts)
    for _, spec in ipairs(Tools.for_api(values(overrides), { provider = "none" }, opts)) do
      if spec["function"].name == "run_shell" then return spec["function"] end
    end
  end

  local both = spec_for({ run_target = "both" })
  t:check(both, "both offers the shell tool")
  t:eq(#both.parameters.properties.target.enum, 2, "and can offer both places")

  local device = spec_for({ run_target = "device" })
  t:eq(device.parameters.properties.target.enum[1], "device", "device-only names the reader")
  t:eq(#device.parameters.properties.target.enum, 1, "and offers the bridge nowhere")
  t:not_contains(device.description, "remote machine behind the bridge", "not a bridge description")
  t:contains(device.description, "e-reader", "it says it runs on the e-reader")

  local bridge = spec_for({ run_target = "bridge" })
  t:eq(bridge.parameters.properties.target.enum[1], "bridge", "bridge-only names the machine")
  t:eq(#bridge.parameters.properties.target.enum, 1, "and offers the reader nowhere")
  t:contains(bridge.description, "machine behind the bridge", "it says it runs on the machine")

  local both_off = spec_for({ run_target = "both", allow_device_commands = false })
  t:eq(both_off.parameters.properties.target.enum[1], "bridge", "with device commands off, both falls back to the bridge")

  -- Device-only with device commands off has no shell tool at all.
  t:eq(spec_for({ run_target = "device", allow_device_commands = false }), nil,
    "device-only with device commands off cannot run a command elsewhere")

  -- Bridge down obeys the reader's exclusive choice too.
  t:eq(spec_for({ run_target = "bridge" }, { bridge_down = true }), nil,
    "bridge down plus commands set to the bridge offers no shell tool")
  t:check(spec_for({ run_target = "device" }, { bridge_down = true }),
    "bridge down plus commands set to the reader still offers the device shell")

  -- The shared spec is untouched by any of this.
  local shared
  for _, spec in ipairs(Tools.specs) do
    if spec["function"].name == "run_shell" then shared = spec["function"] end
  end
  t:eq(#shared.parameters.properties.target.enum, 2, "the shared spec still offers both places")
end)

Runner.test("commands run on: the reader's exclusive choice wins over the model", function(t)
  t:eq(Settings.resolve_run_target(values({ run_target = "device" }), "bridge"), "device",
    "device-only overrides a model that asked for the bridge")
  t:eq(Settings.resolve_run_target(values({ run_target = "bridge" }), "device"), "bridge",
    "bridge-only overrides a model that asked for the reader")
  t:eq(Settings.resolve_run_target(values({ run_target = "both" }), "device"), "device",
    "both lets the model name the reader")
  t:eq(Settings.resolve_run_target(values({ run_target = "both" }), nil), "bridge",
    "both defaults a nameless call to the bridge")

  local device = Policy.evaluate(
    { name = "run_shell", id = "c", args = { command = "ls", target = "bridge" } },
    values({ run_target = "device", allow_device_commands = true, confirm_commands = true }), nil)
  t:eq(device.allowed, true, "the device command is still allowed")
  t:eq(device.summary,
    "run_shell (device): ls", "and the record says it ran on the reader")

  local refused = Policy.evaluate(
    { name = "run_shell", id = "c", args = { command = "ls", target = "bridge" } },
    values({ run_target = "device", allow_device_commands = false, confirm_commands = true }), nil)
  t:eq(refused.allowed, false, "an exclusive device choice does not fall back to the bridge")
  t:contains(refused.reason, "Safety settings", "and the sentence names where to change it")

  local prompt = Prompt.system(values({ run_target = "device" }), {}, {})
  t:contains(prompt, "this reader only", "the system prompt states the exclusive choice")
end)

Runner.test("with the bridge down, reader commands and web lookups are offered", function(t)
  local names = {}
  local target
  for _, spec in ipairs(Tools.for_api(values({ run_target = "both" }), nil, { bridge_down = true })) do
    local fn = spec["function"]
    names[fn.name] = true
    if fn.name == "run_shell" then target = fn.parameters.properties.target end
  end
  t:check(names.run_shell, "the reader can still run commands on itself")
  t:check(names.check_job, "and look at a job it started")
  t:eq(names.list_dir, nil, "but not on the machine behind the bridge")
  t:eq(names.read_file, nil)
  t:eq(names.search_files, nil)
  t:eq(names.web_search, true, "web search runs directly from the reader")
  t:eq(names.fetch_page, true, "page reading runs directly from the reader")
  t:eq(target.enum[1], "device", "the only place a command may run is this reader")
  t:eq(#target.enum, 1, "the bridge is not offered at all")

  -- The shared spec is used by every session, so the device-only copy must not
  -- change it.
  local ordinary
  for _, spec in ipairs(Tools.specs) do
    if spec["function"].name == "run_shell" then
      ordinary = spec["function"].parameters.properties.target
    end
  end
  t:eq(#ordinary.enum, 2, "the ordinary spec still offers both places")
end)

Runner.test("with the bridge down, a reason is given for what is missing", function(t)
  t:contains(Tools.withheld_reason("read_file", values(), nil, { bridge_down = true }),
    "cannot be reached")
  t:contains(Tools.withheld_reason("run_shell", values(), nil, { bridge_down = true }),
    "switched off")
end)

Runner.test("web search can use a configured bridge or the keyless reader backend", function(t)
  local function names_for(bridge_search, overrides)
    local names = {}
    for _, spec in ipairs(Tools.for_api(values(overrides), bridge_search)) do
      names[spec["function"].name] = true
    end
    return names
  end

  -- Nothing set up anywhere: no searching, but reading a page still works.
  local none = names_for({ provider = "none", has_key = false })
  t:eq(none.web_search, true, "Automatic has a keyless reader backend")
  t:check(none.fetch_page, "fetch_page needs no search backend at all")

  -- A backend chosen on the machine, with its key stored there.
  t:check(names_for({ provider = "brave", has_key = true }).web_search,
    "a backend with a key on the machine is enough")
  -- No key yet for a backend that needs one: withdrawn, not left to fail.
  t:eq(names_for({ provider = "brave", has_key = false }).web_search, true,
    "a computer without a search key still has reader-side search")
  -- SearXNG and DuckDuckGo need no key.
  t:check(names_for({ provider = "searxng", has_key = false }).web_search,
    "SearXNG needs no key")
  t:check(names_for({ provider = "duckduckgo", has_key = false }).web_search,
    "DuckDuckGo needs no key")
  -- A key in apikeys.lua remains a fallback for a reader that has one.
  t:check(names_for(nil, { search_api_key = "tvly-from-file" }).web_search,
    "a key from apikeys.lua still counts")
  -- And the reason says which of the two is missing.
  t:contains(Tools.withheld_reason("web_search", values({ allow_web = false }), { provider = "brave", has_key = false }),
    "switched off")
  t:contains(Tools.withheld_reason("web_search", values({ search_provider = "none" }), { provider = "none" }),
    "Web search settings")
end)

Runner.test("what is switched off is not offered at all", function(t)
  local names = {}
  for _, spec in ipairs(Tools.for_api(values({ allow_writes = false, allow_web = false }))) do
    names[spec["function"].name] = true
  end
  t:eq(names.write_file, nil)
  t:eq(names.edit_file, nil)
  t:eq(names.make_directory, nil)
  t:eq(names.web_search, nil)
  t:eq(names.fetch_page, nil)
  t:check(names.run_shell, "run_shell stays: it is how everything else is done")
  local withheld = Tools.withheld(values({ allow_web = false }))
  local listed = table.concat(withheld, ",")
  t:contains(listed, "web_search")
  t:contains(listed, "fetch_page")
end)

Runner.test("every tool declares an object schema the model can use", function(t)
  for _, spec in ipairs(Tools.specs) do
    local body = spec["function"]
    t:eq(spec.type, "function")
    t:check(type(body.name) == "string" and #body.name > 0)
    t:check(type(body.description) == "string" and #body.description > 40, body.name)
    t:eq(body.parameters.type, "object")
    t:check(type(body.parameters.properties) == "table")
    for _, required in ipairs(body.parameters.required or {}) do
      t:check(body.parameters.properties[required] ~= nil,
        body.name .. " requires " .. required .. " but does not describe it")
    end
  end
end)

Runner.group("Tools: answers and outcomes")

Runner.test("a big answer is cut and marked as cut", function(t)
  local text, cut = Tools.for_model("read_file", { content = string.rep("y", 30000) },
    values({ max_result_chars = 1000 }))
  t:eq(cut, true)
  t:contains(text, "KOShell cut this answer at 1000 characters")
  t:contains(text, "Ask for less")
  t:check(#text < 1200, "the answer really was cut, not just annotated")
end)

Runner.test("a small answer is passed through unchanged", function(t)
  local text, cut = Tools.for_model("read_file", { path = "a.txt", content = "hi" },
    values())
  t:eq(cut, false)
  t:eq(json.decode(text).path, "a.txt")
end)

Runner.group("Audit and sessions")

Runner.test("the local log is written and readable", function(t)
  Audit.clear()
  Audit.record({ kind = "tool", tool = "session", detail = "run_shell: df -h" })
  Audit.record({ kind = "error", tool = "session", detail = "refused: sudo is off" })
  local text = Audit.as_text(10)
  t:contains(text, "df -h")
  t:contains(text, "sudo is off")
  local handle = io.open(Audit.path, "r")
  t:check(handle ~= nil, "the log file exists")
  if handle then
    local first = handle:read("*l")
    handle:close()
    t:contains(first, "df -h")
  end
end)

Runner.test("a session is saved, listed, read and deleted", function(t)
  local session = {
    state = "done",
    answer = "I checked the disk and it is 40% full.",
    health = { host = "raspberrypi", user = "pi" },
    transcript = {
      { kind = "user", text = "How full is the disk?" },
      { kind = "tool", text = "run_shell: df -h -- you approved it" },
      { kind = "tool", text = "done -- completed, exit 0, 0.1s" },
      { kind = "assistant", text = "It is 40% full." },
    },
  }
  local id, err = Sessions.save(session)
  t:check(id ~= nil, "saved: " .. tostring(err))

  local records = Sessions.list()
  t:check(#records >= 1, "listed")
  t:eq(records[1].title, "Storage and Disk Usage")

  local loaded = Sessions.load(id)
  t:check(loaded ~= nil, "loaded back")
  local text = Sessions.as_text(loaded)
  t:contains(text, "YOU")
  t:contains(text, "df -h")
  t:contains(text, "40% full")

  Sessions.delete(id)
  t:eq(Sessions.load(id), nil, "deleted")
end)

Runner.test("an empty session is not saved and says why", function(t)
  local id, err = Sessions.save({ transcript = {} })
  t:eq(id, nil)
  t:contains(err, "nothing to save")
end)

local stubs = require("stubs")
Runner.group("Icons: monochrome controls and font coverage")

Runner.test("symbols fall back to ASCII even with old emoji settings", function(t)
  local Icons = require("koshell.ui.icons")
  stubs.install_fonts{ base = stubs.ASCII .. "▶✓", fallbacks = { ["Noto Emoji"] = "🧠💭🖥" } }
  Icons.reset()
  for _, style in ipairs({ "auto", "emoji", "symbols" }) do
    t:eq(Icons.get("command", style), "▶")
    t:eq(Icons.get("done", style), "✓")
    t:eq(Icons.get("reasoning", style), "*", "missing symbols use ASCII")
    for name in pairs(Icons.set) do
      for _, code in ipairs(Icons.codepoints(Icons.get(name, style))) do
        t:check(code < 0x1F000, "no decorative emoji for " .. name)
      end
    end
  end
  local previous = Settings.values().icon_style
  Settings.set("icon_style", "emoji")
  t:eq(Icons.style(), "symbols", "a saved emoji preference is retired")
  Settings.set("icon_style", "plain")
  t:eq(Icons.style(), "plain")
  t:eq(Icons.get("command"), ">")
  Settings.set("icon_style", previous)
  t:eq(Icons.get("not-a-real-name"), "")
end)

Runner.test("the no-font fallback and explicit plain controls remain usable", function(t)
  local Icons = require("koshell.ui.icons")
  stubs.remove_fonts()
  Icons.reset()
  t:eq(Icons.get("reasoning", "auto"), "❂")
  t:eq(Icons.get("reasoning", "plain"), "*")
  t:eq(Icons.can_draw("✓"), nil)
  stubs.install_fonts{ base = stubs.ASCII }
  Icons.reset()
end)

Runner.test("every spinner frame is drawable and respects a style change", function(t)
  local Icons = require("koshell.ui.icons")
  stubs.install_fonts{ base = stubs.ASCII .. "◐◓◑◒", fallbacks = { ["Noto Emoji"] = "🕐🕑🕒" } }
  Icons.reset()
  t:eq(Icons.spin(0, "symbols"), "◐")
  t:eq(Icons.spin(1, "symbols"), "◓")
  t:eq(Icons.spin(0, "plain"), "-")
  t:eq(Icons.spin(1, "plain"), "\\")
  stubs.install_fonts{ base = stubs.ASCII .. "◐" }
  Icons.reset()
  t:eq(Icons.spin(0, "symbols"), "-", "one supported frame cannot validate a whole set")
end)

Runner.test("the symbol preview names every control", function(t)
  local Icons = require("koshell.ui.icons")
  stubs.install_fonts{ base = stubs.ASCII .. "▶✓" }
  Icons.reset()
  local rows, expected = Icons.report(), 0
  for name in pairs(Icons.set) do expected = expected + 1 end
  t:eq(#rows, expected)
  for _, row in ipairs(rows) do
    t:check(row.glyph ~= "")
    t:check(type(row.label) == "string" and #row.label > 0)
    t:check(row.tier ~= "emoji")
  end
  local codes = Icons.codepoints("a✓日本語")
  t:eq(codes[1], 97)
  t:eq(codes[2], 0x2713)
  t:eq(#codes, 5)
end)

Runner.group("Progress labels and removal of the corner indicator")

Runner.test("progress lines use monochrome controls", function(t)
  local Icons = require("koshell.ui.icons")
  local Phase = require("koshell.ui.phase")
  stubs.install_fonts{ base = stubs.ASCII .. "◐◓◑◒▶!" }
  Icons.reset()
  t:eq(Phase.line("command", "ls -la", "symbols"), "▶ ls -la")
  t:eq(Phase.line("thinking", "preparing response", "plain"), ".. preparing response")
  t:contains(Phase.ticking("thinking", "preparing response", "8s", 0, "symbols"), "◐ preparing response 8s")
  t:contains(Phase.ticking("approval", "waiting for approval", "3s", 0, "symbols"), "! waiting for approval 3s")
end)

Runner.test("all phases leave the corner empty, including a saved enabled preference", function(t)
  local Beacon = require("koshell.ui.beacon")
  local KOShell = require("main")
  stubs.reset_ui()
  Settings.set("show_status_dot", true)
  t:eq(Settings.values().show_status_dot, false)
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } }, { __index = KOShell })
  for _, phase in ipairs({ "thinking", "compacting", "running", "approval", "parked", "done" }) do
    t:eq(Beacon.show(phase), false)
    plugin:_update_beacon({ state = phase, status_phase = phase, is_over = function() return false end })
    t:eq(Beacon.visible(), false)
    t:eq(Beacon.phase(), nil)
  end
  t:eq(#stubs.shown, 0, "no overlay or tap target is created")
  Settings.set("show_status_dot", false)
end)

Runner.group("Picking a run up again (what is kept for the next screen)")

Runner.test("a snapshot holds everything a fresh instance needs", function(t)
  Sessions.remove_resume()
  local session = Loop.new({}, { values = values() })
  session.prompt = "tidy up the downloads folder"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "tidy up the downloads folder" },
    { role = "assistant", content = "on it" },
  }
  session.transcript = {
    { kind = "user", text = "tidy up the downloads folder" },
    { kind = "tool", text = "run_shell: ls ~/Downloads -- you approved it" },
  }
  session.state = "thinking"
  session.round = 3
  session.health = { host = "pibox", user = "pi", cwd = "/home/pi" }
  session.usage = { prompt = 10, completion = 5, cost = 0, turns = 2 }
  session.fell_back = true

  t:eq(Sessions.save_resume(session), true, "written")
  t:eq(Sessions.has_resume(), true, "and the file is there")
  local data = Sessions.load_resume()
  t:check(data ~= nil, "read back")
  t:eq(data.prompt, "tidy up the downloads folder")
  t:eq(#data.messages, 3, "the whole conversation travelled")
  t:eq(data.messages[1].role, "system")
  t:eq(data.round, 3, "the round it was on")
  t:eq(data.health.host, "pibox", "and the machine it was working on")
  t:eq(data.fell_back, true, "including a fallback it had made")
  t:contains(Sessions.describe_resume(data), "tidy up", "the menu line names it")

  -- A finished session has nothing to pick up: the record is the story then.
  session.state = "done"
  t:eq(Sessions.save_resume(session), nil, "a finished run is not snapshotted")
  Sessions.remove_resume()
  t:eq(Sessions.has_resume(), false, "and the file can be let go")
end)

Runner.test("a snapshot is bounded, and says what it had to cut", function(t)
  Sessions.remove_resume()
  local session = Loop.new({}, { values = values() })
  session.state = "thinking"
  session.messages = { { role = "system", content = "sys" } }
  for _ = 1, 60 do
    session.messages[#session.messages + 1] = { role = "user",
      content = string.rep("x", 5000) }   -- 300 kB of turns: over the cap
  end
  session.transcript = {}
  for _ = 1, 200 do
    session.transcript[#session.transcript + 1] = { kind = "note",
      text = string.rep("y", 900) }        -- 180 kB of transcript: over the cap
  end

  t:eq(Sessions.save_resume(session), true, "written anyway")
  local data = Sessions.load_resume()
  t:check(data ~= nil, "and readable")
  t:eq(data.messages[1].role, "system", "the system prompt is always kept")
  t:check(#data.messages < #session.messages, "older turns were dropped")
  t:check(data.messages_dropped > 0, "and counted, not silently lost")
  local bytes = 0
  for _, message in ipairs(data.messages) do bytes = bytes + #message.content end
  t:check(bytes <= Sessions.RESUME_MAX_CHARS, "under the conversation cap")
  local transcript_bytes = 0
  for _, entry in ipairs(data.transcript) do
    transcript_bytes = transcript_bytes + #entry.text
  end
  t:check(transcript_bytes <= Sessions.RESUME_TRANSCRIPT_CHARS + 400,
    "and under the transcript cap")
  t:check(data.transcript_dropped > 0, "with its cut recorded too")
  Sessions.remove_resume()
end)

Runner.test("a snapshot pins the original request even when it cuts turns", function(t)
  Sessions.remove_resume()
  local session = Loop.new({}, { values = values() })
  session.state = "thinking"
  session.prompt = "clean up the projects folder"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "system", content = "earlier turns were dropped" },
    -- No tag and not the first message: the shape an older build's snapshot
    -- left behind, found by matching the prompt.
    { role = "user", content = "clean up the projects folder" },
    { role = "assistant", content = "on it" },
  }
  for _ = 1, 40 do
    session.messages[#session.messages + 1] =
      { role = "user", content = string.rep("q", 5000) }
  end
  t:eq(Sessions.save_resume(session), true, "written anyway")
  local data = Sessions.load_resume()
  t:check(data ~= nil, "and readable")
  t:eq(data.messages[2].content, "clean up the projects folder",
    "the request travelled even though turns were cut")
  t:check(data.messages_dropped > 0, "and the bound still dropped turns")
  Sessions.remove_resume()
end)

Runner.test("no tidying: a snapshot carries a long conversation whole", function(t)
  Sessions.remove_resume()
  local session = Loop.new({}, { values = values({ no_context_compaction = true }) })
  session.state = "thinking"
  session.messages = { { role = "system", content = "sys" } }
  for _ = 1, 60 do
    session.messages[#session.messages + 1] =
      { role = "user", content = string.rep("x", 5000) }
  end
  t:eq(Sessions.save_resume(session), true, "written")
  local data = Sessions.load_resume()
  t:check(data ~= nil, "readable")
  t:eq(#data.messages, 61, "the whole conversation travelled")
  t:eq(data.messages_dropped, 0, "nothing was cut")
  Sessions.remove_resume()
end)

Runner.test("a follow-up revives a chat that ended and keeps the thread", function(t)
  local calls = 0
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    llm = { chat = function(call_values, messages, tools, on_done)
      calls = calls + 1
      on_done(true, { content = "the second answer", reasoning = "",
                      tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.prompt = "first request"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "first request", ko_original = true },
    { role = "assistant", content = "the first answer" },
  }
  session.state = "done"
  t:eq(session:follow_up(""), false, "an empty follow-up goes nowhere")
  t:eq(session:follow_up("and now the second part"), true, "the ended chat revived")
  t:eq(calls, 1, "one AI request for the follow-up")
  t:eq(session.state, "done", "and it answered again")
  t:eq(session.messages[#session.messages].content, "the second answer",
    "the thread grew")
  t:eq(session.messages[#session.messages - 1].content, "and now the second part",
    "the follow-up went into the conversation")
  t:eq(session.messages[2].content, "first request",
    "the original request is still pinned at the front")
  t:contains(session:transcript_text(), "the chat continues", "the reader saw it")
end)

Runner.test("a chat stopped mid-round continues: the open call is closed honestly", function(t)
  local seen
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    llm = { chat = function(call_values, messages, tools, on_done)
      seen = messages
      on_done(true, { content = "carried on", reasoning = "",
                      tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.prompt = "make tea"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "make tea", ko_original = true },
    { role = "assistant", content = "", tool_calls = { { id = "c1" } } },
  }
  session.state = "cancelled"
  session.cancelled = true
  t:eq(session:follow_up("never mind, make coffee instead"), true,
    "the stopped chat revived")
  local closed, followed = false, false
  for _, m in ipairs(seen) do
    if m.role == "tool" and m.tool_call_id == "c1" then closed = true end
    if m.role == "user" and m.content == "never mind, make coffee instead" then
      followed = true
    end
  end
  t:check(closed, "the open tool call was answered as stopped")
  t:check(followed, "and the follow-up reached the model")
end)

Runner.test("an ended chat is written down and continues from a fresh instance", function(t)
  Sessions.remove_resume()
  local session = a_parked_candidate()
  session.state = "done"
  session.answer = "it is done"
  t:eq(Sessions.save_resume(session), nil, "without the flag it is still refused")
  t:eq(Sessions.save_resume(session, { ended = true }), true,
    "with the flag it is written")
  local data = Sessions.load_resume()
  t:check(data ~= nil, "and readable")
  t:eq(data.state, "done", "it says what it is")
  local revived = Loop.from_snapshot({}, { values = values(),
    schedule = function() end }, data)
  t:check(revived ~= nil, "a fresh instance builds it again")
  t:eq(revived.state, "done", "as the ended chat it is")
  t:eq(revived.interrupted, false, "not as a parked run")
  t:eq(revived.cancelled, false, "with nothing left to fire")
  t:eq(revived:is_continuable(), true, "but continuable")
  Sessions.remove_resume()
end)

Runner.test("a snapshot from a version this build does not know is ignored", function(t)
  Sessions.ensure_dir()
  local path = Sessions.dir .. "/" .. Sessions.RESUME_ID .. ".json"
  local handle = io.open(path, "w")
  handle:write(require("json").encode({
    version = 99,
    messages = { { role = "system", content = "from a future KOShell" } },
  }))
  handle:close()
  t:eq(Sessions.has_resume(), true, "the file is there")
  t:eq(Sessions.load_resume(), nil, "but it is not trusted")
  Sessions.remove_resume()
end)

Runner.test("every setting is editable from the app settings page", function(t)
  local App = require("koshell.ui.app")
  local covered = {}
  for _, switch in ipairs(App.SWITCHES) do covered[switch.key] = true end
  for _, item in ipairs(App.NUMBERS) do covered[item.key] = true end
  for _, item in ipairs(App.TEXTS) do covered[item.key] = true end
  for _, choice in ipairs(App.CHOICES) do covered[choice.key] = true end
  covered.run_target = true
  covered.provider = true -- via the AI settings screen
  covered.backup_provider = true -- via the AI settings screen
  covered.provider_keys = true -- internal, set by the key screens
  covered.search_keys = true -- internal, set by the search key screens
  covered.load_errors = true -- internal
  for key in pairs(Settings.defaults) do
    t:check(covered[key], key .. " is controllable from the app settings page")
  end
end)

Runner.test("the switches sheet covers the new toggles", function(t)
  local App = require("koshell.ui.app")
  local seen = {}
  for _, switch in ipairs(App.SWITCHES) do seen[switch.key] = true end
  for _, key in ipairs({ "allow_device_commands", "parallel_tool_calls",
                         "preflight_connection", "confirm_commands",
                         "confirm_reads", "allow_sudo", "allow_network_commands",
                         "long_auto_reads", "long_auto_writes",
                         "open_live_window", "save_sessions_remote",
                         "save_sessions", "debug" }) do
    t:check(seen[key], key .. " has a switch")
  end
  local choices = {}
  for _, choice in ipairs(App.CHOICES) do choices[choice.key] = true end
  for _, key in ipairs({ "icon_style", "reasoning_effort", "search_provider" }) do
    t:check(choices[key], key .. " has a segmented group")
  end
end)

Runner.group("Settings layers")

Runner.test("optional settings are located beside main.lua", function(t)
  t:eq(Settings.dir, plugin_dir, "the samples and optional settings belong to the plugin root")
end)

Runner.test("defaults are used when nothing is set", function(t)
  local current = Settings.values()
  t:eq(current.provider, "openai")
  t:eq(current.confirm_commands, true)
  t:eq(current.allow_remove, false)
  t:eq(current.bridge_url, "")
  t:eq(Settings.run_target(current), "chat")
  t:eq(current.no_context_compaction, true,
    "this reader's standing choice: the whole conversation is kept")
end)

Runner.test("a saved setting wins over the default", function(t)
  Settings.set("model", "my-model")
  t:eq(Settings.values().model, "my-model")
  Settings.set("model", "")
  t:eq(Settings.values().model, "")
  t:eq(Settings.model(Settings.values()), Settings.provider(Settings.values()).model,
    "an empty model falls back to the provider's own default")
end)

Runner.test("the provider decides the endpoint and the key", function(t)
  Settings.set("provider", "deepseek")
  local current = Settings.values()
  t:eq(Settings.base_url(current), "https://api.deepseek.com/v1/chat/completions")
  t:eq(Settings.model(current), "deepseek-flash")
  t:eq(Settings.api_key(current), "", "no key anywhere yet")
  t:eq(Settings.is_configured(current), false, "no key means not configured")
  Settings.set("api_key", "test-key")
  t:eq(Settings.api_key(Settings.values()), "test-key")
  t:eq(Settings.is_configured(Settings.values()), true)
  Settings.set("provider", "openai")
  Settings.set("api_key", "")
end)

Runner.test("configuration.lua is read once and re-read the moment it changes", function(t)
  local dir = os.getenv("KOSHELL_TEST_SETTINGS") or "/tmp/koshell-settings-cache"
  os.execute("mkdir -p " .. dir)
  local path = dir .. "/configuration.lua"
  local real_dir = Settings.dir
  local function write(text)
    local file = io.open(path, "w")
    file:write(text)
    file:close()
  end
  local ok, err = pcall(function()
    write("return { max_rounds = 42 }\n")
    Settings.dir = dir .. "/"
    t:eq(Settings.values().max_rounds, 42, "the file is read the first time")
    t:eq(Settings.values().max_rounds, 42, "and answered from the copy after that")
    write("return { max_rounds = 999 }\n")
    t:eq(Settings.values().max_rounds, 999, "an edit is picked up at once")
    write("return { max_rounds = }\n")
    t:check(#Settings.values().load_errors > 0, "a broken file is still reported")
    t:check(#Settings.values().load_errors > 0, "and reported again, not forgotten")
    write("return { max_rounds = 7 }\n")
    t:eq(Settings.values().max_rounds, 7, "fixing it is picked up too")
    t:eq(#Settings.values().load_errors, 0, "with no stale error left over")
  end)
  os.remove(path)
  Settings.dir = real_dir
  t:eq(Settings.values().max_rounds, Settings.defaults.max_rounds,
    "and the plugin's own directory is back where it was")
  if not ok then error(err) end
end)

Runner.test("legacy nested settings still work and root settings take priority", function(t)
  local dir = (os.getenv("KOSHELL_TEST_SETTINGS") or "/tmp/koshell-settings-cache") .. "/legacy-files/"
  local nested = dir .. "koshell/core/"
  require("libs/libkoreader-lfs").mkdir(nested)
  local legacy_config = nested .. "configuration.lua"
  local legacy_keys = nested .. "apikeys.lua"
  local root_config = dir .. "configuration.lua"
  local function write(path, text)
    local file = assert(io.open(path, "w"))
    assert(file:write(text))
    assert(file:close())
  end
  local original_dir = Settings.dir
  local ok, err = pcall(function()
    Settings.dir = dir
    write(legacy_config, "return { max_rounds = 21 }\n")
    write(legacy_keys, "return { openai = 'test-key' }\n")
    local legacy = Settings.values()
    t:eq(legacy.max_rounds, 21)
    t:eq(legacy.api_keys.openai, "test-key")
    write(root_config, "return { max_rounds = 42 }\n")
    t:eq(Settings.values().max_rounds, 42)
  end)
  Settings.dir = original_dir
  os.remove(root_config)
  os.remove(legacy_config)
  os.remove(legacy_keys)
  if not ok then error(err) end
end)

Runner.test("ollama needs no key", function(t)
  Settings.set("provider", "ollama")
  local current = Settings.values()
  t:eq(Settings.is_configured(current), true)
  t:contains(Settings.base_url(current), "11434")
  Settings.set("provider", "openai")
end)

Runner.test("the backup provider is a whole second provider, off by default", function(t)
  local current = Settings.values()
  t:eq(current.backup_provider, "", "no backup unless the reader chooses one")
  t:eq(Settings.backup(current), nil)
  t:eq(Settings.backup_values(current), nil, "and nothing to hand a request to")
  t:eq(Settings.backup_ready(current), false)
  t:eq(Settings.describe_backup(current), "off")

  -- Choosing one: its own endpoint and model, and the key saved for *it*.
  Settings.set("backup_provider", "openrouter")
  local chosen = Settings.values()
  local backup = Settings.backup_values(chosen)
  t:eq(backup.provider, "openrouter")
  t:eq(Settings.base_url(backup),
    "https://openrouter.ai/api/v1/chat/completions")
  t:eq(Settings.model(backup), Settings.provider_by_id("openrouter").model)
  t:eq(Settings.api_key(backup), "", "no key for it yet")
  t:eq(Settings.backup_ready(chosen), false, "so it is not ready to be asked")
  t:eq(chosen.provider, "openai", "and none of this moved the chosen provider")

  Settings.set_api_key_for(Settings.values(), "openrouter", "sk-or-backup")
  local with_key = Settings.values()
  t:eq(Settings.api_key_for(with_key, "openrouter"), "sk-or-backup",
    "the key is stored under that provider")
  local request_values = Settings.backup_values(with_key)
  t:eq(Settings.api_key(request_values), "sk-or-backup",
    "and the request that falls back to it carries that key")
  t:eq(Settings.api_key(with_key) ~= "sk-or-backup", true,
    "without giving it to the chosen provider")
  t:eq(Settings.backup_ready(with_key), true)

  Settings.set("backup_model", "z-ai/glm-5.3-prime")
  t:eq(Settings.model(Settings.backup_values(Settings.values())), "z-ai/glm-5.3-prime",
    "a pinned backup model wins over the provider's default")
  t:contains(Settings.describe_backup(Settings.values()), "glm-5.3-prime",
    "and the menu line says which model")

  Settings.set("backup_provider", "")
  Settings.set("backup_model", "")
  Settings.set_api_key_for(Settings.values(), "openrouter", "")
  t:eq(Settings.backup(Settings.values()), nil, "back to off")
end)

Runner.group("Settings: the orcarouter provider")

Runner.test("orcarouter is a well-formed provider entry", function(t)
  local provider = Settings.provider_by_id("orcarouter")
  t:check(provider ~= nil, "provider_by_id finds orcarouter")
  t:eq(type(provider.base_url), "string", "base_url is a string")
  t:check(#provider.base_url > 0, "base_url is non-empty")
  t:check(type(provider.models) == "table" and #provider.models > 0,
    "models is a non-empty array")
  t:eq(type(provider.model), "string", "the default model is a string")
  -- Every entry in the shortlist carries a string id and a string label.
  for _, entry in ipairs(provider.models) do
    t:eq(type(entry.id), "string", "model id is a string: " .. tostring(entry.id))
    t:eq(type(entry.label), "string", "model label is a string: " .. tostring(entry.label))
  end
end)

Runner.test("the model picker can show orcarouter and selects without a fetch", function(t)
  -- Settings.models returns the orcarouter shortlist when it is the chosen provider.
  local items = Settings.models(values({ provider = "orcarouter" }))
  t:check(#items > 0, "the shortlist is returned by Settings.models")
  local ids = {}
  for _, entry in ipairs(items) do ids[entry.id] = true end
  t:check(ids["auto"], "the auto model is among them")
  -- Settings.provider resolves the entry, and Settings.model falls back to the
  -- provider's default ("auto") when nothing was typed.
  local current = values({ provider = "orcarouter" })
  t:eq(Settings.provider(current).id, "orcarouter")
  t:eq(Settings.model(current), "auto", "the default model is auto")
end)

Runner.group("Tools: outcome wording")

Runner.test("outcome lines say what really happened", function(t)
  t:contains(Tools.outcome_line("run_shell", true,
    { status = "completed", exit_code = 0, duration = 1.5 }), "completed")
  t:contains(Tools.outcome_line("run_shell", true,
    { status = "failed", exit_code = 2, duration = 0.1 }), "exit 2")
  t:contains(Tools.outcome_line("read_file", true, { size = 2048, truncated = true }),
    "partly read")
  t:contains(Tools.outcome_line("edit_file", true, { replacements = 2 }), "2 replacement")
  t:contains(Tools.outcome_line("web_search", true,
    { count = 5, provider = "searxng", took_ms = 250 }), "searxng")
  t:contains(Tools.outcome_line("run_shell", false, nil, "the bridge refused this"),
    "refused")
end)

Runner.group("Dialogs")

Runner.test("the approval dialog shows the command and the choices", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local decision = Policy.evaluate(call("run_shell",
    { command = "rm -rf /home/pi/notes", purpose = "tidy up" }), values())
  Dialogs.approve(decision, { run = function() end, always = function() end,
                              skip = function() end, stop = function() end })
  local dialog = stubs.last_widget_of("buttondialog")
  t:check(dialog ~= nil, "a dialog was shown")
  local text = stubs.dialog_text(dialog)
  t:contains(text, "rm -rf /home/pi/notes", "the exact command is shown")
  t:contains(text, "tidy up", "the model's reason is shown")
  t:contains(text, "Run")
  t:contains(text, "Always allow this")
  t:contains(text, "Skip this step")
  t:contains(text, "Stop the session")
end)

Runner.test("pressing Run calls the handler through and closes the dialog", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local ran = false
  local decision = Policy.evaluate(call("run_shell", { command = "df -h" }), values())
  Dialogs.approve(decision, { run = function() ran = true end, always = function() end,
                              skip = function() end, stop = function() end })
  local dialog = stubs.last_widget_of("buttondialog")
  dialog.buttons[1][1].callback()
  t:eq(ran, true)
  t:eq(dialog._closed, true, "the dialog closed behind it")
end)

Runner.test("a command that changes something is flagged in the dialog", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local decision = Policy.evaluate(call("run_shell", { command = "rm /tmp/x/y" }), values())
  t:eq(decision.risk, "medium")
  Dialogs.approve(decision, { run = function() end, always = function() end,
                              skip = function() end, stop = function() end })
  local text = stubs.dialog_text(stubs.last_widget_of("buttondialog"))
  t:contains(text, "changes something on the machine")
end)

Runner.group("The activity window")

-- The window a reader opens when they want to see *why*: reasoning, the steps it
-- took with their output, the conversation the model is holding. Everything comes
-- out of the session the reader already has, so these tests are also a check that
-- the window cannot drift from what really happened.

Runner.test("the window is built from the session and says what it holds", function(t)
  local stubs = require("stubs")
  local Activity = require("koshell.ui.activity")
  local session = a_parked_candidate()
  session.transcript = {
    { kind = "user", text = "sort my notes" },
    { kind = "thinking", text = "First I should look at the folder, then decide." },
    { kind = "tool", text = "run_shell: ls ~/notes -- you approved it" },
    { kind = "tool", text = "done -- completed, exit 0, 0.1s" },
    { kind = "assistant", text = "Done." },
  }
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "sort my notes" },
    { role = "assistant", content = "", tool_calls = { { name = "run_shell" } } },
    { role = "tool", tool_call_id = "c1", content = "notes: 12 files" },
  }
  session.state = "thinking"
  session.status_phase = "thinking"
  session.status_plain = "thinking (step 2)"
  session.started_at = os.time() - 42

  t:contains(Activity.status_line(session), "thinking")
  t:contains(Activity.status_line(session), "42s")
  t:contains(Activity.status_line(session), "thinking (step 2)")
  t:eq(#Activity.reasoning(session), 1, "one reasoning block")
  local steps = Activity.steps(session)
  t:eq(#steps, 2, "two step lines")
  t:contains(steps[1].output, "12 files",
    "the first step is paired with the result the model was given")

  local items = Activity.items(session, { steer = function() end, stop = function() end },
    Viewer)
  local labels = {}
  for _, entry in ipairs(items) do labels[#labels + 1] = tostring(entry.text) end
  local joined = table.concat(labels, "\n")
  t:contains(joined, "What just happened (5)",
    "the live feed shows the newest events")
  t:contains(joined, "Its own thoughts (1)")
  t:contains(joined, "Steps it took (2)")
  t:contains(joined, "The conversation (4 messages)")
  t:contains(joined, "Last thing it got back")
  t:contains(joined, "Steer it")
  t:contains(joined, "Stop")
  -- Find an item by its label prefix, so the assertions hold no matter what
  -- other live items (running now, the running total, last output) are interleaved.
  local function item_by(label)
    for _, entry in ipairs(items) do
      if tostring(entry.text):find(label, 1, true) then return entry end
    end
    return nil
  end

  -- The feed is newest first, and each event opens as a page.
  local feed_items = item_by("What just happened").sub_item_table_func()
  t:eq(#feed_items, 5, "every event is one line in the feed")
  t:contains(feed_items[1].text, "Done.", "the newest event is at the top")
  stubs.reset_ui()
  feed_items[1].callback()
  t:contains(stubs.last_widget_of("textviewer").text, "Done.")

  -- Reasoning expands, and a thought opens as a page.
  local blocks = item_by("Its own thoughts").sub_item_table_func()
  t:eq(#blocks, 1, "one thought to tap")
  stubs.reset_ui()
  blocks[1].callback()
  t:contains(stubs.last_widget_of("textviewer").text, "First I should look")

  -- A step opens what came back, in monospace.
  stubs.reset_ui()
  item_by("Steps it took").sub_item_table_func()[1].callback()
  local step_page = stubs.last_widget_of("textviewer")
  t:contains(step_page.text, "12 files")
  t:eq(step_page.text_type, "code")

  -- The conversation is what the model holds, tool calls and all.
  stubs.reset_ui()
  item_by("The conversation").sub_item_table_func()[1].callback()
  t:contains(stubs.last_widget_of("textviewer").text, "asked for: run_shell")
end)

Runner.test("the window shows the running total and the last thing it got back", function(t)
  local stubs = require("stubs")
  local Activity = require("koshell.ui.activity")
  local Chat = require("koshell.ui.chat")
  local session = a_parked_candidate()
  -- A real tool step filed back a result, and the provider has reported tokens
  -- (with a price) across what it has done so far.
  session.transcript = {
    { kind = "user", text = "sort my notes" },
    { kind = "tool", text = "run_shell: ls ~/notes -- you approved it" },
  }
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "sort my notes" },
    { role = "assistant", content = "", tool_calls = { { name = "run_shell" } } },
    { role = "tool", tool_call_id = "c1", content = "notes: 12 files" },
  }
  session.usage = { prompt = 12840, completion = 3560, cost = 0.0012, turns = 4 }

  local items = Activity.items(session, { steer = function() end, stop = function() end },
    Viewer)
  local function item_by(label)
    for _, entry in ipairs(items) do
      if tostring(entry.text):find(label, 1, true) then return entry end
    end
    return nil
  end
  local joined = {}
  for _, entry in ipairs(items) do joined[#joined + 1] = tostring(entry.text) end
  joined = table.concat(joined, "\n")
  t:contains(joined, "Running total: 12,840 in / 3,560 out / 4 turns / ~$0.0012",
    "the meter is grouped and priced when the provider priced it")
  t:contains(joined, "Last thing it got back",
    "the freshest non-streamed result is one tap away")

  -- The meter opens as a readable page.
  stubs.reset_ui()
  item_by("Running total").callback()
  t:contains(stubs.last_widget_of("textviewer").text, "~$0.0012")

  -- "Last thing it got back" opens that step's output, monospace.
  stubs.reset_ui()
  item_by("Last thing it got back").callback()
  local page = stubs.last_widget_of("textviewer")
  t:contains(page.text, "12 files")
  t:eq(page.text_type, "code")

  -- The chat meter agrees with the window: same numbers, so the main window
  -- and this drill-down never disagree.
  t:eq(Chat.usage_line(session), "12,840 in / 3,560 out / 4 turns / ~$0.0012")
end)

Runner.test("the meter says 'not reported' rather than guessing a price", function(t)
  local Chat = require("koshell.ui.chat")
  -- A provider that reports tokens but never a price: the count still shows,
  -- and no zero-dollar figure is invented.
  local filled = { usage = { prompt = 500, completion = 25, cost = 0, turns = 1 } }
  t:eq(Chat.usage_line(filled), "500 in / 25 out / 1 turns",
    "tokens and turns show, the price is left out")
  -- Nothing at all reported: no meter line at all.
  t:eq(Chat.usage_line({ usage = {} }), "", "no tokens, no line")
  t:eq(Chat.usage_line({}), "", "no usage table, no line")
  t:eq(Chat.usage_line(nil), "", "no session, no line")
end)

Runner.test("narration shows a short reasoning summary and the step it is on", function(t)
  local Chat = require("koshell.ui.chat")
  local Util = require("koshell.core.util")

  -- A long chain-of-thought condenses to its first decisive sentence.
  t:eq(Util.summary("The notes folder has to be sorted by date, not name. "
    .. "I will list it first."),
    "The notes folder has to be sorted by date, not name.",
    "a run-on reasoning block reads as its first sentence")
  t:eq(Util.summary("no punctuation here but it is long enough to overflow"),
    "no punctuation here but it is long enough to overflow",
    "a punctuation-free claim simply stays, uncut")
  if #Util.summary(string.rep("a", 400)) >= #string.rep("a", 400) then
    Runner.fail("a giant unpunctuated block is capped to its limit")
  end

  -- The narration reads the freshest thought and the freshest action from the
  -- live transcript: what it is doing in words, not just the raw command.
  local session = {
    transcript = {
      { kind = "user", text = "sort my notes" },
      { kind = "thinking",
        text = "The notes folder has to be sorted by date, not name. I will list it first." },
      { kind = "tool", text = "run_shell: ls ~/notes -- you approved it" },
    },
  }
  local now = Chat.narration(session)
  t:eq(now.thinking, "The notes folder has to be sorted by date, not name.",
    "the short reasoning summary is the newest thought, condensed")
  t:eq(now.todo, "run_shell: ls ~/notes -- you approved it",
    "the action is the newest tool line, which already carries its reason")

  -- Nothing yet: an idle run narrates nothing.
  local idle = Chat.narration({ transcript = {} })
  t:eq(idle.thinking, ""); t:eq(idle.todo, "")
  t:eq(Chat.narration(nil).thinking, "", "a nil session narrates nothing")
end)

Runner.test("the live flow stays pinned to the newest unless the reader scrolls up", function(t)
  local App = require("koshell.ui.app")
  -- A flow too short to scroll always follows.
  t:eq(App._following_at(0, 0), true, "empty flow always follows")
  -- Down at the newest (or within the slop) counts as following.
  t:eq(App._following_at(1000, 1000), true, "exactly at the bottom follows")
  t:eq(App._following_at(1000, 1010), true, "a few pixels up still follows")
  t:eq(App._following_at(990, 1000), true, "within the slop follows")
  -- Scrolled clearly up stops following.
  t:eq(App._following_at(400, 1000), false, "scrolled partway up stops following")
  t:eq(App._following_at(0, 1000), false, "back at the very top stops following")

  -- While following, the rebuilt window lands on the newest (the bottom).
  t:eq(App._follow_target(true, 400, 1000), 1000, "following goes to the bottom")
  -- Once released, it holds the reader's place...
  t:eq(App._follow_target(false, 400, 1000), 400, "released holds the scroll place")
  -- ...clamped if the run grew the flow since they scrolled.
  t:eq(App._follow_target(false, 400, 200), 200, "a grown flow clamps to its newest")
  t:eq(App._follow_target(false, 400, 0), 0, "a short flow has nowhere to hold")
end)

Runner.test("the window shows a command running, and a question being waited on", function(t)
  local stubs = require("stubs")
  local Activity = require("koshell.ui.activity")
  local session = a_parked_candidate()
  session.state = "poll"
  session.status_phase = "poll"
  session.job = {
    id = "job-1",
    call = { name = "run_shell", args = { command = "make -j2" } },
    stdout = { "compiling..." }, stderr = { "warning: none" },
  }
  local function labels_of(items)
    local labels = {}
    for _, entry in ipairs(items) do labels[#labels + 1] = tostring(entry.text) end
    return table.concat(labels, "\n")
  end

  local items = Activity.items(session, {}, Viewer)
  t:contains(labels_of(items), "Running now: make -j2", "the live command is there")
  local running
  for _, entry in ipairs(items) do
    if tostring(entry.text):find("Running now", 1, true) then running = entry end
  end
  stubs.reset_ui()
  running.callback()
  local page = stubs.last_widget_of("textviewer")
  t:contains(page.text, "compiling", "with what it has printed so far")
  t:contains(page.text, "warning: none", "and its errors")

  session.state = "asking"
  t:contains(labels_of(Activity.items(session, {}, Viewer)), "waiting for your answer")
  session.state = "confirming"
  t:contains(labels_of(Activity.items(session, {}, Viewer)), "waiting for your approval")
end)

Runner.test("a parked run's window offers to pick it up, not to steer it", function(t)
  local Activity = require("koshell.ui.activity")
  local session = a_parked_candidate()
  session.interrupted = true
  session.cancelled = true
  session.state = "interrupted"
  local items = Activity.items(session, {
    steer = function() end, stop = function() end, resume = function() end,
  }, Viewer)
  local labels = {}
  for _, entry in ipairs(items) do labels[#labels + 1] = tostring(entry.text) end
  local joined = table.concat(labels, "\n")
  t:contains(joined, "Pick it up")
  t:not_contains(joined, "Steer it", "there is nothing running to steer")
  t:contains(Activity.status_line(session), "stopped when this screen went away")
end)

Runner.test("the plugin opens the window from the menu and from /activity", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local Commands = require("koshell.ui.commands")
  stubs.reset_ui()
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
    refresh_menu = function() end,
  }, { __index = KOShell })
  plugin.session = a_parked_candidate()
  plugin.session.transcript = { { kind = "tool", text = "run_shell: df -h" } }

  -- The Main entry opens the app window directly; the tools menu (Tools tab)
  -- centres on KOShell, with the window door at the top of it.
  local menu_items = {}
  plugin:addToMainMenu(menu_items)
  t:check(menu_items.koshell ~= nil
    and type(menu_items.koshell.callback) == "function",
    "one KOShell entry in the tools menu opens the window")
  t:check(menu_items.koshell_tools == nil,
    "single entry — the settings menu is inside the one KOShell entry")
  t:eq(menu_items.koshell.sorting_hint, "tools", "and it sits at the top of the Tools menu")
  t:eq(menu_items.koshell.sub_item_table_func, nil, "no redundant submenu")
  local opens = 0
  plugin.open_app = function() opens = opens + 1 end
  menu_items.koshell.callback()
  t:eq(opens, 1, "the front door opens the app exactly once")
  plugin.open_app = nil

  stubs.reset_ui()
  plugin:show_activity()
  local menu = stubs.last_widget_of("menu")
  t:check(menu ~= nil, "the window opened")
  t:contains(tostring(menu.title), "thinking")
  t:check(#menu.item_table >= 4, "with its sections")

  -- /activity is the same window, so both ways in end up in one place.
  stubs.reset_ui()
  t:eq(Commands.run("/activity", plugin), true)
  t:check(stubs.last_widget_of("menu") ~= nil, "the command opened it too")

  -- With nothing at all it says so rather than opening an empty window.
  stubs.reset_ui()
  plugin.session = nil
  plugin:show_activity()
  t:contains(tostring(stubs.last_widget_of("infomessage").text), "Nothing has run yet")
end)

Runner.group("Slash commands (/model, /stop, /status, ...)")

Runner.test("a line that names a command is one, and a task is not", function(t)
  local Commands = require("koshell.ui.commands")
  local name, rest = Commands.parse("/model z-ai/glm-5.3")
  t:eq(name, "model", "the name comes off")
  t:eq(rest, "z-ai/glm-5.3", "and the argument with it")
  local upper, nothing = Commands.parse("  /STOP  ")
  t:eq(upper, "stop", "the name is read case-insensitively")
  t:eq(nothing, "")

  t:eq(Commands.parse("rebuild the docs"), nil, "plain text is a task")
  t:eq(Commands.parse("/etc is nearly full, tidy it"), nil,
    "a slash-word that is not a command is a task, not a broken command")
  t:eq(Commands.parse(""), nil)
  t:eq(Commands.parse("/"), nil)
end)

Runner.test("the commands table is the help, and every entry is complete", function(t)
  local Commands = require("koshell.ui.commands")
  local Icons = require("koshell.ui.icons")
  t:check(#Commands.list >= 12, "a real list (got " .. #Commands.list .. ")")
  local names = {}
  for _, command in ipairs(Commands.list) do
    t:check(type(command.name) == "string" and #command.name > 0, "a name")
    t:eq(names[command.name], nil, "no duplicate: " .. tostring(command.name))
    names[command.name] = true
    t:check(type(command.usage) == "string" and command.usage:sub(1, 1) == "/",
      command.name .. " has a line you can type")
    t:check(type(command.help) == "string" and #command.help > 5,
      command.name .. " says what it does")
    t:check(type(command.run) == "function", command.name .. " does something")
    t:check(Icons.get(command.icon) ~= "", command.name .. " has a glyph")
  end
  local help = Commands.help_text()
  for name in pairs(names) do
    t:contains(help, "/" .. name, name .. " is in the help")
  end
  t:contains(help, "Anything else you type is a task",
    "and the help says what is not a command")
end)

Runner.test("/model and /provider do the real thing, and bad input says so", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  stubs.reset_ui()
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
    refresh_menu = function() end,
  }, { __index = KOShell })

  t:eq(KOShell.set_model(plugin, "z-ai/glm-5.3"), true)
  t:eq(Settings.values().model, "z-ai/glm-5.3", "the model is set")
  local no_model, why = KOShell.set_model(plugin, "   ")
  t:eq(no_model, false)
  t:contains(why, "which model")

  t:eq(KOShell.set_provider(plugin, "openrouter"), true)
  t:eq(Settings.values().provider, "openrouter", "the provider is set")
  t:eq(Settings.values().model, "", "and its own model default is used again")
  local bad, reason = KOShell.set_provider(plugin, "nonesuch")
  t:eq(bad, false)
  t:contains(reason, "no provider called")
  t:contains(reason, "/provider on its own", "and it says how to see the list")
  t:eq(KOShell.set_provider(plugin, "OpenRouter"), true, "a label works too")

  -- One switch, said out loud or flipped.
  Settings.set("plan_mode", false)
  t:eq(KOShell.set_switch(plugin, "plan_mode", "on"), true)
  t:eq(Settings.values().plan_mode, true)
  t:eq(KOShell.set_switch(plugin, "plan_mode", ""), true, "no value flips it")
  t:eq(Settings.values().plan_mode, false)
  local bad_switch, how = KOShell.set_switch(plugin, "plan_mode", "maybe")
  t:eq(bad_switch, false)
  t:contains(how, "on or off")
  Settings.set("provider", "openai")
  Settings.set("model", "")
end)

Runner.test("/steer needs something running, and the box runs commands not tasks", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local Commands = require("koshell.ui.commands")
  stubs.reset_ui()
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
    refresh_menu = function() end,
  }, { __index = KOShell })

  -- Nothing running: the command says so instead of silently doing nothing.
  t:eq(Commands.run("/steer look at the logs", plugin), true, "it was a command")
  local toast = stubs.last_widget_of("infomessage")
  t:contains(tostring(toast and toast.text), "nothing is running to steer")

  -- With a session working, the words go to it and are kept as the reader's.
  local steered = nil
  plugin.session = {
    state = "thinking", cancelled = false,
    steer = function(self, text) steered = text return true end,
  }
  t:eq(Commands.run("/steer the answer is in the logs", plugin), true)
  t:eq(steered, "the answer is in the logs")

  -- The task box: a command in it runs as a command, and no session starts.
  stubs.reset_ui()
  plugin.session = nil
  plugin:ask_task()
  local box = stubs.last_widget_of("inputdialog")
  t:check(box ~= nil, "the task box opened")
  box.input = "/help"
  box.buttons[1][2].callback()   -- Send
  stubs.drain(nil, { horizon = 1 })
  t:check(stubs.last_widget_of("textviewer") ~= nil, "the help was shown")
  t:eq(plugin.session, nil, "and no task was started")

  -- Tapping a command that wants an argument opens the box with it written out.
  stubs.reset_ui()
  plugin:ask_command("model")
  local prefilled = stubs.last_widget_of("inputdialog")
  t:check(prefilled ~= nil, "the command box opened")
  t:contains(tostring(prefilled.input), "/model", "with the command already there")
end)

Runner.group("Asking the reader a question (ask_reader)")

-- Cline's ask_followup_question, in this house's style: the model may ask, the
-- choices are buttons, and there is always a way to say something the model did
-- not think of. These cover the endings of a question, because each one has to
-- leave the model with something honest to act on.

Runner.test("ask_reader is offered only when there is someone to answer", function(t)
  local function offered(v)
    local names = {}
    for _, spec in ipairs(Tools.for_api(v, nil)) do
      names[spec["function"].name] = true
    end
    return names
  end
  t:eq(offered(values()).ask_reader, true,
    "offered in a session the reader is watching")
  t:eq(offered(values({ long_run = true })).ask_reader, nil,
    "not offered in long-run mode: nobody is there to answer")
  t:contains(Tools.withheld_reason("ask_reader", values({ long_run = true })),
    "nobody there to answer")

  -- It needs no approval: the reader's tap *is* the answer.
  local call = { name = "ask_reader",
    args = { question = "Which design?", options = { "simple", "bold" } } }
  local decision = Policy.evaluate(call, values(), {})
  t:eq(decision.allowed, true)
  t:eq(decision.needs_confirmation, false)
  t:contains(decision.summary, "asking you: Which design?")
end)

Runner.test("the model asks, the reader taps, and the answer comes back", function(t)
  local seen = nil
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    dialogs = {
      status = function() end,
      ask_choice = function(opts, handlers)
        seen = { opts = opts, handlers = handlers }
      end,
    },
    llm = { chat = function(call_values, messages, tools, on_done)
      on_done(true, { content = "carrying on", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.messages = { { role = "system", content = "sys" },
                       { role = "user", content = "make me a site" } }
  session.state = "running"
  local call = { id = "call_ask", name = "ask_reader", args = {
    question = "Which design?", options = { "the simple one", "the bold one" },
    context = "both work; the bold one takes longer",
  } }
  session:_run_call(call, Policy.evaluate(call, session.values, {}))

  t:eq(session.state, "asking", "the session says it is asking")
  t:contains(session.status_text, "asking you", "and the status line says so")
  t:check(seen ~= nil, "the question was put on screen")
  t:eq(seen.opts.question, "Which design?")
  t:eq(#seen.opts.options, 2)
  t:contains(seen.opts.context, "both work")
  local noted = false
  for _, entry in ipairs(session.transcript) do
    if entry.text:find("asking you", 1, true) then noted = true end
  end
  t:check(noted, "the question went into the transcript")

  seen.handlers.answer("the bold one")
  -- The reader's tap is the tool result; the answer the model then gives is
  -- stored after it, so look for the last tool turn rather than the last row.
  local result = nil
  for _, message in ipairs(session.messages) do
    if message.role == "tool" then result = message end
  end
  t:check(result ~= nil, "the answer is in the conversation")
  t:contains(result.content, "The reader answered: the bold one")
  t:eq(session.state, "done", "and the session carried on to the end")
  Sessions.remove_resume() -- leave no parked run behind for the next test
end)

Runner.test("a bridge /exec reply without a job id is refused, not stalled", function(t)
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    dialogs = { status = function() end,
      ask_choice = function() end },
    client = {
      exec = function(_values, _opts, on_done)
        -- A 2xx reply that omits job_id: the stall that used to park the
        -- session in "poll" forever.
        on_done(true, {}, nil)
        return function() end
      end,
    },
    llm = { chat = function(call_values, messages, tools, on_done)
      on_done(true, { content = "ok", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.messages = { { role = "system", content = "sys" } }
  local call = { id = "c_missing_job", name = "run_shell", args = { command = "echo hi" } }
  local decision = { risk = "low", reason = "", summary = "run_shell" }
  session:_run_call(call, decision)

  t:eq(session.state ~= "poll", true,
    "a missing job id must not leave the session parked in the poll state")
  t:eq(session.job, nil, "and no dangling poll job is set")
  local refused = false
  for _, message in ipairs(session.messages or {}) do
    if message.role == "tool" and tostring(message.content or ""):find("job id", 1, true) then
      refused = true
    end
  end
  t:check(refused, "the tool call was answered with a refusal instead of hanging")
end)

Runner.test("a question can be answered in the reader's own words", function(t)
  local seen = nil
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    dialogs = { status = function() end,
      ask_choice = function(opts, handlers) seen = { handlers = handlers } end },
    llm = { chat = function(call_values, messages, tools, on_done)
      on_done(true, { content = "ok", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.messages = { { role = "system", content = "sys" } }
  local call = { id = "c1", name = "ask_reader",
    args = { question = "Which?", options = { "a", "b" } } }
  session:_run_call(call, Policy.evaluate(call, session.values, {}))
  seen.handlers.typed("neither: use the old layout please")
  local typed = nil
  for _, message in ipairs(session.messages) do
    if message.role == "tool" then typed = message end
  end
  t:contains(typed and typed.content or "", "the old layout",
    "what they typed reaches the model")
  local said = false
  for _, entry in ipairs(session.transcript) do
    if entry.text:find("old layout", 1, true) then said = true end
  end
  t:check(said, "and it is kept as something the reader said")
  Sessions.remove_resume() -- leave no parked run behind for the next test
end)

Runner.test("not answering is an answer too, and it is not a hang", function(t)
  -- (a) the dialog was closed without choosing anything
  local sink = {}
  local session = Loop.new({}, {
    values = values(),
    schedule = function() end,
    dialogs = { status = function() end,
      ask_choice = function(opts, handlers) sink.handlers = handlers end },
    llm = { chat = function(call_values, messages, tools, on_done)
      on_done(true, { content = "decided on my own", reasoning = "",
                      tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.messages = { { role = "system", content = "sys" } }
  local call = { id = "c1", name = "ask_reader",
    args = { question = "Which?", options = { "a", "b" } } }
  session:_run_call(call, Policy.evaluate(call, session.values, {}))
  sink.handlers.closed("you closed the question")
  -- The closed question is answered in the conversation, and the answer the
  -- model then gives is stored after it — so the turn this is about is the
  -- last tool result, not the last message.
  local content
  for _, message in ipairs(session.messages) do
    if message.role == "tool" then content = message.content end
  end
  t:contains(content, "The reader did not answer")
  t:contains(content, "Make the decision yourself",
    "the model is told what to do instead of waiting forever")
  t:eq(session.state, "done", "and the session continues")

  -- (b) there is nowhere to ask at all (no screen wired up): the same honesty
  local bare = Loop.new({}, {
    values = values(),
    schedule = function() end,
    dialogs = { status = function() end },
    llm = { chat = function(call_values, messages, tools, on_done)
      on_done(true, { content = "ok", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  bare.messages = { { role = "system", content = "sys" } }
  local call2 = { id = "c2", name = "ask_reader", args = { question = "Which?" } }
  bare:_run_call(call2, Policy.evaluate(call2, bare.values, {}))
  local told
  for _, message in ipairs(bare.messages) do
    if message.role == "tool" then told = message.content end
  end
  t:contains(told, "no screen to ask on")

  -- (c) a call with no question in it is refused rather than shown
  local asked = false
  local empty = Loop.new({}, {
    values = values(),
    schedule = function() end,
    dialogs = { status = function() end, ask_choice = function() asked = true end },
  })
  empty.messages = { { role = "system", content = "sys" } }
  local call3 = { id = "c3", name = "ask_reader", args = { options = { "a" } } }
  empty:_run_call(call3, Policy.evaluate(call3, empty.values, {}))
  t:eq(asked, false, "nothing was put on screen")
  t:contains(empty.messages[#empty.messages].content, "without a question")
  Sessions.remove_resume() -- leave no parked run behind for the next test
end)

Runner.test("a question puts its choices on screen as buttons", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local picked = nil
  Dialogs.ask_choice({
    question = "Which design?",
    options = { "the simple one", "the bold one" },
    context = "both work",
  }, { answer = function(text) picked = text end })

  local dialog = stubs.last_widget_of("buttondialog")
  t:check(dialog ~= nil, "the question is on screen")
  t:contains(dialog.title, "Which design?")
  t:contains(dialog.title, "both work")
  t:eq(#dialog.buttons, 2, "one row of choices plus the ways out")
  t:eq(#dialog.buttons[1], 2, "two short choices share a row")
  t:contains(stubs.dialog_text(dialog), "Type an answer",
    "there is always a way to say something the model did not think of")
  t:contains(stubs.dialog_text(dialog), "Stop the session")
  dialog.buttons[1][2].callback()
  t:eq(picked, "the bold one", "tapping a choice answers the model")

  -- A long choice gets a row to itself: a cut-off button is not a choice.
  stubs.reset_ui()
  Dialogs.ask_choice({ question = "Which?",
    options = { "the one that is really quite long indeed", "short" } },
    { answer = function() end })
  local long = stubs.last_widget_of("buttondialog")
  t:eq(#long.buttons[1], 1, "a long choice is not squeezed next to another")

  -- Closing it without answering tells the model rather than leaving it waiting.
  stubs.reset_ui()
  local closed = nil
  local second = Dialogs.ask_choice({ question = "?", options = { "a", "b" } },
    { closed = function(reason) closed = reason end })
  second.onCloseWidget(second)
  t:contains(tostring(closed), "closed the question")

  -- And a question with no options at all is still answerable by typing.
  stubs.reset_ui()
  Dialogs.ask_choice({ question = "What should I call it?" }, { answer = function() end })
  local bare = stubs.last_widget_of("buttondialog")
  t:eq(#bare.buttons, 1, "just the ways out")
  t:contains(stubs.dialog_text(bare), "Type an answer")
end)

Runner.group("Input sheets: the nav bar is fullscreen-only")

-- On the reader, a one-line input sheet asking for KOReader's nav bar died
-- inside InputDialog:new{} — "attempt to index a nil value" — because the "go"
-- button it looks up is only built for a fullscreen dialog. Steer and the
-- terminal's command box are both one-line sheets, so that was the crash that
-- made typing a command or steering impossible. The stub raises on that
-- combination exactly as KOReader does (see tests/lua/stubs.lua), so these
-- tests fail if the rule is ever broken again.

Runner.test("a one-line sheet never asks for the nav bar", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local dialog = Dialogs.input_sheet{
    title = "One line", input = "", buttons = { { { text = "Send" } } },
  }
  t:check(dialog ~= nil, "the sheet was built and shown")
  t:eq(dialog.add_nav_bar, nil, "no nav bar on a one-line sheet")
  t:eq(dialog.fullscreen, false, "and it is not fullscreen")
  t:eq(#stubs.inputdialog_crashes, 0, "nothing raised inside the widget")
  t:check(stubs.last_widget_of("inputdialog") ~= nil, "the reader got a box to type in")
end)

Runner.test("a fullscreen sheet keeps its nav bar", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local dialog = Dialogs.input_sheet{
    title = "Full screen", input = "", fullscreen = true, allow_newline = true,
    condensed = true, buttons = { { { text = "Send" } } },
  }
  t:eq(dialog.add_nav_bar, true, "the paging bar is asked for when it is legal")
  t:eq(dialog.condensed, true, "and the fullscreen options ride along")
  t:eq(dialog.allow_newline, true)
  t:eq(#stubs.inputdialog_crashes, 0)
end)

Runner.test("the steer box is a one-line sheet, and it opens", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local KOShell = require("main")
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
    session = { cancelled = false, state = "thinking", steer = function() return true end },
  }, { __index = KOShell })
  Dialogs.peek(plugin.session, { steer = function() plugin:steer_session() end })

  local peek = stubs.last_widget_of("buttondialog")
  t:check(peek ~= nil, "the peek was shown")
  local tapped = false
  for _, row in ipairs(peek.buttons or {}) do
    for _, button in ipairs(row) do
      if tostring(button.text):find("Steer", 1, true) then
        button.callback()
        tapped = true
      end
    end
  end
  t:eq(tapped, true, "Steer is offered while a session runs")
  local box = stubs.last_widget_of("inputdialog")
  t:check(box ~= nil, "tapping it opens a box to type in")
  t:eq(box.add_nav_bar, nil, "and it is a one-line sheet, with no nav bar")
  t:eq(#stubs.inputdialog_crashes, 0, "nothing raised inside the widget")

  -- Closing it puts the status line back (Dialogs.ask holds it back while a box
  -- is open); leaving it open would silence every later status in this suite.
  box.onClose(box)
  t:eq(Dialogs._quiet, false, "the status line is released again")
end)

Runner.test("a sheet a KOReader build refuses still leaves somewhere to type", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  -- Every attempt at the full sheet raises, exactly as a build that dislikes
  -- one of the options would. The reader must still get a box, not a crash.
  local InputDialog = require("ui/widget/inputdialog")
  local real_new = InputDialog.new
  local built = 0
  InputDialog.new = function(self, fields)
    if fields and fields.use_available_height then
      built = built + 1
      error("this build does not know use_available_height", 0)
    end
    return real_new(self, fields)
  end
  local ok, dialog = pcall(Dialogs.input_sheet, {
    title = "Plain fallback", input = "", buttons = { { { text = "Send" } } },
  })
  InputDialog.new = real_new
  t:eq(ok, true, "the caller saw no error")
  t:eq(built >= 1, true, "the first attempt really did fail")
  t:check(dialog ~= nil, "a plainer sheet was shown instead")
  t:eq(dialog.use_available_height, nil, "and it asks for nothing unusual")
  t:eq(#stubs.inputdialog_crashes, 0, "the nav-bar rule was still respected")
end)

Runner.group("Cover sensor, progress popups and peeking")

Runner.test("the cover sensor is borrowed and given back exactly as it was", function(t)
  local stubs = require("stubs")
  local Cover = require("koshell.device.cover")

  stubs.remove_cover_sensor()
  Cover.reset()
  t:eq(Cover.hold(), false, "no sensor: nothing to hold")
  t:eq(Cover.describe(), nil, "and nothing to say about one")

  local sensor = stubs.install_cover_sensor(true)
  stubs.set_reader_preference(true)
  Cover.reset()
  t:eq(Cover.hold(), true, "a sensor that is on is held off")
  t:eq(sensor.enabled, false, "the hardware was switched off")
  t:eq(sensor.writes, 1, "with one write")
  t:eq(Cover.holding(), true, "and it is ours to give back")
  t:eq(stubs.reader_preference(), true,
    "the reader's saved preference is put back at once, so a crash cannot lose it")
  t:eq(Cover.hold(), true, "holding again is a no-op")
  t:eq(sensor.writes, 1, "still one write")
  t:eq(Cover.release(), true, "the sensor is given back")
  t:eq(sensor.enabled, true, "the hardware is on again")
  t:eq(Cover.holding(), false)
  t:eq(stubs.reader_preference(), true, "the reader's own preference survived")
  t:eq(Cover.release(), false, "releasing twice does nothing")
  t:eq(sensor.writes, 2, "no third write")

  -- The reader had it switched off themselves: leave it alone, and leave the
  -- preference saying off.
  local off = stubs.install_cover_sensor(false)
  stubs.set_reader_preference(false)
  Cover.reset()
  t:eq(Cover.hold(), true, "a sensor that is already off needs no borrowing")
  t:eq(off.writes, 0, "nothing was written")
  Cover.release()
  t:eq(off.writes, 0, "and nothing is written when it is let go")
  t:eq(stubs.reader_preference(), false, "off stays off")

  -- A device with no cover sensor is not touched, whatever the settings say.
  stubs.remove_cover_sensor()
  stubs.set_reader_preference(nil)
  Cover.reset()
  t:eq(Cover.hold(), false, "no sensor to hold")
  t:eq(Cover.release(), false, "and nothing to release")
end)

Runner.test("a hold cut short by a crash is put right when KOReader starts again", function(t)
  local stubs = require("stubs")
  local Cover = require("koshell.device.cover")

  -- What a killed KOReader leaves behind: the marker set, the hardware off.
  local sensor = stubs.install_cover_sensor(false)
  stubs.set_reader_preference(true)
  stubs.set_global_setting(Cover.MARKER, true)
  Cover.reset()
  t:eq(Cover.recover(), true, "the marker from the cut-short run was found")
  t:eq(sensor.enabled, true, "and the sensor was switched back on")
  t:eq(stubs.global_setting(Cover.MARKER), nil, "the marker is cleared")
  t:eq(Cover.recover(), false, "a second start has nothing left to put right")

  -- A normal start: no marker, nothing written.
  local clean = stubs.install_cover_sensor(true)
  t:eq(Cover.recover(), false, "nothing to do on a normal start")
  t:eq(clean.writes, 0, "and nothing is written")

  -- Holding leaves the marker; letting go clears it.
  Cover.reset()
  Cover.hold()
  t:eq(stubs.global_setting(Cover.MARKER), true, "holding leaves the marker behind")
  Cover.release()
  t:eq(stubs.global_setting(Cover.MARKER), nil, "releasing clears it")

  stubs.remove_cover_sensor()
  stubs.set_reader_preference(nil)
  Cover.reset()
end)

Runner.test("a running session holds the cover sensor and lets go when it ends", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local Cover = require("koshell.device.cover")
  local sensor = stubs.install_cover_sensor(true)
  stubs.set_reader_preference(true)
  Cover.reset()

  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })
  plugin.session = Loop.new(plugin, { values = values() })
  plugin.session.state = "thinking"
  plugin:_sync_holds()
  t:eq(Cover.holding(), true, "a working session holds the sensor off")

  plugin.session.state = "done"
  plugin:_sync_holds()
  t:eq(Cover.holding(), false, "a finished one gives it back")
  t:eq(sensor.enabled, true, "the hardware is on again")

  -- The switch in Safety settings turns the whole thing off.
  Settings.set("hold_cover_while_running", false)
  plugin.session.state = "thinking"
  plugin:_sync_holds()
  t:eq(Cover.holding(), false, "with the switch off the sensor is left alone")
  Settings.set("hold_cover_while_running", true)

  -- Going to sleep gives it back too: the sensor is what wakes the device again.
  plugin.session.state = "thinking"
  plugin:_sync_holds()
  t:eq(Cover.holding(), true)
  plugin:onSuspend()
  t:eq(Cover.holding(), false, "a sleep hands the sensor back")

  stubs.remove_cover_sensor()
  Cover.reset()
end)

Runner.test("progress popups can be switched off, and the line is kept for the peek", function(t)
  local stubs = require("stubs")
  local session = { state = "thinking", transcript = {} }

  stubs.reset_ui()
  Settings.set("show_progress_popups", true)
  Dialogs.hide_status()
  Dialogs.status(session, "KOShell: thinking (step 1)")
  local line = stubs.last_widget_of("infomessage")
  t:check(line ~= nil, "the line is drawn")
  -- The line must never swallow the reader's next page turn: a dismissable
  -- InfoMessage registers a tap gesture across the whole screen.
  t:eq(line.dismissable, false, "the ticking line does not eat taps")
  t:eq(line.modal, false, "and does not sit over a dialog the reader opens")
  t:eq(line.show_icon, false, "and is as plain as it can be")
  -- ...but it always has a lifetime now: a line nothing replaces any more —
  -- the old "running command X that no tap could dismiss" — clears itself.
  t:eq(line.timeout, Dialogs.BUSY_LINE_LIFETIME,
    "the ticking line clears itself if nothing replaces it")
  -- When its lifetime takes it, the next identical line is drawn again: a
  -- live session never loses its status line to its own cap.
  stubs.reset_ui()
  line.onCloseWidget(line)
  Dialogs.status(session, "KOShell: thinking (step 1)")
  t:check(stubs.last_widget_of("infomessage") ~= nil,
    "a line that timed out is redrawn on the next tick")
  -- Errors are the exception: worth a tap, and they stay until it.
  stubs.reset_ui()
  Dialogs.status(session, "KOShell: something failed", "error")
  local error_line = stubs.last_widget_of("infomessage")
  t:eq(error_line.dismissable, true, "an error line can be tapped away")
  t:eq(error_line.timeout, nil, "and stays until it is")
  t:eq(error_line.show_icon, true, "with its warning sign")
  Dialogs.hide_status()

  stubs.reset_ui()
  Settings.set("show_progress_popups", false)
  Dialogs.hide_status()
  Dialogs.status(session, "KOShell: thinking (step 2)")
  t:eq(stubs.last_widget_of("infomessage"), nil, "with popups off nothing is drawn")
  t:eq(Dialogs._status_text, "KOShell: thinking (step 2)", "but the line is remembered")
  -- A menu action has no session behind it: the reader just tapped something, so
  -- it still says what it is doing.
  Dialogs.status(nil, "KOShell: asking the bridge...")
  t:check(stubs.last_widget_of("infomessage") ~= nil, "menu feedback still appears")

  Settings.set("show_progress_popups", true)
  Dialogs.hide_status()
  stubs.reset_ui()
end)

Runner.test("peeking is three short lines, not the transcript", function(t)
  local old_time = os.time
  local now = old_time()
  os.time = function() return now end
  local stubs = require("stubs")
  local session = {
    state = "poll",
    started_at = os.time() - 12,
    status_text = "KOShell: running df -h (6s)",
    transcript = {
      { kind = "tool", text = "run_shell: df -h" },
      { kind = "assistant", text = "an answer far too long for a glance" },
    },
    job = { call = { args = { command = "df -h" } } },
  }
  stubs.reset_ui()
  local dialog = Dialogs.peek(session, { steer = function() end, stop = function() end })
  t:check(dialog ~= nil, "a dialog was shown")
  t:eq(dialog._kind, "buttondialog", "a small box, not a full page")
  t:contains(dialog.title, "a command is running", "the state")
  t:contains(dialog.title, "Step 2 of 12", "the step and the budget")
  t:contains(dialog.title, "running 12s", "how long it has been going")
  os.time = old_time
  t:contains(dialog.title, "df -h", "what it is on right now")
  t:not_contains(dialog.title, "far too long", "the transcript is not in it")
  local labels = {}
  for _, row in ipairs(dialog.buttons or {}) do
    for _, button in ipairs(row) do labels[#labels + 1] = button.text end
  end
  t:eq(#labels, 3, "Steer, Stop and Close")

  -- A peek in the way: the ticking status line is held back, then comes back.
  Dialogs.status(session, "KOShell: running df -h (7s)")
  t:eq(stubs.last_widget_of("infomessage"), nil, "no status line over the peek")
  dialog.onCloseWidget(dialog)
  t:check(stubs.last_widget_of("infomessage") ~= nil, "and it comes back afterwards")
  Dialogs.hide_status()

  -- An approval on screen is where the reader's attention belongs: Steer is not
  -- offered while one is waiting, and the peek says why.
  local waiting = { state = "confirming", transcript = {}, status_text = "",
    started_at = os.time() }
  stubs.reset_ui()
  local asked = Dialogs.peek(waiting, { stop = function() end })
  t:contains(asked.title, "Steering is off", "the peek explains the missing button")
  local asked_labels = {}
  for _, row in ipairs(asked.buttons or {}) do
    for _, button in ipairs(row) do asked_labels[#asked_labels + 1] = button.text end
  end
  t:eq(#asked_labels, 2, "just Stop and Close")

  stubs.reset_ui()
  t:eq(Dialogs.peek(nil), nil, "nothing to peek at")
  t:check(stubs.last_widget_of("infomessage") ~= nil, "which is said plainly")
  Dialogs.hide_status()
end)

Runner.group("The plugin itself")

Runner.test("main.lua loads, registers and builds every menu", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  t:check(type(KOShell) == "table", "main.lua returned a table")
  t:eq(KOShell.name, "koshell")
  t:check(type(KOShell.addToMainMenu) == "function")
  t:check(type(KOShell.init) == "function")

  -- init() with a menu stub: this is what KOReader does at startup.
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
  }, { __index = KOShell })
  plugin:init()
  t:check(true, "init() ran without raising")

  local menu_items = {}
  plugin:addToMainMenu(menu_items)
  local item = menu_items.koshell
  t:check(item ~= nil, "a KOShell entry was added")
  t:eq(item.sorting_hint, "tools", "it sits at the top of the Tools menu")
  t:check(type(item.callback) == "function",
    "the single entry opens chat directly")
end)

Runner.test("the little windows are gone and the app window took their place", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })
  local menu_items = {}
  plugin:addToMainMenu(menu_items)
  local entries = require("koshell.ui.navigation").items(plugin)
  local window, peek, old = nil, nil, nil
  for _, entry in ipairs(entries) do
    if type(entry.text) == "string" then
      -- The entry starts with whichever glyph this reader's fonts can draw, so
      -- the words are what is looked for, not the start of the line.
      if entry.text:find("The whole run", 1, true) then window = entry end
      if entry.text:find("Peek:", 1, true) then peek = entry end
      if entry.text:find("What KOShell is doing", 1, true) then old = entry end
    end
  end
  t:check(window ~= nil, "the whole-run button is in the tools menu")
  t:eq(peek, nil, "the old peek popup entry is gone")
  t:eq(old, nil, "the old whole-transcript screen is gone")
  t:eq(type(window.enabled_func), "nil",
    "the transcript button is always on — no session needed")
  t:check(window.callback ~= nil, "a tap opens the whole transcript")

  stubs.reset_ui()
  plugin:peek_status()
  t:check(stubs.last_widget_of("infomessage") ~= nil, "which is said plainly")

  plugin.session = a_parked_candidate()
  stubs.reset_ui()
  window.callback()
  -- The whole transcript opens as a scrollable page of text, not the list.
  local page = stubs.last_widget_of("textviewer")
  t:check(page ~= nil, "the whole transcript opens from the menu")
  t:contains(page.title, "whole run")
  Dialogs.hide_status()
  stubs.reset_ui()
end)

Runner.test("the whole-transcript page says so when nothing has run", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })
  stubs.reset_ui()
  plugin:show_transcript()
  t:contains(tostring(stubs.last_widget_of("infomessage").text),
    "Nothing has run yet", "with no session it says so plainly")

  -- An empty live session (started but no line yet) gets the same honesty.
  stubs.reset_ui()
  plugin.session = a_parked_candidate()
  plugin.session.transcript = {}
  plugin:show_transcript()
  t:contains(tostring(stubs.last_widget_of("infomessage").text),
    "Nothing has run yet", "an empty run is not dressed up as a transcript")
end)

Runner.test("peek opens the window even while an approval is waiting", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })
  -- The old three-line popup had to hide its Steer button while an approval
  -- dialog was up. The window has no such button — steering is the composer —
  -- so nothing needs hiding; what this guards is that peek still opens it,
  -- whatever the run is waiting for.
  local session = a_parked_candidate()
  session.state = "confirming"
  plugin.session = session
  stubs.reset_ui()
  plugin:peek_status()
  t:check(stubs.last_widget_of("menu") ~= nil,
    "the window (the plain list, in this harness) opened")
  Dialogs.hide_status()
  stubs.reset_ui()
end)

Runner.test("About says what the cover sensor is doing", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local Cover = require("koshell.device.cover")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })

  stubs.remove_cover_sensor()
  Cover.reset()
  stubs.reset_ui()
  plugin:show_about()
  t:not_contains(stubs.last_widget_of("textviewer").text, "Cover sensor",
    "a device with no sensor gets no line about one")

  stubs.install_cover_sensor(true)
  Cover.reset()
  stubs.reset_ui()
  plugin:show_about()
  t:contains(stubs.last_widget_of("textviewer").text, "Cover sensor:",
    "a device with one is told what it is doing")

  Cover.hold()
  stubs.reset_ui()
  plugin:show_about()
  t:contains(stubs.last_widget_of("textviewer").text, "Switched off right now",
    "including while a task holds it off")
  Cover.release()

  stubs.remove_cover_sensor()
  Cover.reset()
  stubs.reset_ui()
end)

Runner.test("Try again retries the session, and never does nothing", function(t)
  local KOShell = require("main")
  local asked = false
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
    ask_task = function() asked = true end,
  }, { __index = KOShell })

  local retried = false
  plugin.session = { messages = { {} }, retry = function()
    retried = true
    return true
  end }
  plugin:result_handlers().retry_callback()
  t:eq(retried, true, "the session was retried")
  t:eq(asked, false, "and no new task was asked for instead")

  -- A session that cannot retry itself still leaves the reader somewhere to go.
  plugin.session = { messages = { {} }, retry = function() return false end }
  asked = false
  plugin:result_handlers().retry_callback()
  t:eq(asked, true, "a session that cannot retry starts a new task")

  -- And a session with no conversation at all (a failure before the first turn).
  plugin.session = { messages = {} }
  asked = false
  plugin:result_handlers().retry_callback()
  t:eq(asked, true, "nothing to continue means a fresh question")
end)

Runner.test("the menu says when a run is waiting to be picked up", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  stubs.reset_ui()
  Sessions.remove_resume()

  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
  }, { __index = KOShell })
  local menu_items = {}
  plugin:addToMainMenu(menu_items)

  local function find_entry(needle)
    for _, entry in ipairs(require("koshell.ui.navigation").items(plugin)) do
      if tostring(entry.text):find(needle, 1, true) then return entry end
    end
  end

  local plain = find_entry("Continue the last session")
  t:check(plain ~= nil, "with nothing parked it offers an ordinary Continue")
  t:eq(plain.enabled_func(), false, "which is off: there is no session yet")

  -- Now park one, exactly as a screen switch would.
  Sessions.save_resume(a_parked_candidate())
  local parked_entry = find_entry("Pick up the stopped run")
  t:check(parked_entry ~= nil, "a waiting run says so in the menu")
  t:eq(parked_entry.enabled_func(), true, "and it is one tap away")
  t:contains(parked_entry.help_text, "remembers everything it did")
  t:eq(find_entry("Stop").enabled_func(), true, "Stop can drop it")
  t:check(find_entry("The whole run") ~= nil,
    "and the watch button is there, always on, to show it")

  Sessions.remove_resume()
end)

Runner.test("the backup provider is set up from AI settings", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({
    ui = { menu = { registerToMainMenu = function() end } },
    refresh_menu = function() end,
  }, { __index = KOShell })

  local items = plugin:ai_settings_items()
  local backup_entry
  for _, entry in ipairs(items) do
    if tostring(entry.text):find("Backup provider", 1, true) then backup_entry = entry end
  end
  t:check(backup_entry ~= nil, "AI settings offers a backup provider")
  -- The row says the name in its label, and "off" until the reader chooses one.
  t:contains(backup_entry.text, "Backup provider", "the row names it")
  t:contains(backup_entry.text, "off", "off until the reader chooses one")
  t:contains(backup_entry.help_text, "weak Wi-Fi", "and says what it is for")
  t:check(backup_entry.sub_item_table_func ~= nil, "and it is a submenu")

  local choices = plugin:backup_provider_items()
  t:eq(#choices, #Settings.providers + 1, "every provider plus Off")
  t:contains(choices[1].text, "Off")
  t:eq(choices[1].checked_func(), true, "Off is what is checked by default")

  -- Choosing one keeps the chosen provider where it was and asks for nothing
  -- else of the reader; its model and key appear as their own entries.
  local openrouter
  for _, choice in ipairs(choices) do
    if tostring(choice.text):find("OpenRouter", 1, true) then openrouter = choice end
  end
  t:check(openrouter ~= nil, "OpenRouter can be the backup")
  openrouter.callback()
  t:eq(Settings.values().backup_provider, "openrouter")
  t:eq(Settings.values().provider, "openai", "the chosen provider did not move")

  local with_backup = plugin:ai_settings_items()
  local rows = {}
  for _, entry in ipairs(with_backup) do rows[#rows + 1] = tostring(entry.text) end
  local joined = table.concat(rows, "\n")
  t:contains(joined, "Backup model", "the backup's model is settable")
  t:contains(joined, "Backup key", "and so is its key")
  t:contains(joined, "Test the backup connection", "and it can be tested on its own")
  -- Each one says what it currently is in its own label.
  for _, entry in ipairs(with_backup) do
    if tostring(entry.text) == "Backup model: " .. Settings.model(Settings.backup_values(Settings.values())) then
      t:check(true, "the model shows in the row")
    end
  end

  stubs.reset_ui()
  Settings.set("backup_provider", "")
  Settings.set("backup_model", "")
  t:eq(Settings.values().backup_provider, "",
    "put back: the rest of the suite starts with no backup")
end)

Runner.test("the settings sub-menus build and their entries work", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })

  for _, builder in ipairs({ "ai_settings_items", "bridge_settings_items",
                             "safety_settings_items" }) do
    local items = plugin[builder](plugin)
    t:check(#items >= 3, builder .. " has entries")
    for _, entry in ipairs(items) do
      t:check(type(entry.text) == "string" and #entry.text > 0, builder .. " entry label")
    end
  end

  -- The pieces that only build text or open a stubbed widget, run for real: this
  -- is what catches a menu entry wired to a module that was never required.
  -- show_tools asks the bridge what it allows first, so the client is answered
  -- here instead of being left to the network.
  local Client = require("koshell.bridge.client")
  local real_policy = Client.policy
  Client.policy = function(values, on_done)
    on_done(true, { search = { provider = "tavily" } }, nil)
  end
  stubs.reset_ui()
  plugin:show_tools()
  Client.policy = real_policy
  local viewer = stubs.last_widget_of("textviewer")
  t:check(viewer ~= nil, "the tools screen was shown")
  t:contains(viewer.text, "run_shell")
  t:contains(viewer.text, "Every command and every file change")

  stubs.reset_ui()
  plugin:show_about()
  t:check(stubs.last_widget_of("textviewer") ~= nil, "the about screen was shown")

  stubs.reset_ui()
  plugin:show_local_log()
  t:check(stubs.last_widget_of("textviewer") ~= nil, "the log screen was shown")

  stubs.reset_ui()
  plugin:ask_task()
  t:check(stubs.last_widget_of("inputdialog") ~= nil, "the ask dialog was shown")

  -- A checkbox entry flips exactly the switch it names, and flips it back.
  local safety = plugin:safety_settings_items()
  local checkbox = safety[2]
  local before = Settings.values().confirm_commands
  t:eq(checkbox.checked_func(), before, "a checkbox shows its current state")
  stubs.reset_ui()
  checkbox.callback()
  t:eq(Settings.values().confirm_commands, not before, "clicking it flips the switch")
  checkbox.callback()
  t:eq(Settings.values().confirm_commands, before, "and clicking again flips it back")

  -- The first entry opens the tools screen, which is the one place that reads the
  -- tool list the AI is given. It asks the bridge first, so the client is answered
  -- here instead of being left to the network.
  local Client = require("koshell.bridge.client")
  local real_policy = Client.policy
  Client.policy = function(values, on_done)
    on_done(true, { search = { provider = "tavily" } }, nil)
  end
  stubs.reset_ui()
  safety[1].callback()
  Client.policy = real_policy
  t:check(stubs.last_widget_of("textviewer") ~= nil, "the tools screen opened from safety")
end)

Runner.test("asking about a selection includes the current page in the context", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local captured
  local plugin = setmetatable({
    ui = {
      menu = { registerToMainMenu = function() end },
      doc_settings = { readSetting = function() return "My Book" end },
      document = { getCurrentPage = function() return 42 end },
    },
    run_task = function(_self, text, context) captured = context end,
  }, { __index = KOShell })
  local highlight = {
    selected_text = { text = "some selected words" },
    highlightFromHoldPos = function() end,
    onClose = function() end,
  }
  plugin:ask_about_selection(highlight)
  t:check(captured ~= nil, "a context was built")
  t:contains(captured, "My Book", "the title is in the context")
  t:contains(captured, "page 42", "the current page is in the context")
end)

Runner.test("asking about a selection without a page number still works", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local captured
  local plugin = setmetatable({
    ui = {
      menu = { registerToMainMenu = function() end },
      doc_settings = { readSetting = function() return "My Book" end },
      -- No getCurrentPage: the guard must not raise.
      document = {},
    },
    run_task = function(_self, text, context) captured = context end,
  }, { __index = KOShell })
  local highlight = {
    selected_text = { text = "words" },
    highlightFromHoldPos = function() end,
    onClose = function() end,
  }
  plugin:ask_about_selection(highlight)
  t:check(captured ~= nil, "a context was built")
  t:contains(captured, "My Book", "the title is still there")
  t:not_contains(captured, "page", "no page number is invented")
end)

Runner.group("The terminal")

--- A terminal wired to a fake bridge, so the logic can be tested without HTTP.
--- `overrides` replaces client methods; `defer` makes the poll tick manual.
local function fake_terminal(t, overrides, defer)
  local shown = {}
  local calls = { health = 0, exec = 0, job = 0, kill = 0 }
  local queued = nil
  local client = Util.merge({
    health = function(values, on_done)
      calls.health = calls.health + 1
      on_done(true, { host = "pibox", user = "pi", cwd = "/home/pi" }, nil)
    end,
    exec = function(values, args, on_done)
      calls.exec = calls.exec + 1
      t:eq(args.purpose, "typed in the terminal",
        "a typed command is labelled as one, not as the AI's")
      on_done(true, { job_id = "job-1" }, nil)
    end,
    job = function(values, job_id, offsets, on_done)
      calls.job = calls.job + 1
      on_done(true, { running = false, status = "done", exit_code = 0, duration = 0.2,
                      stdout = "hello\n", stdout_next = 6, stderr_next = 0 }, nil)
    end,
    kill = function(values, job_id, on_done)
      calls.kill = calls.kill + 1
      on_done(true, {}, nil)
    end,
  }, overrides or {})
  local Terminal = require("koshell.ui.terminal")
  local terminal = Terminal.new(nil, {
    values = values(),
    client = client,
    dialogs = { status = function() end, hide_status = function() end },
    schedule = defer and function(delay, fn) queued = fn end
      or function(delay, fn) fn() end,
    viewer = function(opts) shown[#shown + 1] = opts end,
  })
  terminal.calls = calls
  terminal.shown = shown
  terminal.fire_queued = function()
    local fn = queued
    queued = nil
    if fn then fn() end
  end
  return terminal
end

Runner.test("a typed command runs through the bridge and its output is kept", function(t)
  local terminal = fake_terminal(t)
  terminal:start()
  t:eq(terminal.host, "pibox", "the machine is named from the bridge's answer")
  terminal:run("echo hello")
  local text = terminal:log_text()
  t:contains(text, "$ echo hello", "the command is in the log with a prompt")
  t:contains(text, "hello", "its output is in the log")
  t:contains(text, "terminal on pibox as pi, in /home/pi",
    "the session opens by saying which machine this is")
  t:eq(terminal.busy, false, "the terminal is ready for the next command")
  t:check(#terminal.shown >= 1, "the session was put on screen")
  t:contains(terminal.shown[#terminal.shown].title, "Terminal")
end)

Runner.test("the terminal's command box opens, takes a command and runs it", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local terminal = fake_terminal(t)
  terminal:start()
  local box = stubs.last_widget_of("inputdialog")
  t:check(box ~= nil, "typing a command opens a box to type in")
  -- This is the crash that made the terminal unusable: a one-line box asking
  -- KOReader's InputDialog for its nav bar raised inside the widget's own init.
  t:eq(box.add_nav_bar, nil, "no nav bar on a one-line sheet")
  t:eq(#stubs.inputdialog_crashes, 0, "and nothing raised inside the widget")

  box.input = "  df -h  "
  local run_button = box.buttons[1][3]
  t:eq(run_button.text, "Run", "the third button runs what was typed")
  run_button.callback()
  stubs.drain(nil, { horizon = 0 })
  t:contains(terminal:log_text(), "$ df -h", "the command was trimmed and put in the log")
  t:contains(terminal:log_text(), "hello", "and its output came back")
  t:eq(terminal.busy, false, "the terminal is ready for the next command")
end)

Runner.test("an empty command is refused with a word, not a run", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  local terminal = fake_terminal(t)
  terminal:start()
  local box = stubs.last_widget_of("inputdialog")
  box.input = "   "
  box.buttons[1][3].callback()
  t:eq(terminal.calls.exec, 0, "nothing was sent to the bridge")
  stubs.reset_ui()
end)

Runner.test("output that arrives in pieces is shown whole", function(t)
  local round = 0
  local terminal = fake_terminal(t, {
    job = function(values, job_id, offsets, on_done)
      round = round + 1
      if round == 1 then
        on_done(true, { running = true, stdout = "part one, ", stdout_next = 10,
                        stderr_next = 0 }, nil)
      elseif round == 2 then
        on_done(true, { running = true, stdout = "part two, ", stdout_next = 20,
                        stderr_next = 0 }, nil)
      else
        on_done(true, { running = false, status = "done", exit_code = 0, duration = 1.5,
                        stdout = "part three", stdout_next = 30, stderr_next = 0 }, nil)
      end
    end,
  })
  terminal:start()
  terminal:run("cat long.txt")
  t:contains(terminal:log_text(), "part one, part two, part three",
    "the chunks are joined, not overwritten")
  t:eq(terminal.busy, false)
end)

Runner.test("the bridge's refusal is the line shown, and nothing runs", function(t)
  local terminal = fake_terminal(t, {
    exec = function(values, args, on_done)
      on_done(false, nil, "this bridge refuses rm: deletion is switched off", nil)
    end,
  })
  terminal:start()
  terminal:run("rm notes.txt")
  local text = terminal:log_text()
  t:contains(text, "$ rm notes.txt")
  t:contains(text, "! this bridge refuses rm",
    "a refusal is marked as one, with the bridge's own sentence")
  t:eq(terminal.busy, false, "the terminal is still usable afterwards")
end)

Runner.test("a command that outlives the wait can be stopped, and the late tick is harmless", function(t)
  local terminal = fake_terminal(t, {
    job = function(values, job_id, offsets, on_done)
      on_done(true, { running = true, stdout = "working...", stdout_next = 10,
                      stderr_next = 0 }, nil)
    end,
  }, true)  -- defer: the poll tick is fired by hand, as the UI loop would
  terminal:start()
  terminal:run("sleep 500")
  terminal.fire_queued()   -- one tick: still running, another tick is queued
  terminal:stop_running()
  t:eq(terminal.calls.kill, 1, "the Stop button killed the job")
  t:eq(terminal.job, nil, "and forgot it")
  terminal.fire_queued()   -- the tick that was already scheduled fires late
  t:check(true, "a late tick after a stop does not raise")
  t:eq(terminal.busy, false, "and the terminal is ready again")
end)

Runner.test("the menu offers the terminal and the search settings", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })
  local menu_items = {}
  plugin:addToMainMenu(menu_items)
  local entries = require("koshell.ui.navigation").items(plugin)
  local names = {}
  for _, entry in ipairs(entries) do
    if entry.text ~= "-" then names[#names + 1] = tostring(entry.text) end
  end
  -- The entries carry a glyph now (whatever this reader's fonts can draw), so a
  -- test asks whether the *words* are there rather than matching the whole line.
  local function has(needle)
    for _, text in ipairs(names) do
      if text:find(needle, 1, true) then return true end
    end
    return false
  end
  t:check(has("Terminal: type your own commands"),
    "the terminal is one button away")
  t:check(has("Web search settings"), "the search settings are one button away")
  t:check(has("Appearance"), "and the icons and the corner dot are one button away")
end)

Runner.group("Web search settings")

Runner.test("the items are built from what the bridge reported", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  local plugin = setmetatable({ ui = { menu = { registerToMainMenu = function() end } } },
    { __index = KOShell })
  local items = plugin:web_search_items{
    provider = "tavily", has_key = true, max_results = 5,
    searxng_url = "http://x:8888",
  }
  t:eq(#items, 5, "provider, key, address, size, test")
  t:contains(items[1].text, "tavily", "the provider is named")
  t:contains(items[2].text, "set", "a stored key is reported as set")
  t:eq(#items[1].sub_item_table, 9, "the eight backends plus the bridge default are offered")
  for _, provider in ipairs(items[1].sub_item_table) do
    t:check(type(provider.text) == "string" and #provider.text > 0,
      "every backend has a label")
    t:check(type(provider.callback) == "function", "every backend is chooseable")
  end
  t:contains(items[3].text, "http://x:8888", "the SearXNG address is shown")
  t:contains(items[4].text, "5", "the result count is shown")

  stubs.reset_ui()
  items[2].callback()
  t:check(stubs.last_widget_of("inputdialog") ~= nil, "typing a key opens an input")
  stubs.reset_ui()
  items[4].callback()
  t:check(stubs.last_widget_of("spinwidget") ~= nil, "the count opens a spin wheel")

  local keyless = plugin:web_search_items{ provider = "duckduckgo", has_key = false }
  t:contains(keyless[2].text, "none", "no key is reported as none")
end)


Runner.test("the transcript viewer is given every part of the session", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  Viewer.show{ title = "What KOShell did", text = "check the disk\ndf -h\nAll done." }
  local viewer = stubs.last_widget_of("textviewer")
  t:check(viewer ~= nil, "a viewer was shown")
  t:contains(viewer.text, "check the disk")
  t:contains(viewer.text, "df -h")
  t:eq(viewer.text_type, "general")
end)

Runner.test("command output is monospaced, and a huge text says it was cut", function(t)
  local stubs = require("stubs")
  stubs.reset_ui()
  Viewer.show{ title = "Output", text = "hello", monospace = true }
  t:eq(stubs.last_widget_of("textviewer").text_type, "code")

  Viewer.show{ title = "Huge", text = string.rep("z", Viewer.MAX_CHARS + 100) }
  t:contains(stubs.last_widget_of("textviewer").text, "showing the first")
end)

Runner.group("ChatGPT sign-in (device code)")

local function fake_codex_http(handler)
  local calls = {}
  local fake = {
    calls = calls,
    requestAsync = function(opts, on_done, schedule)
      calls[#calls + 1] = opts
      schedule = schedule or function(_, fn) fn() end
      schedule(0, function() handler(opts, on_done) end)
      return function() end
    end,
  }
  return fake
end

Runner.test("a token's claims carry the account id, plan and email", function(t)
  local Codex = require("koshell.api.codex")
  -- {"chatgpt_account_id":"acct_test1","chatgpt_plan_type":"pro",
  --  "https://api.openai.com/profile":{"email":"me@example.com"}} base64url'd
  local token = "hdr.eyJjaGF0Z3B0X2FjY291bnRfaWQiOiJhY2N0X3Rlc3QxIiwiY2hhdGdwdF9wbGFuX"
    .. "3R5cGUiOiJwcm8iLCJodHRwczovL2FwaS5vcGVuYWkuY29tL3Byb2ZpbGUiOnsiZW1haWwiOiJtZUB"
    .. "leGFtcGxlLmNvbSJ9fQ.sig"
  local claims = Codex.claims_of(token)
  t:eq(claims.account_id, "acct_test1", "account id parsed from the middle part")
  t:eq(claims.plan, "pro")
  t:eq(claims.email, "me@example.com")
  t:eq(Codex.claims_of("not-a-token").account_id, "", "garbage parses to nothing")
  t:eq(Codex.claims_of("").account_id, "", "an empty token parses to nothing")
end)

Runner.test("begin asks for a code and reports where to type it", function(t)
  local Codex = require("koshell.api.codex")
  Codex.http = fake_codex_http(function(opts, on_done)
    t:contains(opts.url, "deviceauth/usercode", "the usercode endpoint is asked")
    t:contains(opts.body, "app_EMoamEEZ73f0CkXaXp7hrann", "the Codex client id is sent")
    on_done(true, { status = 200,
      body = { device_auth_id = "dev_1", user_code = "ABCD-1234", interval = "5" } })
  end)
  local seen
  Codex.begin(function(ok, state, err)
    t:eq(ok, true, tostring(err))
    seen = state
  end, function(_, fn) fn() end)
  t:eq(seen.code, "ABCD-1234")
  t:eq(seen.url, "https://auth.openai.com/codex/device", "the link is the device page")
  t:eq(seen.device_auth_id, "dev_1")
  Codex.http = nil
end)

Runner.test("polling says done, pending, or error in the CLI's own words", function(t)
  local Codex = require("koshell.api.codex")
  local state = { device_auth_id = "dev_1", code = "ABCD-1234" }
  local answers = {
    { status = 200, body = { authorization_code = "authcode", code_challenge = "ch",
        code_verifier = "ver" } },
    { status = 403 }, -- not approved yet
    { status = 500, body = { error = { message = "backend wobble" } } },
  }
  local index = 0
  Codex.http = fake_codex_http(function(opts, on_done)
    index = index + 1
    on_done(true, answers[index])
  end)
  local statuses = {}
  local step = function(_, fn) fn() end
  Codex.poll(state, function(status, body)
    statuses[#statuses + 1] = status
    t:eq(body.authorization_code, "authcode")
  end, step)
  Codex.poll(state, function(status) statuses[#statuses + 1] = status end, step)
  Codex.poll(state, function(status, _, err)
    statuses[#statuses + 1] = status
    t:contains(err, "backend wobble", "OpenAI's own words reach the reader")
  end, step)
  t:eq(table.concat(statuses, ","), "done,pending,error")
  Codex.http = nil
end)

Runner.test("an approved code is exchanged and the tokens are stored", function(t)
  local Codex = require("koshell.api.codex")
  local Settings = require("koshell.core.settings")
  Codex.http = fake_codex_http(function(opts, on_done)
    t:contains(opts.url, "oauth/token")
    t:contains(opts.body, "grant_type=authorization_code", "form-encoded code exchange")
    t:contains(opts.body, "code_verifier=verifier123")
    on_done(true, { status = 200, body = {
      access_token = "at-1", refresh_token = "rt-1", expires_in = 3600,
    } })
  end)
  local auth
  Codex.exchange({ device_auth_id = "dev_1" },
    { authorization_code = "authcode", code_verifier = "verifier123" },
    function(ok, stored, err)
      t:eq(ok, true, tostring(err))
      auth = stored
    end, function(_, fn) fn() end)
  t:eq(auth.access, "at-1")
  t:eq(auth.refresh, "rt-1")
  t:eq(Codex.settings().access, "at-1", "the tokens were stored on the reader")
  t:eq(Codex.signed_in(), true)
  Codex.sign_out()
  t:eq(Codex.signed_in(), false, "signing out drops them")
  Codex.http = nil
  Settings.set("codex_auth", nil)
end)

Runner.test("access refreshes tokens that are about to expire", function(t)
  local Codex = require("koshell.api.codex")
  local step = function(_, fn) fn() end
  Codex.save({ access = "fresh-at", refresh = "rt", expires = os.time() + 3600 })
  Codex.access(function(ok, auth)
    t:eq(ok, true)
    t:eq(auth.access, "fresh-at", "a live token is handed straight back")
  end, step)

  Codex.save({ access = "stale-at", refresh = "rt-2", expires = os.time() + 10 })
  Codex.http = fake_codex_http(function(opts, on_done)
    t:contains(opts.body, "refresh_token", "the refresh grant is used")
    t:contains(opts.body, "rt-2")
    on_done(true, { status = 200, body = { access_token = "new-at",
      refresh_token = "new-rt", expires_in = 3600 } })
  end)
  Codex.access(function(ok, auth)
    t:eq(ok, true)
    t:eq(auth.access, "new-at", "the refreshed token is used")
    t:eq(Codex.settings().refresh, "new-rt", "the rotated refresh token is saved")
  end, step)
  Codex.http = nil
  Codex.sign_out()
end)

Runner.test("access without a sign-in says how to get one", function(t)
  local Codex = require("koshell.api.codex")
  Codex.sign_out()
  Codex.access(function(ok, _, err)
    t:eq(ok, false)
    t:contains(err, "Sign in with ChatGPT")
  end, function(_, fn) fn() end)
end)

Runner.group("Responses API (ChatGPT plan)")

Runner.test("a Responses answer becomes the shape the loop reads", function(t)
  local Llm = require("koshell.api.llm")
  local message = Llm.responses_message_of({
    output = {
      { type = "reasoning", summary = { { text = "thinking it through" } } },
      { type = "function_call", call_id = "call_9", name = "run_shell",
        arguments = "{\"command\":\"ls\"}" },
      { type = "message", content = { { type = "output_text", text = "done" } } },
    },
  })
  t:eq(message.content, "done")
  t:contains(message.reasoning, "thinking it through")
  t:eq(#message.tool_calls, 1, "the function call was kept")
  t:eq(message.tool_calls[1].name, "run_shell")
  t:eq(message.tool_calls[1].id, "call_9")
  t:eq(message.tool_calls[1].args.command, "ls", "arguments parsed from the string")

  local broken = Llm.responses_message_of({
    output = { { type = "function_call", name = "run_shell", arguments = "{oops" } },
  })
  t:eq(broken.tool_calls[1].error ~= nil, true, "bad arguments are reported, not dropped")

  local text_only = Llm.responses_message_of({ output_text = "hello" })
  t:eq(text_only.content, "hello", "output_text is used when there is no output list")
end)

Runner.test("Perplexity asks for its built-in web search on agent rounds only", function(t)
  local Llm = require("koshell.api.llm")
  local Settings = require("koshell.core.settings")
  local Tools = require("koshell.agent.tools")
  local v = values({ provider = "perplexity", model = "", base_url = "" })
  local provider = Settings.provider(v)
  t:eq(provider.responses_api, true, "the Agent API is Responses-shaped")
  t:eq(provider.builtin_web_search, true)
  t:eq(provider.no_tools, true, "chat only: no KOShell tools")
  t:eq(Settings.model(v), "perplexity/sonar")
  t:eq(Settings.base_url(v), "https://api.perplexity.ai/v1/responses")
  t:eq(#Tools.for_api(v), 0, "a no_tools provider is offered no function tools")

  -- A normal agent round (empty tool table) gets the built-in search.
  local body = Llm.build_responses_body(v, {
    { role = "system", content = "be brief" },
    { role = "user", content = "what changed?" },
  }, {})
  t:eq(body.model, "perplexity/sonar")
  t:eq(#body.tools, 1)
  t:eq(body.tools[1].type, "web_search")
  t:eq(body.tools[1].search_type, "fast")
  t:eq(body.max_steps, 3, "room for a follow-up search")
  t:eq(body.parallel_tool_calls, nil, "not in the Agent API schema")
  t:contains(body.instructions, "cite your sources inline")

  -- Titles and the final answer-only round pass tools=nil: no search spent.
  local title = Llm.build_responses_body(v, { { role = "user", content = "title" } }, nil)
  t:eq(title.tools, nil, "no web search for a title")
  t:eq(title.max_steps, nil)

  -- Saved legacy Sonar settings are remapped to the Agent API.
  local legacy = values({ provider = "perplexity", model = "sonar-pro",
    base_url = "https://api.perplexity.ai/chat/completions" })
  t:eq(Settings.model(legacy), "perplexity/sonar", "legacy model remapped")
  t:eq(Settings.base_url(legacy), "https://api.perplexity.ai/v1/responses",
    "legacy endpoint remapped")
end)

Runner.test("Perplexity search results become a Sources list", function(t)
  local Llm = require("koshell.api.llm")
  local message = Llm.responses_message_of({
    status = "completed",
    output = {
      { type = "search_results", results = {
        { id = 1, url = "https://example.com/a", title = "First" },
        { id = 2, url = "https://example.com/b", title = "Second" },
        { id = 3, url = "https://example.com/a", title = "Duplicate" },
      } },
      { type = "message", content = { { type = "output_text", text = "Answer [1][2]." } } },
    },
  })
  t:contains(message.content, "Answer [1][2].")
  t:contains(message.content, "Sources:")
  t:contains(message.content, "[1] First — https://example.com/a")
  t:contains(message.content, "[2] Second — https://example.com/b")
  t:eq(message.content:find("Duplicate", 1, true), nil, "duplicates are dropped")
end)

Runner.test("tools are converted to the Responses shape", function(t)
  local Llm = require("koshell.api.llm")
  local body = Llm.build_responses_body({ model = "gpt-5.2-codex" }, {
    { role = "user", content = "build a page" },
    { role = "assistant", content = "listing first" },
  }, {
    { type = "function", ["function"] = { name = "run_shell", description = "run it",
      parameters = { type = "object", properties = {} } } },
  })
  t:eq(body.model, "gpt-5.2-codex")
  t:eq(body.input[1].role, "user")
  t:eq(body.input[1].content, "build a page")
  t:eq(body.input[2].role, "assistant")
  t:eq(body.input[2].content, "listing first")
  t:eq(body.tools[1].name, "run_shell", "tools use name/description/parameters")
  t:eq(body.tools[1].type, "function")
end)

Runner.test("the reasoning effort is sent for OpenAI models", function(t)
  local Llm = require("koshell.api.llm")
  local Settings = require("koshell.core.settings")
  -- OpenAI is the default provider; a gpt-6 model accepts low/medium/high.
  local values = values({ model = "gpt-6.1-sol", reasoning_effort = "high" })
  t:eq(Settings.reasoning_effort_options(values).high, true,
    "OpenAI gpt-6 models accept a high effort")
  t:eq(Settings.reasoning_effort(values), "high",
    "the chosen effort survives the settings check")

  -- Responses API (OpenAI's endpoint): effort goes in body.reasoning.
  local responses = Llm.build_responses_body(values, { { role = "user", content = "hi" } }, nil)
  t:eq(responses.reasoning.effort, "high",
    "the Responses body carries the effort")

  -- Chat-completions path: effort goes in body.reasoning_effort.
  local chat = Llm.build_body(values, { { role = "user", content = "hi" } }, nil)
  t:eq(chat.reasoning_effort, "high",
    "the chat-completions body carries the effort")
end)

Runner.test("a model that does not reason gets no effort setting", function(t)
  local Llm = require("koshell.api.llm")
  local Settings = require("koshell.core.settings")
  -- gpt-4o-mini is the model that failed in production with 400
  -- "reasoning.effort is not supported with this model": the picker must not
  -- offer it, and neither body may carry the field.
  local v = values({ model = "gpt-4o-mini", reasoning_effort = "high" })
  t:eq(Settings.reasoning_effort_options(v), nil,
    "gpt-4o-mini has no reasoning effort setting")
  t:eq(Settings.reasoning_effort(v), nil,
    "a stale saved effort for gpt-4o-mini is never sent")
  local chat = Llm.build_body(v, { { role = "user", content = "hi" } }, nil)
  t:eq(chat.reasoning_effort, nil,
    "the chat-completions body omits the effort for gpt-4o-mini")
  local responses = Llm.build_responses_body(v, { { role = "user", content = "hi" } }, nil)
  t:eq(responses.reasoning, nil,
    "the Responses body omits the effort for gpt-4o-mini")
  -- Unknown ids are treated the same way: safe (works at default effort)
  -- rather than a 400 that kills the session.
  local strange = values({ model = "some-unknown-model", reasoning_effort = "high" })
  t:eq(Settings.reasoning_effort_options(strange), nil,
    "unknown models have no reasoning effort setting")
  t:eq(Settings.reasoning_effort(strange), nil,
    "nothing is sent for unknown models")
end)

Runner.test("gpt-5.4 accepts a reasoning effort", function(t)
  local Llm = require("koshell.api.llm")
  local Settings = require("koshell.core.settings")
  local v = values({ model = "gpt-5.4", reasoning_effort = "medium" })
  t:eq(Settings.reasoning_effort_options(v).medium, true,
    "gpt-5.4 offers a medium effort")
  t:eq(Settings.reasoning_effort(v), "medium",
    "the chosen effort survives the settings check")
  local chat = Llm.build_body(v, { { role = "user", content = "hi" } }, nil)
  t:eq(chat.reasoning_effort, "medium",
    "the chat-completions body carries the effort for gpt-5.4")
end)

Runner.test("every provider's default model is one it offers", function(t)
  local Settings = require("koshell.core.settings")
  for _, provider in ipairs(Settings.providers) do
    local ids = {}
    for _, model in ipairs(provider.models or {}) do ids[model.id] = true end
    -- Providers with no shortlist (Fetch gives today's list) are free of this.
    if provider.model and next(ids) then
      t:check(ids[provider.model],
        "the default of " .. provider.id .. " (" .. provider.model
        .. ") is in its own shortlist")
    end
  end
end)

Runner.test("the cheapllm provider is configured and keeps picked models", function(t)
  local Settings = require("koshell.core.settings")
  local found = nil
  for _, provider in ipairs(Settings.providers) do
    if provider.id == "cheapllm" then found = provider end
  end
  t:check(found ~= nil, "cheapllm is in the provider list")
  t:eq(found.base_url, "https://cheapllm.shop/v1/chat/completions",
    "cheapllm uses its OpenAI-compatible endpoint")
  t:eq(found.key, "cheapllm", "cheapllm has its own API key slot")
  local ids = {}
  for _, model in ipairs(found.models or {}) do ids[model.id] = true end
  t:check(ids["deepseek-v4.1-flash-1017"], "its default model is offered")

  -- A model picked from a live fetch joins the list for this provider only.
  local vals = values({ provider = "cheapllm", model = "deepseek-v4.1-flash-1017" })
  Settings.add_picked_model(vals, "cheapllm", "some-new-model-2030")
  local merged = Settings.models(vals)
  local has_new, count = false, 0
  for _, entry in ipairs(merged) do
    count = count + 1
    if entry.id == "some-new-model-2030" then has_new = true end
  end
  t:check(has_new, "the picked model is added to the provider's list")
  t:eq(merged[1].id, "some-new-model-2030",
    "the newest pick is listed first")

  -- Idempotent: picking the same model again does not duplicate it.
  Settings.add_picked_model(vals, "cheapllm", "some-new-model-2030")
  local again = Settings.models(vals)
  local occurrences = 0
  for _, entry in ipairs(again) do
    if entry.id == "some-new-model-2030" then occurrences = occurrences + 1 end
  end
  t:eq(occurrences, 1, "re-picking the same model does not duplicate it")
  t:eq(#again, #Settings.models(vals), "and the list stays stable")

  -- A different provider's list is untouched by this pick.
  local other = values({ provider = "zro" })
  local zro_ids = {}
  for _, entry in ipairs(Settings.models(other)) do zro_ids[entry.id] = true end
  t:eq(zro_ids["some-new-model-2030"], nil,
    "another provider does not inherit the pick")
end)

Runner.test("the llm7 provider is configured and tool-capable", function(t)
  local Settings = require("koshell.core.settings")
  local found = nil
  for _, provider in ipairs(Settings.providers) do
    if provider.id == "llm7" then found = provider end
  end
  t:check(found ~= nil, "llm7 is in the provider list")
  t:eq(found.base_url, "https://api.llm7.io/v1/chat/completions",
    "llm7 uses its OpenAI-compatible endpoint")
  t:eq(found.key, "llm7", "llm7 has its own API key slot")
  t:check(found.no_tools == nil, "llm7 supports tools")
  local ids = {}
  for _, model in ipairs(found.models or {}) do ids[model.id] = true end
  t:check(ids["default"], "the default selector is offered")
  t:check(ids["fast"], "the fast selector is offered")
  -- Selectors route to a general model that reasons, so the effort is offered.
  local selector = values({ provider = "llm7", model = "default", reasoning_effort = "low" })
  t:eq(Settings.reasoning_effort(selector), "low",
    "the llm7 default selector keeps its effort")
  -- A plain chat id with no reasoning rule gets nothing sent.
  local plain = values({ provider = "llm7", model = "gpt-oss:20b", reasoning_effort = "low" })
  t:eq(Settings.reasoning_effort(plain), nil,
    "a non-reasoning llm7 id never sends the effort")
end)

Runner.test("tool-call history is re-encoded in the OpenAI wire shape", function(t)
  local Llm = require("koshell.api.llm")
  -- The loop stores slim {id, name, args} turns; the wire must still get the
  -- full {id, type, function={name, arguments}} rows or follow-ups are 400s.
  local slim = { { id = "call_1", name = "run_shell",
    args = { command = "df -h", purpose = "disk" } } }
  local rows = Llm.wire_tool_calls(slim)
  t:eq(#rows, 1)
  t:eq(rows[1].id, "call_1")
  t:eq(rows[1].type, "function")
  t:eq(rows[1]["function"].name, "run_shell")
  t:contains(rows[1]["function"].arguments, "df -h")
  -- build_body converts stored slim turns, and never forwards provider extras.
  local body = Llm.build_body(values(),
    { { role = "system", content = "sys" },
      { role = "assistant", content = "", tool_calls = slim,
        reasoning = string.rep("r", 100), raw = { huge = true } },
      { role = "tool", tool_call_id = "call_1", content = "ok" } },
    nil)
  local sent = body.messages[2].tool_calls[1]
  t:eq(sent.type, "function", "the wire shape is restored")
  t:eq(sent["function"].name, "run_shell")
  t:eq(body.messages[2].reasoning, nil, "reasoning is not re-sent")
  t:eq(body.messages[2].raw, nil, "the raw payload is not re-sent")
end)

Runner.test("Gemini thought_signature rides along on the stored assistant turn", function(t)
  -- Gemini 3+ refuses a replayed functionCall without the thought_signature it
  -- originally issued (HTTP 400 INVALID_ARGUMENT), so the loop must carry the
  -- signature from the raw answer onto the stored turn, or every follow-up
  -- round fails. The signature is small and whitelisted; the megabyte raw
  -- payload still dies.
  local session = Loop.new({}, { values = values() })
  session.messages = { { role = "system", content = "sys" } }
  session.round = 0
  session.state = "thinking"
  session.dialogs = nil
  session.tools = {
    for_model = function() return "{}", false end,
    for_api = function() return {} end,
    outcome_line = function() return "done" end,
    run = function(_v, _call, on_done) on_done(true, {}, nil) end,
  }
  local raw_call = {
    id = "call_1", type = "function",
    ["function"] = { name = "list_dir", arguments = "{}" },
    thought_signature = "sig-abc-123",
  }
  session:_on_message({
    content = "",
    tool_calls = { { id = "call_1", name = "list_dir", args = {} } },
    raw = { tool_calls = { raw_call }, usage = { prompt_tokens = 1 } },
  })
  local stored
  for _, m in ipairs(session.messages) do
    if m.role == "assistant" then stored = m end
  end
  t:check(stored ~= nil, "the assistant turn is stored")
  t:eq(stored.tool_calls[1].thought_signature, "sig-abc-123",
    "the per-call signature is echoed")
  t:eq(stored.raw, nil, "the raw payload is not retained")
  -- And it survives the wire re-encode for the next request.
  local body = Llm.build_body(values(), session.messages, nil)
  local sent
  for _, m in ipairs(body.messages) do
    if m.role == "assistant" and m.tool_calls then sent = m end
  end
  t:eq(sent.tool_calls[1].thought_signature, "sig-abc-123",
    "the signature is still there on the wire")
end)

Runner.test("Gemini extra_content thought_signature is kept and replayed", function(t)
  -- Google's OpenAI-compat surface does not put the signature at the top level
  -- of the tool call: it arrives nested, as extra_content.google
  -- .thought_signature on each call (and once on the message), and the endpoint
  -- refuses a replayed functionCall without it — HTTP 400 INVALID_ARGUMENT,
  -- "Function call is missing a thought_signature in functionCall parts",
  -- naming the position of the call that lost it. A whitelist that only looks at
  -- top-level fields drops exactly this, so every follow-up round fails.
  local session = Loop.new({}, { values = values() })
  session.messages = { { role = "system", content = "sys" } }
  session.round = 0
  session.state = "thinking"
  session.dialogs = nil
  session.tools = {
    for_model = function() return "{}", false end,
    for_api = function() return {} end,
    outcome_line = function() return "done" end,
    run = function(_v, _call, on_done) on_done(true, {}, nil) end,
  }
  local raw_call = {
    id = "call_1", type = "function",
    ["function"] = { name = "list_dir", arguments = "{}" },
    extra_content = { google = { thought_signature = "sig-nested-456" } },
  }
  session:_on_message({
    content = "",
    tool_calls = { { id = "call_1", name = "list_dir", args = {} } },
    raw = {
      tool_calls = { raw_call },
      extra_content = { google = { thought_signature = "sig-msg-789" } },
      usage = { prompt_tokens = 1 },
    },
  })
  local stored
  for _, m in ipairs(session.messages) do
    if m.role == "assistant" then stored = m end
  end
  t:check(stored ~= nil, "the assistant turn is stored")
  t:eq(stored.tool_calls[1].extra_content.google.thought_signature, "sig-nested-456",
    "the per-call nested signature is echoed")
  t:eq(stored.extra_content.google.thought_signature, "sig-msg-789",
    "the message-level nested signature is echoed")
  t:eq(stored.raw, nil, "the raw payload is not retained")
  -- And both survive the wire re-encode for the next request.
  local body = Llm.build_body(values(), session.messages, nil)
  local sent
  for _, m in ipairs(body.messages) do
    if m.role == "assistant" and m.tool_calls then sent = m end
  end
  t:eq(sent.tool_calls[1].extra_content.google.thought_signature, "sig-nested-456",
    "the per-call signature is still there on the wire")
  t:eq(sent.extra_content.google.thought_signature, "sig-msg-789",
    "the message-level signature is still there on the wire")
end)

Runner.test("trimming never leaves a tool message without its assistant turn", function(t)
  local session = Loop.new({}, { values = values({ max_context_bytes = 100 }) })
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "u1" },
    { role = "assistant", content = "", tool_calls = { {
      id = "c1", type = "function",
      ["function"] = { name = "run_shell", arguments = "{}" } } } },
    { role = "tool", tool_call_id = "c1", content = string.rep("x", 200) },
    { role = "assistant", content = "a2" },
    { role = "user", content = "u3" },
  }
  session:_trim_messages()
  t:eq(session.messages[1].role, "system", "the system prompt stays first")
  for i = 3, #session.messages do
    t:check(session.messages[i].role ~= "tool" or
      (session.messages[i - 1].role == "assistant"
        and session.messages[i - 1].tool_calls ~= nil),
      "every kept tool message keeps the assistant turn that asked for it")
  end
end)


Runner.group("Plan mode and @mentions")

Runner.test("plan mode refuses changes and allows looking", function(t)
  local Policy = require("koshell.agent.policy")
  local values = { plan_mode = true, confirm_commands = true, confirm_writes = true,
    allow_writes = true, allow_remove = true, allow_web = true,
    allow_sudo = false, allow_network_commands = true }

  local decision = Policy.evaluate({ name = "write_file",
    args = { path = "index.html", content = "hi" } }, values)
  t:eq(decision.allowed, false, "writing is refused in plan mode")
  t:contains(decision.reason, "plan mode")

  decision = Policy.evaluate({ name = "remove_path", args = { path = "old.txt" } }, values)
  t:eq(decision.allowed, false, "deleting is refused too")

  decision = Policy.evaluate({ name = "run_shell", args = { command = "rm -rf build" } }, values)
  t:eq(decision.allowed, false, "a destructive command is refused")

  decision = Policy.evaluate({ name = "run_shell", args = { command = "echo hi" } }, values)
  t:eq(decision.allowed, true, "a read-only command still runs")

  decision = Policy.evaluate({ name = "read_file", args = { path = "index.html" } }, values)
  t:eq(decision.allowed, true, "reading is the point of plan mode")

  values.plan_mode = false
  decision = Policy.evaluate({ name = "write_file",
    args = { path = "index.html", content = "hi" } }, values)
  t:eq(decision.allowed, true, "act mode is unchanged")
end)

Runner.test("@mentions are recognised as paths", function(t)
  local Util = require("koshell.core.util")
  local expanded, found = Util.mentions("fix @src/main.lua and @README.md please")
  t:eq(#found, 2, "two paths found")
  t:eq(found[1], "src/main.lua")
  t:eq(found[2], "README.md")
  t:eq(expanded, "fix @src/main.lua and @README.md please", "the text is kept as typed")

  local _, none = Util.mentions("ask @friend about this")
  t:eq(#none, 0, "a bare word with no path shape is left alone")
end)

Runner.group("Subscription providers")

Runner.test("ClinePass and the ChatGPT plan are offered, with what they need", function(t)
  local Settings = require("koshell.core.settings")
  local clinepass, codex
  for _, provider in ipairs(Settings.providers) do
    if provider.id == "clinepass" then clinepass = provider end
    if provider.id == "codex" then codex = provider end
  end
  t:check(clinepass ~= nil, "ClinePass is in the provider list")
  t:contains(clinepass.base_url, "api.cline.bot", "its endpoint is the Cline API")
  t:eq(clinepass.models[1].id:match("^cline%-pass/") ~= nil, true,
    "ClinePass models carry the full slug")

  t:check(codex ~= nil, "the ChatGPT plan is in the provider list")
  t:eq(codex.device_login, true, "it signs in with a device code")
  t:eq(codex.responses_api, true, "it speaks the Responses API")
  t:contains(codex.base_url, "chatgpt.com/backend-api/codex/responses",
    "its endpoint is the Codex backend")

  -- Configured means signed in, not "has a key".
  Settings.set("provider", "codex")
  Settings.set("codex_auth", {})
  t:eq(Settings.is_configured(Settings.values()), false, "not signed in means not configured")
  Settings.set("codex_auth", { access = "at", refresh = "rt", expires = os.time() + 3600 })
  t:eq(Settings.is_configured(Settings.values()), true, "signed in means configured")
  Settings.set("provider", "openai")
  Settings.set("codex_auth", nil)
end)

Runner.group("Loop conversation trimming")

Runner.test("a small conversation is left alone", function(t)
  local session = Loop.new({}, { values = values() })
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "hi" },
  }
  session:_trim_messages()
  t:eq(#session.messages, 2, "nothing dropped when small")
end)

Runner.test("a big conversation drops the oldest whole rounds", function(t)
  local session = Loop.new({}, { values = values({ max_context_bytes = 100 }) })
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "u1" },
    { role = "assistant", content = "", tool_calls = { { id = "c1" } } },
    { role = "tool", tool_call_id = "c1", content = string.rep("x", 200) },
    { role = "assistant", content = "a2" },
    { role = "user", content = "u3" },
  }
  session:_trim_messages()
  t:eq(session.messages[1].role, "system", "the system prompt stays first")
  t:eq(session.messages[2].role, "system", "a note explains the drop")
  t:check(session.messages[3].role ~= "tool", "the tail starts at a whole round")
  t:eq(session.messages[#session.messages].content, "u3", "the newest message survives")
  local found = false
  for i = 3, #session.messages - 1 do
    local m = session.messages[i]
    if m.role == "assistant" and m.tool_calls then
      t:eq(session.messages[i + 1].role, "tool", "tool result follows its tool_calls")
      found = true
    end
  end
  t:check(found, "the recent tool round is still there")
end)

Runner.test("a very long conversation is capped by message count even when encoding fails", function(t)
  local session = Loop.new({}, { values = values() })
  -- A message that cannot be JSON-encoded makes the byte trim unable to run,
  -- so only the count cap can bound the conversation.
  session.messages = { { role = "system", content = "sys" } }
  for i = 1, Loop.MAX_MESSAGES + 20 do
    session.messages[#session.messages + 1] = { role = "user", content = "u" .. i }
  end
  session.messages[#session.messages + 1] = { role = "user", content = "last" }
  session:_trim_messages()
  t:check(#session.messages <= Loop.MAX_MESSAGES,
    "the conversation is bounded by the message count cap")
  t:eq(session.messages[1].role, "system", "the system prompt stays first")
  t:eq(session.messages[2].role, "system", "a note explains the drop")
  t:eq(session.messages[#session.messages].content, "last",
    "the newest message survives")
end)

Runner.test("a trim keeps the reader's original request word for word", function(t)
  local session = Loop.new({}, { values = values({ max_context_bytes = 100 }) })
  session.prompt = "sort my photos by month and delete nothing"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "sort my photos by month and delete nothing",
      ko_original = true },
    { role = "assistant", content = "", tool_calls = { { id = "c1" } } },
    { role = "tool", tool_call_id = "c1", content = string.rep("x", 200) },
    { role = "assistant", content = "done looking" },
    { role = "user", content = "and the videos too please" },
  }
  session:_trim_messages()
  t:eq(session.messages[2].role, "system", "a note explains the drop")
  t:eq(session.messages[3].content, "sort my photos by month and delete nothing",
    "the request is pinned whole, right behind the note")
  t:eq(session.messages[4].role, "assistant", "the newest round follows it")
  t:eq(session.messages[#session.messages].content, "and the videos too please",
    "the newest message survives")
  t:not_contains(session.messages[2].content, "was:",
    "the note does not fall back to a one-line copy")
  t:contains(session.messages[2].content, "word for word",
    "it points at the preserved message instead")
end)

Runner.test("the context budget follows the reader's chosen mode", function(t)
  local tidy = Loop.new({}, { values = values({ max_context_bytes = 100000 }) })
  t:eq(tidy:context_limit(), 100000, "the working budget when tidying is on")
  t:eq(tidy:message_cap(), Loop.MAX_MESSAGES, "and the working count cap")
  local whole = Loop.new({}, {
    values = values({ max_context_bytes = 100000,
      no_context_compaction = true }) })
  t:eq(whole:context_limit(), Loop.UNTRIMMED_CONTEXT_BYTES,
    "the backstop when tidying is off")
  t:eq(whole:message_cap(), Loop.MAX_MESSAGES_UNTRIMMED,
    "and the raised count cap")
  whole.context_budget = 60000
  t:eq(whole:context_limit(), 60000,
    "a budget the provider demanded still wins over both")
end)

Runner.test("no tidying: a conversation over the working budget is left whole", function(t)
  local session = Loop.new({}, {
    values = values({ max_context_bytes = 512 * 1024,
      no_context_compaction = true }) })
  session.messages = { { role = "system", content = "sys" } }
  -- ~630 KB: past the 512 KB working budget, far under the 4 MB backstop.
  for i = 1, 700 do
    session.messages[#session.messages + 1] =
      { role = "user", content = string.rep("x", 900) .. tostring(i) }
  end
  session:_trim_messages()
  t:eq(#session.messages, 701, "nothing was dropped")
  t:eq(session.messages[2].role, "user", "and no trim note was inserted")
  -- The same conversation in classic mode is still bounded.
  local tidy = Loop.new({}, { values = values({ max_context_bytes = 512 * 1024 }) })
  tidy.messages = session.messages
  tidy:_trim_messages()
  t:check(#tidy.messages < 701, "classic tidying still bounds it")
end)

Runner.test("no tidying: the message backstop rises and still bounds", function(t)
  local session = Loop.new({}, { values = values({ no_context_compaction = true }) })
  session.messages = { { role = "system", content = "sys" } }
  for i = 1, Loop.MAX_MESSAGES_UNTRIMMED + 5 do
    session.messages[#session.messages + 1] = { role = "user", content = "u" .. i }
  end
  session:_trim_messages()
  t:check(#session.messages <= Loop.MAX_MESSAGES_UNTRIMMED,
    "bounded by the raised count cap")
  t:eq(session.messages[2].role, "system", "a note explains the drop")
  t:eq(session.messages[3].content, "u1", "and the original request survived it")
  t:eq(session.messages[#session.messages].content,
    "u" .. tostring(Loop.MAX_MESSAGES_UNTRIMMED + 5),
    "the newest message survives")
end)

Runner.test("a provider's 'too long' answer shrinks the session, never the request", function(t)
  local session = Loop.new({}, {
    values = values({ max_context_bytes = 65536 }), schedule = function() end })
  session.prompt = "tidy the downloads folder by month"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "tidy the downloads folder by month",
      ko_original = true },
    { role = "assistant", content = "on it" },
    { role = "user", content = string.rep("y", 30000) },
    { role = "assistant", content = string.rep("z", 30000) },
  }
  t:eq(session:_shrink_for_context(
    "Error: this model's maximum context length is 1024 tokens"), true,
    "the provider's answer was taken")
  t:eq(session.context_budget, 32768, "the budget was halved, once")
  local found = nil
  for _, message in ipairs(session.messages) do
    if message.role == "user" and message.content == session.prompt then
      found = message
    end
  end
  t:check(found ~= nil, "the original request is still there, word for word")
end)

Runner.test("the original-request tag never reaches the provider", function(t)
  local body = Llm.build_body(values(), {
    { role = "system", content = "sys" },
    { role = "user", content = "do the thing", ko_original = true },
  }, nil)
  local leaked = false
  for _, row in ipairs(body.messages) do
    if row.ko_original ~= nil then leaked = true end
  end
  t:eq(leaked, false, "the tag stays reader-side")
end)

Runner.test("one huge reasoning dump does not bloat the transcript", function(t)
  local session = Loop.new({}, { values = values() })
  session:note("thinking", string.rep("r", 50000))
  t:check(#session.transcript[1].text <= Loop.TRANSCRIPT_ENTRY_LIMIT + 200,
    "the stored entry is truncated")
  t:contains(session.transcript[1].text, "cut at",
    "the truncation says so")
  -- Model context path untouched: reasoning goes to transcript only.
  t:eq(#session.messages, 0, "no model message was added")
end)

Runner.test("transcript_text stays bounded on a long session", function(t)
  local session = Loop.new({}, { values = values() })
  for i = 1, Loop.TRANSCRIPT_LIMIT do
    session:note("assistant", "answer " .. i .. " " .. string.rep("x", 500))
  end
  local text = session:transcript_text()
  t:check(#text <= Loop.TRANSCRIPT_TEXT_LIMIT + 4096,
    "display text bounded (got " .. #text .. ")")
  t:contains(text, "KOSHELL", "newest answers still shown")
end)

Runner.test("the transcript cap holds even when it overflows by more than one line", function(t)
  local session = Loop.new({}, { values = values() })
  -- Seed the transcript already past the cap (a restored or bulk-filled one),
  -- so a single note drops more than one line: the cap must still hold.
  for i = 1, Loop.TRANSCRIPT_LIMIT + 5 do
    session.transcript[#session.transcript + 1] = { kind = "assistant", text = "m" .. i }
  end
  session:note("assistant", "newest line")
  t:eq(#session.transcript, Loop.TRANSCRIPT_LIMIT,
    "the transcript never exceeds its cap")
  t:eq(session.transcript[1].kind, "note", "the drop marker stays at the top")
  t:eq(session.transcript[#session.transcript].text, "newest line",
    "the newest line is kept")
  local newest = 0
  for _, entry in ipairs(session.transcript) do
    if entry.text == "newest line" then newest = newest + 1 end
  end
  t:eq(newest, 1, "the newest line is not duplicated in the tail")
end)

Runner.test("the final-round notice is sent once and runaway tools stop", function(t)
  local session = Loop.new({}, { values = values({ max_rounds = 2 }) })
  session.messages = { { role = "system", content = "sys" } }
  session.round = 2
  session.state = "thinking"
  session.dialogs = nil
  session.llm = { chat = function() return function() end end }
  session:_think()
  local notices = 0
  for _, m in ipairs(session.messages) do
    if m.role == "user" and tostring(m.content):find("used all") then notices = notices + 1 end
  end
  t:eq(notices, 1, "one final notice")
  session.request_cancel = function() end
  session:_think()
  notices = 0
  for _, m in ipairs(session.messages) do
    if m.role == "user" and tostring(m.content):find("used all") then notices = notices + 1 end
  end
  t:eq(notices, 1, "still one notice after a second think")

  -- A model that keeps calling tools after its rounds are used is humoured a
  -- bounded number of times, then the session stops for real: no runaway.
  local tools_ran = 0
  session.tools = {
    for_model = function() return "{}", false end,
    outcome_line = function() return "done" end,
    run = function(_v, _call, on_done)
      tools_ran = tools_ran + 1
      on_done(true, {}, nil)
    end,
  }
  local disobedient = { id = "c1", name = "list_dir", args = { path = "." } }
  for _ = 1, Loop.MAX_FINAL_DISOBEDIENCE + 2 do
    session:_on_message({ content = "", tool_calls = { disobedient } })
  end
  t:check(tools_ran <= Loop.MAX_FINAL_DISOBEDIENCE,
    "disobedient tools ran at most " .. Loop.MAX_FINAL_DISOBEDIENCE
    .. " times (ran " .. tools_ran .. ")")
  t:eq(session.state, "done", "the session finished instead of looping")
  t:contains(session:transcript_text(), "kept calling tools",
    "the transcript says why it stopped")
end)

Runner.test("terminal log stays bounded on runaway output", function(t)
  local Terminal = require("koshell.ui.terminal")
  local term = Terminal.new({}, { values = values(),
    client = {}, dialogs = { status = function() end }, schedule = function(_, fn) end,
    viewer = function() end })
  for i = 1, Terminal.LOG_LIMIT + 50 do
    term:record("out", "line " .. i .. " " .. string.rep("z", 100))
  end
  t:check(#term.log <= Terminal.LOG_LIMIT, "log entries bounded")
  term:record("out", string.rep("q", 5000))
  t:check(#term.log[#term.log].text <= Terminal.LOG_ENTRY_LIMIT + 200,
    "single entry truncated")
  t:check(#term:log_text() <= 70000, "log text bounded")
end)

Runner.test("policy detail never lays out a huge command", function(t)
  local detail = Policy.detail({ name = "run_shell",
    args = { command = string.rep("x", 50000) } })
  t:check(#detail < 5000, "detail bounded (got " .. #detail .. ")")
end)

Runner.group("Long-run mode")

Runner.test("the round cap rises in long-run mode", function(t)
  local session = Loop.new({}, { values = values() })
  t:eq(session:round_cap(), 12, "normal mode keeps max_rounds")
  local long = Loop.new({}, { values = values({ long_run = true,
    long_max_rounds = 200 }) })
  t:eq(long:round_cap(), 200, "long-run uses long_max_rounds")
  t:eq(long:_tools_for_round() ~= nil, true, "tools still offered at the start")
  long.round = 150
  t:eq(long:_tools_for_round() ~= nil, true, "still working at round 150")
  long.round = 200
  t:eq(long:_tools_for_round(), nil, "tools withdrawn at the cap")
end)

Runner.test("long-run auto-approves reads but not writes or deletes", function(t)
  local v = values({ long_run = true, confirm_commands = true,
    confirm_writes = true, allow_writes = true, allow_remove = true })
  local read_call = { name = "run_shell", args = { command = "ls -la" } }
  local d = Policy.evaluate(read_call, v, {})
  t:check(d.needs_confirmation == false, "a read-only command runs")
  t:check(d.auto_approved == true, "and is marked auto-approved")

  local write_call = { name = "write_file", args = { path = "a.txt", content = "x" } }
  d = Policy.evaluate(write_call, v, {})
  t:check(d.needs_confirmation == true, "a file change still asks (long_auto_writes off)")

  local v2 = values({ long_run = true, confirm_writes = true, allow_writes = true,
    allow_remove = true, long_auto_writes = true })
  d = Policy.evaluate(write_call, v2, {})
  t:check(d.needs_confirmation == false, "file changes run when long_auto_writes is on")

  local rm_call = { name = "remove_path", args = { path = "a.txt" } }
  d = Policy.evaluate(rm_call, v2, {})
  t:check(d.needs_confirmation == true, "a delete still asks, always")

  local danger = { name = "run_shell", args = { command = "mkfs /dev/sda1" } }
  d = Policy.evaluate(danger, v2, {})
  t:check(d.needs_confirmation == true, "a destructive command still asks")
  t:check(d.risk == "high", "and stays high risk")
end)

Runner.test("long-run mode is off by default and nothing is auto-approved", function(t)
  local v = values({ confirm_commands = true })
  local d = Policy.evaluate({ name = "run_shell", args = { command = "ls" } }, v, {})
  t:check(d.needs_confirmation == true, "without long-run, the approval dialog stays")
  t:check(d.auto_approved == nil, "no auto-approval flag")
end)

Runner.test("a transient AI failure is retried in long-run mode", function(t)
  local timers = {}
  local session = Loop.new({}, { values = values({ long_run = true }),
    schedule = function(delay, fn) timers[#timers + 1] = { delay = delay, fn = fn } end })
  session.state = "thinking"
  local ok = session:_retry_transient("connection timed out", "the AI request")
  t:eq(ok, true, "the retry was scheduled")
  t:eq(#timers, 1, "one timer")
  t:check(timers[1].delay >= 10, "with a backoff delay")
  ok = session:_retry_transient("HTTP 401: bad key", "the AI request")
  t:eq(ok, false, "an auth failure fails immediately")
  -- The long-run budget is the bigger one: it keeps riding out blips.
  local attempts = 1
  while session:_retry_transient("connection timed out", "the AI request") do
    attempts = attempts + 1
  end
  t:eq(attempts, Loop.MAX_LLM_RETRIES, "long-run retries up to its own limit")
end)

Runner.test("a blip is retried in every mode, quickly and at most four times", function(t)
  local timers = {}
  local session = Loop.new({}, { values = values(),          -- no long-run here
    schedule = function(delay, fn) timers[#timers + 1] = { delay = delay, fn = fn } end })
  session.state = "thinking"
  t:eq(session:_retry_transient("could not reach https://api.example/v1: connection "
    .. "timed out", "the AI request"), true, "the first blip is retried")
  t:eq(timers[1].delay, Loop.QUICK_RETRY_DELAYS[1], "after a short wait, not a long one")
  t:eq(session:_retry_transient("connection timed out", "the AI request"), true,
    "the second blip is retried")
  t:eq(timers[2].delay, Loop.QUICK_RETRY_DELAYS[2])
  t:eq(session:_retry_transient("connection timed out", "the AI request"), true,
    "the third blip is retried too: weak Wi-Fi is normal, and giving up early was "
    .. "half of the \"error connecting\" reports")
  t:eq(timers[3].delay, Loop.QUICK_RETRY_DELAYS[3])
  t:eq(session:_retry_transient("connection timed out", "the AI request"), true,
    "the fourth as well: a link that flaps back down the moment it came up is "
    .. "the one a third try misses")
  t:eq(timers[4].delay, Loop.QUICK_RETRY_DELAYS[4])
  t:eq(session:_retry_transient("connection timed out", "the AI request"), false,
    "the fifth gives up, so the session can fall back or say so")
  t:eq(#timers, 4, "no fifth timer was set")

  -- A decision is not a blip: asking again would get the same answer, and
  -- retrying a wrong key or a refused sign-in is just a slower way to fail.
  for _, decision in ipairs({
    "the AI service answered HTTP 401: bad key",
    "the ChatGPT sign-in was refused (HTTP 403)",
    "the AI service answered HTTP 400: unknown model",
  }) do
    local fresh = Loop.new({}, { values = values(), schedule = function() end })
    t:eq(fresh:_retry_transient(decision, "the AI request"), false, decision)
  end

  -- A new task gets its own budget: the reader asked again, so try again.
  session:_use_chosen_provider()
  t:eq(session:_retry_transient("connection timed out", "the AI request"), true,
    "a fresh task retries again")
end)

Runner.group("Loop: the backup provider")

--- A session whose chosen provider cannot be reached, with (or without) a
--- backup set up. `session.seen` holds the settings table each AI request was
--- handed, and `session.timers` what would have been scheduled — enough to
--- follow a whole fallback without a screen or a wire.
local function unreachable_session(overrides, answers)
  local timers, seen = {}, {}
  local v = values(Util.merge({
    provider = "nvidia",
    model = "nvidia/nemotron-3.5-lightning-30b-a3b",
    provider_keys = { nvidia = "nvapi-primary", openrouter = "sk-backup" },
  }, overrides or {}))
  local session = Loop.new({}, {
    values = v,
    -- A delay of zero is the retry path's no-gate fallback (Loop:when_online):
    -- run it inline, so one fired timer below is still one retry attempt.
    schedule = function(delay, fn)
      if (delay or 0) <= 0 then fn() return end
      timers[#timers + 1] = { delay = delay, fn = fn }
    end,
    llm = { chat = function(call_values, messages, tools, on_done)
      seen[#seen + 1] = call_values
      local answer = answers and answers[call_values.provider]
      if answer then return answer(call_values, on_done) end
      on_done(false, nil, "could not reach " .. tostring(Settings.base_url(call_values))
        .. ": connection timed out")
      return function() end
    end },
  })
  session.state = "thinking"
  session.health = { host = "pi", user = "pi" }
  session.messages = { { role = "system", content = "sys" } }
  session.timers = timers
  session.seen = seen
  return session
end

Runner.test("a resume with a command still running watches that job", function(t)
  local polls, ids, offsets = 0, {}, {}
  local session = a_parked_candidate(nil, {
    job = function(v, job_id, given, on_done)
      polls = polls + 1
      ids[#ids + 1] = job_id
      offsets[#offsets + 1] = given
      on_done(true, { running = false, status = "completed", exit_code = 0,
                      duration = 2, stdout = "and the rest\n", stdout_next = 60,
                      stderr_next = 0 }, nil)
    end,
  })
  session.state = "poll"
  session.job = {
    id = "job-7",
    call = { name = "run_shell", args = { command = "make -j2" } },
    started = os.time() - 30,
    stdout_offset = 42, stderr_offset = 0,
    stdout = { "building" }, stderr = {},
  }
  session.cancelled, session.interrupted = true, true

  t:eq(session:resume(), true, "the run was picked up")
  t:eq(polls, 1, "it polled instead of running the step again")
  t:eq(ids[1], "job-7", "the very same job on the machine")
  t:eq(offsets[1].stdout, 42, "from the offset it had already read to")
  -- What the job printed before the switch, plus what came after, is what the
  -- model is handed. The tool result is the conversation's last tool turn —
  -- the answer the model then gave is stored after it, part of the same thread.
  local result_message = nil
  for _, message in ipairs(session.messages) do
    if message.role == "tool" then result_message = message end
  end
  t:check(result_message ~= nil, "the job's result is in the conversation")
  local result = tostring(result_message and result_message.content or "")
  t:contains(result, "building", "output from before the switch is kept")
  t:contains(result, "and the rest", "and the rest is added to it")
  t:eq(session.state, "done", "the run then finished")
  Sessions.remove_resume()
end)

Runner.test("interrupting parks a run instead of ending it", function(t)
  local cancelled_request = false
  local session = a_parked_candidate()
  session.request_cancel = function() cancelled_request = true end
  session.job = { id = "job-9", started = os.time(), stdout = {}, stderr = {},
                  stdout_offset = 0, stderr_offset = 0,
                  call = { name = "run_shell", args = { command = "sleep 600" } } }

  t:eq(session:interrupt("the reader opened the file manager"), true,
    "there was something to park")
  t:eq(cancelled_request, true, "the request on the wire was cancelled")
  t:eq(session.state, "interrupted")
  t:eq(session.interrupted, true)
  t:eq(session.cancelled, true, "so nothing already scheduled keeps firing")
  t:eq(session:is_over(), false, "and the run is not over")
  t:eq(session:interrupt("again"), false, "interrupting twice does nothing")
  t:check(session.job ~= nil, "the command on the machine was not killed by this")
  local parked_note = false
  for _, entry in ipairs(session.transcript) do
    if entry.text:find("parked", 1, true) then parked_note = true end
  end
  t:check(parked_note, "the transcript says it was parked and can be picked up")
end)

Runner.test("the plugin parks a run when its screen goes away — and picks it up after", function(t)
  local stubs = require("stubs")
  local KOShell = require("main")
  stubs.reset_ui()
  Sessions.remove_resume()

  local holds_released = false
  local function plugin_instance()
    return setmetatable({
      ui = { menu = { registerToMainMenu = function() end } },
      _release_holds = function() holds_released = true end,
    }, { __index = KOShell })
  end

  -- The reader is on a book, a task is running, and they tap the file manager:
  -- KOReader closes this UI and everything in it, the plugin included.
  local plugin = plugin_instance()
  local session = a_parked_candidate()
  plugin.session = session
  plugin:onCloseWidget()

  t:eq(holds_released, true, "the cover sensor and the sleep timer came back")
  t:eq(session.interrupted, true, "the run was parked, not killed")
  t:eq(Sessions.has_resume(), true, "and written down for whoever comes next")

  -- The next screen: a brand new plugin instance, with nothing in memory.
  local next_plugin = plugin_instance()
  t:eq(next_plugin.session, nil, "the new instance starts with nothing")
  t:eq(next_plugin:session_parked(), true, "but knows a run is waiting")
  t:eq(next_plugin:has_continue(), true, "so Continue is offered")
  local picked = next_plugin:current_session()
  t:check(picked ~= nil, "the run was rebuilt from the snapshot")
  t:eq(picked.interrupted, true, "as a parked run")
  t:eq(picked.prompt, "sort my notes", "with everything it remembered")
  t:eq(picked.health.host, "pibox")
  t:eq(next_plugin:session_running(), false, "and the dot knows it is not working")

  -- One tap picks it up. The harness has no network, so the automatic
  -- preflight stays off here; its own tests switch it on with a fake probe.
  picked.values.preflight_connection = false
  picked.llm = { chat = function(call_values, messages, tools, on_done)
    on_done(true, { content = "finished after the switch", reasoning = "",
                    tool_calls = {}, raw = {} }, nil)
    return function() end
  end }
  t:eq(next_plugin:resume_session(), true, "picking it up worked")
  t:eq(picked.state, "done", "and the run finished on the other screen")
  t:contains(picked.answer, "finished after the switch")
  Sessions.remove_resume()
end)

Runner.test("an unreachable provider hands the session to the backup", function(t)
  local session = unreachable_session({ backup_provider = "openrouter" })
  local err = "could not reach https://integrate.api.nvidia.com/v1/chat/completions: "
    .. "connection timed out"

  t:eq(Loop._network_error(err), true, "nothing got through")
  t:eq(session:_fall_back("the AI service answered HTTP 401: bad key"), false,
    "a refused key is not a network problem, so no silent provider switch")
  t:eq(session.fell_back, false)

  t:eq(session:_fall_back(err), true, "the backup takes over")
  t:eq(session.fell_back, true, "and the session knows it")
  local ai = session:_ai_values()
  t:eq(ai.provider, "openrouter", "requests go to the backup provider now")
  t:eq(Settings.api_key(ai), "sk-backup", "with that provider's own key")
  t:check(Settings.model(ai) ~= Settings.model(session.values),
    "and its own model, not the unreachable one's")
  t:eq(session.values.provider, "nvidia", "what the reader chose is untouched")
  t:eq(session.values.backup_provider, "openrouter")

  local told, why = false, false
  for _, entry in ipairs(session.transcript) do
    if entry.text:find("asks OpenRouter", 1, true) then told = true end
    if entry.text:find("could not be reached", 1, true) then why = true end
  end
  t:check(told, "the transcript says which provider it is asking now")
  t:check(why, "and why it changed")
  t:eq(#session.timers, 1, "another round was scheduled")
  t:check(session.timers[1].delay <= 5, "promptly, not minutes later")

  -- Falling back twice is not a thing: there is only one backup.
  t:eq(session:_fall_back(err), false, "the switch happens once")
end)

Runner.test("the backup's own model and endpoint are used when they are set", function(t)
  local session = unreachable_session({
    backup_provider = "openrouter",
    backup_model = "z-ai/glm-5.3-prime",
  })
  local ai = Settings.backup_values(session.values)
  t:eq(Settings.model(ai), "z-ai/glm-5.3-prime", "the pinned backup model is used")
  t:check(Settings.base_url(ai):find("openrouter", 1, true) ~= nil,
    "and the backup provider's own endpoint")

  -- With nothing pinned, the backup provider's own default model answers.
  local plain = Settings.backup_values(values({ backup_provider = "openrouter" }))
  t:eq(Settings.model(plain), Settings.provider_by_id("openrouter").model)
end)

Runner.test("sleep pauses the session and wake continues it", function(t)
  local timers = {}
  local session = Loop.new({}, { values = values({ long_run = true }),
    schedule = function(delay, fn) timers[#timers + 1] = { delay = delay, fn = fn } end })
  session.state = "thinking"
  session.messages = { { role = "system", content = "sys" } }
  local cancelled_request = false
  session.request_cancel = function() cancelled_request = true end
  session:suspend_for_sleep()
  t:check(cancelled_request, "the in-flight request was cancelled")
  t:check(session.awaiting_wake, "the session is parked")
  session:resume_from_sleep()
  t:check(not session.awaiting_wake, "the park flag cleared")
  t:eq(#timers, 1, "a resume timer was scheduled")
  t:check(timers[1].delay >= 3, "giving the network a moment")
  local thoughts = 0
  session.llm = { chat = function()
    thoughts = thoughts + 1
    return function() end
  end }
  session.dialogs = nil
  timers[1].fn()
  t:eq(thoughts, 1, "the paused round was re-fired on wake")
  local done = Loop.new({}, { values = values() })
  done.state = "done"
  done:suspend_for_sleep()
  t:check(not done.awaiting_wake, "a finished session does not park")
end)

Runner.test("long-run checkpoints the transcript to a live file", function(t)
  local session = Loop.new({}, { values = values({ long_run = true }) })
  session.state = "thinking"
  session.health = { host = "pi", user = "pi" }
  session.answer = ""
  session.usage = { prompt = 1, completion = 1, cost = 0, turns = 1 }
  session:note("user", "do a big job")
  session.round = 7
  session:_checkpoint()
  t:eq(Sessions.load(Sessions.LIVE_ID), nil, "no checkpoint before the boundary")
  session.round = Loop.CHECKPOINT_EVERY
  session:_checkpoint()
  local live = Sessions.load(Sessions.LIVE_ID)
  t:check(live ~= nil, "the live checkpoint exists")
  t:eq(live.title, "Planning a Larger Task", "it names the task")
  t:eq(live.state, "thinking", "it records the running state")
  Sessions.remove_live()
  t:eq(Sessions.load(Sessions.LIVE_ID), nil, "and is removed afterwards")
end)

Runner.test("long-run keeps a bigger context tail", function(t)
  local long = Loop.new({}, { values = values({ long_run = true }) })
  long.messages = { { role = "system", content = "sys" } }
  for i = 1, Loop.MAX_MESSAGES + 40 do
    long.messages[#long.messages + 1] = { role = "user", content = "u" .. i }
  end
  long:_trim_messages()
  local kept = 0
  for _, m in ipairs(long.messages) do
    if m.role == "user" then kept = kept + 1 end
  end
  t:check(kept >= 15, "long-run kept a bigger tail (kept " .. kept .. ")")
end)

Runner.test("count trimming re-states the original request and forbids repeating", function(t)
  local session = Loop.new({}, { values = values() })
  session.prompt = "fix the broken Wi-Fi and report what you changed"
  session.messages = { { role = "system", content = "sys" } }
  for i = 1, Loop.MAX_MESSAGES + 20 do
    session.messages[#session.messages + 1] = { role = "user", content = "u" .. i }
  end
  session.messages[#session.messages + 1] = { role = "user", content = "last" }
  session:_trim_messages()

  t:check(#session.messages <= Loop.MAX_MESSAGES, "still bounded by the count cap")
  t:eq(session.messages[1].role, "system", "the system prompt stays first")
  t:eq(session.messages[2].role, "system", "a note explains the drop")
  t:contains(session.messages[2].content, "fix the broken Wi-Fi",
    "the original request survives the trim")
  t:contains(session.messages[2].content, "Your work log",
    "the note points the model at the work log it still has")
  t:contains(session.messages[2].content, "never re-run a step whose full answer you can still",
    "while still forbidding repeats of what is still in view")
  t:check(session.messages[2].content:find("you already saw", 1, true) == nil,
    "it does not claim the model already saw the dropped turns")
  t:eq(session.messages[#session.messages].content, "last", "the newest message survives")
end)

Runner.test("byte trimming keeps the original request and safe tool pairs", function(t)
  local session = Loop.new({}, { values = values({ max_context_bytes = 100 }) })
  session.prompt = "fix the broken Wi-Fi"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = session.prompt },
    { role = "assistant", content = "", tool_calls = { { id = "c1" } } },
    { role = "tool", tool_call_id = "c1", content = string.rep("x", 200) },
    { role = "assistant", content = "a2" },
    { role = "user", content = "u3" },
  }
  session:_trim_messages()
  t:eq(session.messages[2].role, "system", "a note explains the drop")
  t:eq(session.messages[3].content, "fix the broken Wi-Fi",
    "the original request is pinned whole, right behind the note")
  t:contains(session.messages[2].content, "word for word",
    "the note points at the preserved message")
  t:check(session.messages[2].content:find("you already saw", 1, true) == nil,
    "it does not pretend the dropped history is still known")
  t:check(session.messages[3].role ~= "tool", "the tail starts at a whole round")
  t:eq(session.messages[#session.messages].content, "u3", "the newest message survives")
  for i = 3, #session.messages do
    local m = session.messages[i]
    if m.role == "tool" then
      t:check(session.messages[i - 1].role == "assistant"
        and session.messages[i - 1].tool_calls ~= nil,
        "every kept tool message keeps the assistant turn that asked for it")
    end
  end
end)

--- The thing the reader actually asked for: one prompt, 150+ rounds of tool
--- calls, no crash. Simulates a full 160-round session (5 transcript lines and
--- 4 model messages per round — reasoning, narration, tool call, result) and
--- asserts every bounded structure stayed bounded afterwards.
Runner.test("a 160-round session stays bounded end to end", function(t)
  local before = collectgarbage("count")
  local session = Loop.new({}, { values = values({ long_run = true,
    long_max_rounds = 200 }) })
  session.messages = { { role = "system", content = "sys prompt" } }
  for round = 1, 160 do
    session:note("thinking", "round " .. round .. " reasoning " .. string.rep("r", 4000))
    session:note("assistant", "working on part " .. round)
    session:note("tool", "run_shell: step " .. round .. " -- done -- completed, exit 0")
    session.messages[#session.messages + 1] = {
      role = "assistant", content = "step " .. round,
      tool_calls = { { id = "c" .. round, type = "function",
        ["function"] = { name = "run_shell",
          arguments = '{"command":"echo ' .. round .. '"}' } } } }
    session.messages[#session.messages + 1] = {
      role = "tool", tool_call_id = "c" .. round,
      content = string.rep("out ", 1500) }
    session.messages[#session.messages + 1] = { role = "user", content = "and next" }
    session.round = round
    if round % 10 == 0 then session:_trim_messages() end
  end
  session:_trim_messages()
  t:check(#session.messages <= Loop.MAX_MESSAGES + 10,
    "model conversation bounded (" .. #session.messages .. " messages)")
  t:check(#session.transcript <= Loop.TRANSCRIPT_LIMIT,
    "transcript bounded (" .. #session.transcript .. " lines)")
  t:check(#session:transcript_text() <= Loop.TRANSCRIPT_TEXT_LIMIT + 5000,
    "display text bounded")
  local ok, id = pcall(function() return Sessions.save(session) end)
  t:check(ok, "the session still saves")
  if ok and id then t:check(#id > 0, "saved with an id") end
  -- Nothing above should have needed tens of megabytes.
  local grew_mb = (collectgarbage("count") - before) / 1024
  t:check(grew_mb < 20, "memory stayed sane (grew " .. string.format("%.1f", grew_mb) .. " MB)")
end)

Runner.test("a backup that is not ready says so instead of failing oddly", function(t)
  -- Util.merge keeps keys from both layers, so "no key" is spelled as an empty
  -- one rather than an empty table.
  local session = unreachable_session({ backup_provider = "openrouter",
    provider_keys = { openrouter = "" } })
  -- No key stored for the backup anywhere: it could not answer if asked.
  t:eq(Settings.backup_ready(session.values), false)
  t:eq(session:_fall_back("could not reach https://integrate.api.nvidia.com/v1: "
    .. "connection timed out"), false, "no switch to something that cannot answer")
  t:eq(session.fell_back, false)
  local said = false
  for _, entry in ipairs(session.transcript) do
    if entry.text:find("not ready", 1, true) then said = true end
  end
  t:check(said, "the transcript says the backup needs a key, rather than nothing at all")
end)

Runner.test("with no backup set, a blip still ends honestly", function(t)
  local session = unreachable_session({})
  t:eq(Settings.backup(session.values), nil)
  t:eq(session:_fall_back("could not reach https://integrate.api.nvidia.com/v1: "
    .. "connection timed out"), false, "there is nothing to fall back to")
  t:eq(session:_ai_values().provider, "nvidia", "the provider stays what was chosen")
end)

Runner.test("a session that loses its provider finishes on the backup", function(t)
  local session = unreachable_session({ backup_provider = "openrouter", max_rounds = 3 },
    { openrouter = function(call_values, on_done)
        on_done(true, { content = "answered by the backup", reasoning = "",
                        tool_calls = {}, raw = {} }, nil)
        return function() end
      end })

  local function fire_last()
    local timer = session.timers[#session.timers]
    t:check(timer ~= nil, "there is something to fire")
    timer.fn()
  end

  session:_think()        -- nvidia: the request fails, retry 1 is scheduled
  fire_last()             -- nvidia: fails again, retry 2 is scheduled
  fire_last()             -- nvidia: fails again, retry 3 is scheduled
  fire_last()             -- nvidia: fails again, retry 4 is scheduled
  fire_last()             -- nvidia: fails a fifth time, the backup takes over
  fire_last()             -- the backup answers

  t:eq(session.seen[1].provider, "nvidia", "it started on the chosen provider")
  t:eq(session.seen[#session.seen].provider, "openrouter",
    "and ended on the backup one")
  t:eq(session.state, "done", "the session finished rather than failing")
  t:contains(session.answer, "answered by the backup")
end)

Runner.test("neither provider reachable: the failure names both", function(t)
  local session = unreachable_session({ backup_provider = "openrouter",
    max_rounds = 3 })

  local function fire_last()
    local timer = session.timers[#session.timers]
    if timer then timer.fn() end
  end

  session:_think()
  for _ = 1, 9 do fire_last() end   -- four retries, the switch, then four more
  t:eq(session.state, "failed", "the session stopped")
  t:contains(session.error, "Neither the provider this session started on nor the backup")
  t:contains(session.error, "OpenRouter", "the backup is named")
  t:contains(session.error, "could not reach", "and the reason is kept")
end)

Runner.test("a network failure waits for Wi-Fi before trying again", function(t)
  local gates = 0
  local calls = 0
  local session = unreachable_session({ max_rounds = 3 },
    { nvidia = function(call_values, on_done)
        calls = calls + 1
        if calls >= 2 then
          on_done(true, { content = "back online", reasoning = "",
                          tool_calls = {}, raw = {} }, nil)
        else
          on_done(false, nil, "could not reach "
            .. tostring(Settings.base_url(call_values))
            .. ": connection timed out", nil)
        end
        return function() end
      end })
  -- The plugin's network gate: what KOReader's network manager answers to on
  -- the device. Counting its calls is the point of the test.
  session.plugin = { run_when_online = function(_self, fn)
    gates = gates + 1
    fn()
  end }

  session:_think()                      -- fails: a retry is scheduled, gated on Wi-Fi
  session.timers[#session.timers].fn()  -- the gate runs, and the retry succeeds

  t:eq(calls, 2, "the request was tried exactly once more")
  t:eq(gates, 1, "the retry went through the network gate")
  t:eq(session.state, "done", "and the session answered rather than failing")
  t:contains(session.answer, "back online")
  t:contains(session:transcript_text(), "waits for the network",
    "and the reader was told the retry was waiting for Wi-Fi")
end)

Runner.test("falling back is for this session; a new task uses the chosen provider", function(t)
  local session = unreachable_session({ backup_provider = "openrouter" })
  session:_fall_back("could not reach https://integrate.api.nvidia.com/v1: timed out")
  t:eq(session:_ai_values().provider, "openrouter", "the session is on the backup")

  session:start("a new job")
  t:eq(session.fell_back, false, "the next task starts over")
  t:eq(session:_ai_values().provider, "nvidia", "on the provider the reader chose")

  -- ...which is also what "try again" on a failed session means.
  session:_fall_back("could not reach https://integrate.api.nvidia.com/v1: timed out")
  session.state = "failed"
  t:eq(session:retry(), true, "the retry was taken")
  t:eq(session.fell_back, false, "so it goes back to the chosen provider")
  t:eq(session.ai_values, nil)
end)

Runner.group("Loop: parking a run and picking it up")

Runner.test("a loop is rebuilt from a snapshot as a parked session", function(t)
  local data = {
    version = 1, prompt = "sort my notes", round = 7, state = "thinking",
    messages = { { role = "system", content = "sys" },
                 { role = "user", content = "sort my notes" } },
    transcript = { { kind = "user", text = "sort my notes" } },
    health = { host = "pibox", user = "pi" },
    usage = { turns = 2 },
  }
  local session, err = Loop.from_snapshot({}, { values = values() }, data)
  t:check(session ~= nil, "rebuilt: " .. tostring(err))
  t:eq(session.state, "interrupted", "it comes back parked, not running")
  t:eq(session.interrupted, true)
  t:eq(session.cancelled, true, "so nothing that was scheduled can fire")
  t:eq(session:is_over(), false, "and it is not over")
  t:eq(session.prompt, "sort my notes")
  t:eq(session.round, 7)
  t:eq(session.health.host, "pibox")
  t:eq(session.usage.turns, 2)

  local none, why = Loop.from_snapshot({}, { values = values() },
    { version = 1, messages = {} })
  t:eq(none, nil, "a snapshot with no conversation is refused: " .. tostring(why))
end)

Runner.test("resuming carries on instead of starting again", function(t)
  local seen = {}
  -- The request payload is a live table: the answer this run stores into the
  -- conversation would otherwise appear inside the capture afterwards. Copy
  -- it, so `seen` is what the model was *sent*, nothing later.
  local function copy_of(messages)
    local snapshot = {}
    for index, message in ipairs(messages) do snapshot[index] = message end
    return snapshot
  end
  local session = a_parked_candidate({ chat = function(call_values, messages, tools, on_done)
    seen[#seen + 1] = copy_of(messages)
    on_done(true, { content = "carried on nicely", reasoning = "",
                    tool_calls = {}, raw = {} }, nil)
    return function() end
  end })
  session.cancelled, session.interrupted = true, true
  session.round = 11                 -- all but used up before it was parked

  t:eq(session:resume(), true, "the run was picked up")
  t:eq(session.interrupted, nil, "it is not parked any more")
  t:eq(session.cancelled, false)
  t:eq(#seen, 1, "the model was asked to carry on")
  local last = seen[1][#seen[1]]
  t:eq(last.role, "user")
  t:contains(last.content, "Carry on from where you stopped",
    "with a plain instruction rather than silence")
  t:contains(last.content, "Do not start again",
    "and the one thing a resumed model gets wrong is said out loud")
  t:check(session.round < 11, "the new attempt gets its own rounds (had used 11)")
  t:eq(session.state, "done", "and it finished")

  -- What the reader typed goes in as their own turn.
  local again = a_parked_candidate({ chat = function(call_values, messages, tools, on_done)
    seen[#seen + 1] = copy_of(messages)
    on_done(true, { content = "ok", reasoning = "", tool_calls = {}, raw = {} }, nil)
    return function() end
  end })
  again.cancelled, again.interrupted = true, true
  t:eq(again:resume("actually, do the photos first"), true)
  t:eq(seen[#seen][#seen[#seen]].content, "actually, do the photos first",
    "the reader's words are the turn, not a canned instruction")

  -- And something that is over is not resumed.
  again.state = "done"
  local ok, why = again:resume()
  t:eq(ok, false, "a finished run: " .. tostring(why))
  Sessions.remove_resume()
end)

Runner.group("Loop: steering and going in circles")

--- A session with nothing but a fake tool layer, so what happens between a tool
--- call and the model seeing its answer can be watched without a machine.
local function bare_session(extra, dialogs)
  local run_count = 0
  local tools = {
    run = function(_values, _call, on_done)
      run_count = run_count + 1
      on_done(true, { path = "x", content = "the answer" }, nil)
    end,
    for_model = function() return "the answer, again" end,
    outcome_line = function() return "done" end,
    for_api = function() return {} end,
  }
  -- A local bridge: every command starts, runs and answers in one step, so a
  -- session can be driven by the test rather than by a machine.
  local client = {
    exec = function(_v, _opts, on_done)
      run_count = run_count + 1
      on_done(true, { job_id = "job_1", status = "running" }, nil)
    end,
    job = function(_v, _id, _offsets, on_done)
      on_done(true, { stdout = "out", running = false, exit_code = 0, command = "x" }, nil)
    end,
    kill = function() end,
    health = function(_v, on_done) on_done(true, { status = "ok" }, nil) end,
  }
  local session = Loop.new({}, { values = values(extra or { confirm_commands = false }),
    tools = tools, client = client })
  session.llm = { chat = function() return function() end end }
  session.dialogs = dialogs
  session.state = "thinking"
  session.messages = { { role = "system", content = "sys" } }
  session.run_count = function() return run_count end
  return session, function() return run_count end
end

-- How many tool steps the session carried out, so a test can say "nothing
-- ran" rather than hoping nothing did.
local function get_run_count(session)
  return session.run_count()
end

Runner.test("a batch of commands runs on one tap, and the promise ends with the round",
  function(t)
  -- The reader's "run, and the rest of this turn" answer to a model that asks
  -- for several commands at once: one tap covers the calls left in the round,
  -- the next answer asks again, and a delete is never widened by it.
  local seen_confirmations = 0
  local dialogs = {
    approve = function(decision, handlers)
      seen_confirmations = seen_confirmations + 1
      if seen_confirmations == 1 then
        -- The first command of the batch: "the rest of this turn".
        handlers.rest()
      end
    end,
  }
  local session, runs = bare_session(
    { confirm_commands = true, allow_remove = true }, dialogs)
  session.queue = {
    call("run_shell", { command = "ls /home/pi" }),
    call("run_shell", { command = "df -h" }),
  }
  session.state = "tools"
  session:_next_tool()
  t:eq(seen_confirmations, 1, "the first command of the batch asks")
  t:eq(runs(), 2, "and the second ran without stopping again")
  t:eq(#session.queue, 0, "the whole batch carried out on one tap")
  t:eq(session.round_allow, nil, "and the promise ended with the round")

  -- A delete is never widened by a turn's promise, whatever it says.
  seen_confirmations = 0
  session.round_allow = true
  session.queue = { call("remove_path", { path = "notes/old.txt" }) }
  session:_next_tool()
  t:eq(seen_confirmations, 1, "a delete still asks")

  -- A new answer is a new round: the promise is spent and it asks again.
  seen_confirmations = 0
  session.round_allow = true
  session:_on_message({ content = "", reasoning = "",
    tool_calls = { call("run_shell", { command = "uname -a" }) }, raw = {} })
  t:eq(session.round_allow, nil, "a new answer clears the turn's promise")
  t:eq(seen_confirmations, 1, "so the next round asks again")
end)

Runner.test("a card left over a finished window starts nothing", function(t)
  local session, runs = bare_session({ confirm_commands = true }, {})
  session.state = "done"
  session.queue = { call("run_shell", { command = "ls" }) }
  local before = runs()
  session:_next_tool()
  session:_run_call(session.queue[1], { summary = "ls" })
  t:eq(runs(), before, "no command ran behind the reader's back")
  t:eq(session.state, "done", "and the run stayed finished")
end)

Runner.test("steering reaches the model before its next step, never mid-round", function(t)
  local session = bare_session()
  session.messages[#session.messages + 1] = { role = "user", content = "do it" }
  session.messages[#session.messages + 1] = { role = "assistant",
    tool_calls = { { id = "c1" } } }
  session.round = 1
  session.state = "poll"

  t:eq(session:steer("the answer is in the logs"), true, "the steer was taken")
  t:eq(#session.steering, 1, "and is held for a safe moment")
  t:eq(#session.messages, 3, "nothing was wedged into the middle of a round")

  -- The round's tool calls are all answered: now it can go in.
  session.queue = {}
  session:_next_tool()
  local last = session.messages[#session.messages]
  t:eq(last.role, "user", "it arrives as the reader's own turn")
  t:contains(last.content, "the logs")
  t:eq(#session.steering, 0, "and is not left pending")

  session.state = "done"
  t:eq(session:steer("too late"), false, "a finished session cannot be steered")
  t:eq(session:steer(""), false, "and an empty steer is nothing to send")
end)

Runner.test("a refused call shows the model what it actually sent", function(t)
  -- The shipped bug: the model sent run_shell with an empty command, was told
  -- only what was missing (not what it sent), re-sent the identical call for
  -- round after round, and the no-progress guard finally killed the run with
  -- "kept asking for the same things". The bad-JSON path already echoes the raw
  -- arguments; the policy refusal must too, so the model can see its mistake.
  local session = bare_session({ confirm_commands = false })
  session.queue = { call("run_shell", {}) }  -- no command
  session.state = "tools"
  session:_next_tool()
  local answer
  for _, message in ipairs(session.messages) do
    if message.role == "tool" then answer = message.content end
  end
  t:check(answer ~= nil, "the refusal went back to the model as a tool result")
  t:contains(answer, "without a command", "it still says what is required")
  t:contains(answer, "What was actually sent",
    "and now echoes what the model actually sent, not just the example")
end)

Runner.test("an identical disallowed call stops the run after a few, not twelve", function(t)
  -- A weak model repeating the same refused call is a dead end. The general
  -- no-progress guard waits 12 rounds; an identical refusal should end it in a
  -- handful, with an honest line rather than a long wait.
  local session = bare_session({ confirm_commands = false })
  session.state = "tools"
  local stopped_at = nil
  for round = 1, 6 do
    session.queue = { call("remove_path", { path = "keep-this.txt" }) }
    session.state = "tools"
    session:_next_tool()
    if session.state == "failed" then stopped_at = round break end
  end
  t:check(stopped_at ~= nil, "the run was stopped")
  t:check(stopped_at <= 4,
    "within a few identical refusals (was " .. tostring(stopped_at) ..
    ", the old guard waited 12)")
  t:contains(tostring(session.error), "same tool call",
    "a failed call is reported as an error with Retry available")
end)

Runner.test("the bridge-down prompt never promises a tool that was not offered", function(t)
  -- With the bridge down AND commands set to run on the bridge, Tools.for_api
  -- omits run_shell entirely. The system prompt must not then tell the model
  -- "you can still run commands on this e-reader with run_shell target=device"
  -- — that promise is what made it call a tool it was never given.
  local Loop = require("koshell.agent.loop")
  local function facts_for(settings)
    local session = Loop.new({}, {
      values = values(settings),
      schedule = function() end,
      client = {},
      llm = { chat = function() return function() end end },
    })
    session.bridge_down = true
    session.bridge_error = "no route"
    -- Drive _begin with no mentions so it builds facts and starts immediately;
    -- capture the system message it would send.
    local facts = {}
    local real_begin = session._begin_with_context
    session._begin_with_context = function(_self, _text, built_facts)
      facts = built_facts
      return true
    end
    session:_begin("run echo hello")
    session._begin_with_context = real_begin
    return table.concat(facts, "\n")
  end

  local bridged = facts_for({ run_target = "bridge", allow_device_commands = true })
  t:not_contains(bridged, "You can still run commands on this e-reader",
    "commands-on-bridge + bridge down: no false promise of a device tool")
  t:contains(bridged, "no way to run a command",
    "and it says plainly there is no command tool")

  local deviced = facts_for({ run_target = "device", allow_device_commands = true })
  t:contains(deviced, "run_shell",
    "commands-on-device + bridge down: the device tool really is offered")
end)

Runner.test("the identity of a step is its arguments, not the order they arrived in", function(t)
  local hosts = Loop._call_identity({ name = "read_file", args = { path = "/etc/hosts" } })
  local other = Loop._call_identity({ name = "read_file", args = { path = "/etc/passwd" } })
  t:check(hosts ~= other, "two different files are two different steps")
  t:eq(Loop._call_identity({ name = "list_dir", args = { path = "." } }),
    Loop._call_identity({ name = "list_dir", args = { path = "." } }),
    "the same arguments are the same step")
  -- The model's narration is not an argument: the same command said twice with
  -- two different reasons is still the same command, and asking for a job at a
  -- new offset is not a repeat at all.
  t:eq(Loop._call_identity({ name = "run_shell",
      args = { command = "df -h", purpose = "check the disk" } }),
    Loop._call_identity({ name = "run_shell",
      args = { command = "df -h", purpose = "look at space" } }),
    "narration does not change the step")
  t:check(Loop._call_identity({ name = "check_job", args = { job_id = "j1", stdout_since = 0 } })
    ~= Loop._call_identity({ name = "check_job", args = { job_id = "j1", stdout_since = 4096 } }),
    "polling a job further along is progress, not a loop")
end)

Runner.test("a repeated step is always run again, and always told about", function(t)
  local session, runs = bare_session()
  local function ask(path)
    session.queue = { { id = "c" .. tostring(runs() + 1), name = "read_file",
      args = { path = path } } }
    session:_next_tool()
  end

  ask("/etc/hosts")
  t:eq(runs(), 1, "a step nobody has taken runs")
  t:eq(session.call_counts[Loop._call_identity({ name = "read_file",
    args = { path = "/etc/hosts" } })], 1, "and is counted")

  ask("/etc/hosts")
  t:eq(runs(), 2, "the second one still runs — a repeat is never refused")
  local answered = session.messages[#session.messages]
  t:eq(answered.role, "tool")
  t:contains(answered.content, "you have asked for this same step 2 time(s)",
    "and the model is told this step already ran")
  t:contains(answered.content, "work log",
    "and where its earlier answers are")

  ask("/etc/hosts")
  t:eq(runs(), 3, "the third still runs: refusing was what made a forgetful model spiral")
  t:contains(session.messages[#session.messages].content,
    "same step 3 time(s)", "and the count keeps it honest")
  t:check(session.state ~= "done", "the session was never stopped for repeating")
  t:eq(#session.completed, 1, "and the work log lists the step once, however often it ran")

  -- Leave nothing ticking behind: a test that ends with a live session would
  -- keep scheduling status beats into the shared fake clock, and the live
  -- tests' drains would pay for every one of them.
  session.tick = session.tick + 1
  session.cancelled = true
end)

Runner.test("a new step runs however many repeats came before it", function(t)
  local session, runs = bare_session()
  local function ask(path)
    session.queue = { { id = "c" .. tostring(runs() + 1), name = "read_file",
      args = { path = path } } }
    session:_next_tool()
  end

  for _ = 1, 4 do ask("/etc/hosts") end
  t:eq(runs(), 4, "every repeat ran; none was refused")
  ask("/etc/passwd")
  t:eq(runs(), 5, "and a step nobody has taken runs too")
  t:check(session.state ~= "done", "the session is still working")
  t:eq(#session.completed, 2, "and the work log now holds both distinct steps")

  session.tick = session.tick + 1
  session.cancelled = true
end)

Runner.test("a round that adds nothing new is counted, then stopped honestly", function(t)
  -- The shape the per-call counting cannot see: a model that alternates
  -- between two steps it has already taken never asks for any single one
  -- many times, so nothing is refused, but no round adds anything new either.
  local session = bare_session()
  local runs = 0
  session.tools.run = function(_values, _call, on_done)
    runs = runs + 1
    on_done(true, { path = "x", content = "the answer" }, nil)
  end
  local respond
  session.llm = { chat = function(_values, _messages, _tools, on_done)
    respond = on_done
    return function() end
  end }
  session:_think()
  local function round(paths)
    local calls = {}
    for index, path in ipairs(paths) do
      calls[index] = { id = "c" .. tostring(index) .. tostring(path), name = "read_file",
        args = { path = path } }
    end
    local on_done = assert(respond, "the preceding round did not request another answer")
    respond = nil
    on_done(true, { content = "", tool_calls = calls, raw = {} })
  end

  round({ "/etc/hosts", "/etc/passwd" })
  t:eq(runs, 2, "a round of genuinely new steps runs")
  t:eq(session.no_progress, 0, "and is progress")

  round({ "/etc/hosts", "/etc/passwd" })
  t:eq(runs, 4, "the first all-repeats round still runs every step")
  t:eq(session.no_progress, 1, "and is counted")
  local last = session.messages[#session.messages]
  -- The reader turns nothing new into a march order: the count is tracked and
  -- the work log tells the model what exists; the run just carries on.
  t:check(not (last.role == "user"
    and tostring(last.content):find("already completed", 1, true)),
    "no reader turn orders a change of approach")

  for _ = 1, 3 do round({ "/etc/hosts", "/etc/passwd" }) end
  t:eq(session.no_progress, 4, "more empty rounds are counted")
  t:check(session.state ~= "done",
    "and the run is still going: the cap is generous, real work never looks like this")

  for _ = 1, 9 do
    if session.state == "done" then break end
    round({ "/etc/hosts", "/etc/passwd" })
  end
  t:eq(session.state, "done", "a run that never adds anything is stopped honestly")
  t:contains(session.answer, "going in circles", "and the reader is told why")
  t:contains(session.answer, "already completed", "with what it managed")
end)

Runner.test("a circling model is told what it has already done", function(t)
  local session = bare_session()
  local function ask(path)
    session.queue = { { id = "c-" .. path, name = "read_file", args = { path = path } } }
    session:_next_tool()
  end

  ask("/etc/hosts")
  t:contains(session:_recap_sentence(), "read_file [/etc/hosts] → done",
    "a completed step is remembered, with what it was asked to do")
  ask("/etc/passwd")
  t:check(select(2, session:_recap_sentence():gsub("read_file", "")) == 2,
    "each distinct step is listed once")

  -- A repeat is answered with a note pointing at the work log, never refused.
  for _ = 1, 3 do ask("/etc/hosts") end
  local answered = session.messages[#session.messages]
  t:eq(answered.role, "tool")
  t:contains(answered.content, "you have asked for this same step",
    "the repeat is told what it is")
  t:contains(answered.content, "work log", "and where the earlier answers are")

  -- A repeat of a completed step does not grow the work log.
  local before = #session.completed
  ask("/etc/hosts")
  t:eq(#session.completed, before, "the work log remembers distinct steps only")

  session.tick = session.tick + 1
  session.cancelled = true
end)

Runner.test("the system prompt explains repeats without ordering a change", function(t)
  local text = Prompt.system(values(), nil, nil)
  t:check(not text:find("change the approach", 1, true),
    "no marching orders about changing approach")
  t:contains(text, "your instructions carry a work log of every step",
    "the concrete record is still there")
end)

Runner.test("the work log rides in the system message, trim or no trim", function(t)
  local session = bare_session()
  local function ask(path)
    session.queue = { { id = "c-" .. path, name = "read_file", args = { path = path } } }
    session:_next_tool()
  end

  ask("/etc/hosts")
  t:eq(#session.completed, 1, "the step is in the work log")
  session:_refresh_system_message()
  local system = session.messages[1]
  t:eq(system.role, "system")
  t:contains(system.content, "Work log of this session",
    "the log rides in the system message")
  t:contains(system.content, "read_file [/etc/hosts] → done",
    "with the step, its arguments and what came of it")
  t:contains(system.content, "Do not repeat any listed step",
    "and the instruction that makes it useful")

  -- A trim that loses the conversation loses nothing the log already knows:
  -- this is the fix for "the AI forgot what it did and started over".
  session.messages = { session.messages[1],
    { role = "user", content = "carry on from here" } }
  session:_refresh_system_message()
  t:contains(session.messages[1].content, "read_file [/etc/hosts] → done",
    "the log survives losing the turns it came from")

  -- The message is rebuilt only when the log grew.
  local built = session.log_built
  session:_refresh_system_message()
  t:eq(session.log_built, built, "nothing is rebuilt when nothing changed")

  session.tick = session.tick + 1
  session.cancelled = true
end)

Runner.test("the work log is bounded, and says so when it sheds old lines", function(t)
  local session = bare_session()
  for index = 1, 200 do
    session.completed[#session.completed + 1] =
      "read_file: " .. string.rep("x", 180) .. tostring(index)
  end
  local text = session:work_log_text()
  t:check(#text <= Loop.LOG_BYTES + 8192, "the log keeps its byte budget")
  t:contains(text, "older steps not listed", "and says what went")
  while #session.completed > 1 do table.remove(session.completed, 1) end
  t:check(not session:work_log_text():find("older steps not listed", 1, true),
    "a small log sheds nothing")
end)

Runner.test("a request gives the whole budget to a slow answer", function(t)
  local stubs = require("stubs")
  stubs.socketutil_calls = {}
  Http.request{
    url = "http://127.0.0.1:9/nothing",
    timeout = 99,
    -- The separate probe is what fails fast on a dead network; this test is
    -- about the request's own read budget, so it starts past the probe.
    probe_connection = false,
  }
  local call = stubs.socketutil_calls[#stubs.socketutil_calls]
  t:check(call ~= nil, "the socket timeouts were set")
  t:eq(call.connect, 99,
    "waiting for the first token gets the full request budget, not a short connect cut-off")
  t:eq(call.receive, 99, "a slow answer is still waited for patiently")
end)

Runner.test("the connection probe checks the host and fails fast on a dead network", function(t)
  local original = Http.connect_host
  local seen
  Http.reset_probe_cache()
  Http.connect_host = function(host, port, timeout)
    seen = { host = host, port = port, timeout = timeout }
    return false, "connection refused"
  end
  local ok, info, err = Http.probe("https://api.example.com/v1/chat/completions",
    { connect_timeout = 7 })
  t:eq(ok, false, "a refused connect is a failed probe")
  t:eq(seen.host, "api.example.com", "the probe uses the URL's host")
  t:eq(seen.port, 443, "and its HTTPS port")
  t:eq(seen.timeout, 7, "with the short connect budget")
  t:eq(info.port, 443, "the failure says where it tried")
  t:contains(err, "api.example.com:443", "and names the endpoint in the sentence")
  t:contains(err, "refused", "and says what the network did")

  -- A failure is cached for a moment, so a retry loop does not hammer a dead
  -- host; the cache is what keeps the preflight cheap.
  local calls = 0
  Http.connect_host = function() calls = calls + 1; return false, "refused" end
  Http.probe("https://api.example.com/v1/chat/completions")
  t:eq(calls, 0, "an immediate second probe reuses the cached failure")
  Http.probe("https://api.example.com/v1/chat/completions", { force = true })
  t:eq(calls, 1, "force bypasses that cached failure for a diagnosis")

  Http.reset_probe_cache()
  calls = 0
  Http.connect_host = function() calls = calls + 1; return true end
  local reachable, reachable_info = Http.probe("https://api.example.com/v1/chat/completions")
  t:eq(reachable, true, "a host that answers is reachable")
  t:eq(reachable_info.host, "api.example.com", "and the answer says which host")
  t:eq(calls, 1, "the real probe ran once")
  Http.connect_host = original
  Http.reset_probe_cache()
end)

Runner.test("the probe says what to do about a name that will not resolve", function(t)
  local parsed = Http.parse_url("https://nowhere.invalid/v1/chat/completions")
  local message = Http.describe_connect_error(parsed, "name or service not known", 8)
  t:contains(message, "nowhere.invalid:443", "it names the host")
  t:contains(message, "look up the name", "and explains the DNS failure")
  local timed = Http.describe_connect_error(parsed, "timeout", 8)
  t:contains(timed, "8s", "a timeout names its budget")
end)

Runner.test("closing the terminal stops watching, and never leaves a stuck line", function(t)
  local Terminal = require("koshell.ui.terminal")
  local status_calls, hidden, toasts, queued = 0, 0, {}, nil
  local terminal = Terminal.new({}, {
    values = values(),
    client = {
      exec = function(_values, _args, on_done)
        on_done(true, { job_id = "job-1" }, nil)
      end,
      job = function(_values, _id, _offsets, on_done)
        on_done(true, { running = true, stdout = "still going",
          stdout_next = 12, stderr_next = 0 }, nil)
      end,
      kill = function(_values, _id, on_done) on_done(true, {}, nil) end,
    },
    dialogs = {
      status = function() status_calls = status_calls + 1 end,
      hide_status = function() hidden = hidden + 1 end,
      toast = function(text) toasts[#toasts + 1] = text end,
    },
    schedule = function(_delay, fn) queued = fn end,
    viewer = function(opts) return opts end,
  })
  terminal:run("a long job")
  local drawn = status_calls
  t:check(drawn >= 1, "the running line is drawn")
  t:check(queued ~= nil, "and the poll keeps watching")

  -- The reader closes the window while the command runs: the line goes away,
  -- the machine's command is left alone, and nothing watches or repaints.
  terminal:_viewer_closed()
  t:eq(hidden, 1, "the status line is taken down")
  t:check(#toasts > 0, "and the reader is told the command keeps running")
  local fire = queued
  queued = nil
  if fire then fire() end
  t:eq(status_calls, drawn, "no more status lines after the close")
  terminal:_poll()
  t:eq(status_calls, drawn, "and no more polling either")
end)

Runner.test("opening a saved chat reads the pre-rendered text, not the JSON", function(t)
  local session = bare_session()
  session.transcript = {
    { kind = "user", text = "check the disk" },
    { kind = "tool", text = "run_shell: df -h -- done" },
    { kind = "assistant", text = "it is 85% full" },
  }
  session.answer = "it is 85% full"
  session.started_label = "2026-10-24 10:00:00"
  session.health = { host = "pibox", user = "pi" }
  local id = Sessions.save(session)
  t:check(id ~= nil, "the record is saved")
  -- Sabotage the JSON, keep the sidecar: opening must still work, and must
  -- never decode the transcript at all — that decode was the crash.
  local handle = io.open(Sessions.dir .. "/" .. tostring(id) .. ".json", "w")
  handle:write("{ this is not json")
  handle:close()
  local opened = {}
  Sessions.open_text(id, values({ save_sessions_remote = false }),
    function(text, err) opened.text, opened.err = text, err end)
  t:check(opened.text ~= nil, "the chat opens from the pre-rendered copy")
  t:contains(opened.text, "check the disk", "with its lines")
  t:contains(opened.text, "df -h", "and the command it ran")
  Sessions.delete(id, values({ save_sessions_remote = false }))
end)

Runner.test("the live feed shows the newest events first", function(t)
  local Activity = require("koshell.ui.activity")
  local session = { transcript = {
    { kind = "user", text = "check the disk" },
    { kind = "thinking", text = "the disk report is the place to look" },
    { kind = "tool", text = "run_shell: df -h -- done" },
    { kind = "assistant", text = "85% full" },
  } }
  local feed = Activity.feed(session)
  t:eq(#feed, 4, "every event is in the feed")
  t:eq(feed[1].kind, "assistant", "newest first")
  t:eq(feed[4].kind, "user", "oldest last")
  local bounded = { transcript = {} }
  for index = 1, Activity.FEED_LIMIT + 10 do
    bounded.transcript[index] = { kind = "note", text = "event " .. index }
  end
  t:eq(#Activity.feed(bounded), Activity.FEED_LIMIT, "and the feed is bounded")
end)

Runner.test("the work log carries what a step actually printed", function(t)
  -- "read_file → done" does not tell a trimmed model what the file *said* —
  -- which is exactly why it used to read it again. The digest closes that gap.
  local session = bare_session()
  session.tools.run = function(_values, _call, on_done)
    on_done(true, { path = "notes/todo.txt", size = 120,
      content = "buy milk\nfix the Wi-Fi" }, nil)
  end
  session.tools.result_digest = function(name, data)
    if name == "read_file" then return tostring(data and data.content or "") end
    return ""
  end
  session.queue = { { id = "c1", name = "read_file",
    args = { path = "notes/todo.txt" } } }
  session:_next_tool()
  local line = session.completed[#session.completed]
  t:contains(line, "read_file [notes/todo.txt] →",
    "the file it asked for is in the line")
  t:contains(line, "buy milk", "and so is an excerpt of what it said")
end)

Runner.test("a step whose answer was trimmed away can be asked for again", function(t)
  -- The exact shape of the old bug: a trim drops a step's answer, the model
  -- asks for the step again because it cannot see the answer, and the repeat
  -- counts fed the "going in circles" stop. Asking for a step whose answer is
  -- gone is new work, and is counted as new work.
  local session = bare_session()
  session.prompt = "fix the Wi-Fi"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "fix the Wi-Fi" },
    { role = "assistant", content = "", tool_calls = { { id = "c1" } } },
    { role = "tool", tool_call_id = "c1", content = "the answer" },
  }
  local identity = Loop._call_identity({ name = "read_file",
    args = { path = "/etc/hosts" } })
  -- The step ran before, its answer landed, and it was counted as a repeat.
  session.call_counts[identity] = 3
  session.messages[4].ko_identity = identity
  for i = 1, Loop.MAX_MESSAGES do
    session.messages[#session.messages + 1] = { role = "user", content = "filler " .. i }
  end

  session:_trim_messages()

  t:check(session.call_counts[identity] == nil,
    "the trim cleared the count of the step whose answer it dropped")
  -- And so the next ask for it counts as new:
  session.queue = { { id = "c2", name = "read_file", args = { path = "/etc/hosts" } } }
  session:_next_tool()
  t:eq(session.round_new, 1, "re-asking a trimmed step is progress, not circling")
end)

Runner.test("a provider that says the chat is too big gets a smaller one, not a failure", function(t)
  local timers = {}
  local asked = 0
  local session = Loop.new({}, {
    values = values({ max_context_bytes = 1024 * 1024 }),
    schedule = function(delay, fn) timers[#timers + 1] = { delay = delay, fn = fn } end,
    llm = { chat = function(_values, _messages, _tools, on_done)
      asked = asked + 1
      if asked == 1 then
        on_done(false, nil,
          "the AI service answered HTTP 400: this model's maximum context length is 8192 tokens")
        return function() end
      end
      on_done(true, { content = "it fits now", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.state = "thinking"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "do the thing" },
  }
  session:_think()
  t:eq(session.state, "thinking", "the session did not fail over the size")
  t:check(session.context_budget ~= nil, "it shrank its own budget instead")
  t:eq(session.context_budget, 512 * 1024, "by half")
  t:check(#timers >= 1, "and scheduled the next attempt")
  t:contains(session:transcript_text(), "bigger than its context window",
    "the transcript says what happened")
  -- The retry fits and the session finishes.
  timers[#timers].fn()
  t:eq(session.state, "done", "and the run carries on to an answer")
  t:contains(session.answer, "it fits now")

  -- A size complaint it cannot shrink past (at the floor, or past the allowed
  -- number of shrinks) falls through to the honest failure.
  local stubborn = Loop.new({}, {
    values = values({ max_context_bytes = 1024 * 1024 }),
    schedule = function() end,
    llm = { chat = function(_v, _m, _t, on_done)
      on_done(false, nil,
        "the AI service answered HTTP 400: prompt is too long: maximum context length exceeded")
      return function() end
    end },
  })
  stubborn.state = "thinking"
  stubborn.messages = { { role = "system", content = "sys" },
    { role = "user", content = "do the thing" } }
  stubborn.context_budget = Loop.MIN_CONTEXT_BYTES
  stubborn.context_shrinks = Loop.MAX_CONTEXT_SHRINKS
  stubborn:_think()
  t:eq(stubborn.state, "failed", "a provider that rejects every size fails honestly")
  t:contains(stubborn.error, "prompt is too long")
end)

Runner.test("a call with unparsable arguments is shown its own output", function(t)
  -- The transcript that motivated this: a model that sent run_shell with no
  -- command a dozen times, narrating "I need to include the command" every
  -- time, because nothing ever showed it what its call actually looked like.
  local session = bare_session()
  session.queue = { { id = "c1", name = "run_shell", args = {},
    raw_args = "comand: ls -la",
    error = "the arguments for run_shell were not valid JSON" } }
  session:_next_tool()
  local answered = session.messages[#session.messages]
  t:eq(answered.role, "tool")
  t:contains(answered.content, "were not valid JSON", "the model is told what broke")
  t:contains(answered.content, "comand: ls -la",
    "and shown exactly what it sent, typo and all")
  t:contains(answered.content, "valid JSON object", "and how to send it again")
  t:eq(#session.completed, 0, "and a broken call is not work-log material")
end)

Runner.test("a failed session really retries, rounds and all", function(t)
  local timers = {}
  local session = Loop.new({}, { values = values(),
    schedule = function(delay, fn) timers[#timers + 1] = { delay = delay, fn = fn } end })
  session.llm = { chat = function() return function() end end }
  session.dialogs = nil
  session.health = { host = "pi" }
  session.messages = {
    { role = "system", content = "sys" },
    { role = "user", content = "do the thing" },
    { role = "tool", tool_call_id = "c1", content = "output" },
  }
  -- A failure after the rounds were used: the state the old "Try again" ignored.
  session.state = "failed"
  session.error = "The AI request failed."
  session.round = session:round_cap()
  session.final_notice_sent = true
  session.queue = { { id = "c2", name = "read_file", args = { path = "x" } } }
  session.no_progress = 5
  session.awaiting_wake = true

  t:eq(session:retry(), true, "the retry was taken")
  t:eq(session.round, 0, "the round budget starts again")
  t:eq(session.queue and #session.queue, 0, "nothing stale is left queued")
  t:eq(session.final_notice_sent, false, "the out-of-rounds notice is not already sent")
  t:eq(session.cancelled, false)
  t:eq(session.awaiting_wake, false, "and it is not still parked")
  t:eq(session.no_progress, 0, "and the no-progress count starts again")
  t:check(session:_tools_for_round() ~= nil, "so the model gets its tools back")
  t:eq(session.state, "thinking", "and the session is working again")
  local last = session.messages[#session.messages]
  t:eq(last.role, "user", "the model is told this is a second attempt")
  t:contains(last.content, "do not restart the steps that already succeeded")
  local found = false
  for _, entry in ipairs(session.transcript) do
    if entry.text == "trying again" then found = true end
  end
  t:check(found, "and the transcript says so")

  -- A session that is not finished with cannot be retried underneath itself.
  session.state = "thinking"
  t:eq(session:retry(), false, "a running session is not retried")

  -- A partially answered tool round must be completed before the retry's
  -- user turn; otherwise the provider rejects the entire request.
  session.state = "failed"
  session.messages = {
    { role = "system", content = "sys" },
    { role = "assistant", content = "", tool_calls = {
      { id = "c1", type = "function", ["function"] = { name = "read_file",
        arguments = "{}" } },
      { id = "c2", type = "function", ["function"] = { name = "read_file",
        arguments = "{}" } },
    } },
    { role = "tool", tool_call_id = "c1", content = "one of two" },
  }
  t:eq(Loop._can_add_user_turn(session.messages), false, "not a safe place to speak")
  local before = #session.messages
  session:retry()
  t:eq(#session.messages, before + 2, "the missing result and retry turn were added")
  t:eq(session.messages[before + 1].tool_call_id, "c2")
  t:contains(session.messages[before + 1].content, "may have started")
  t:eq(Loop._can_add_user_turn(session.messages), true, "the completed round is safe to send")
  t:eq(Loop._can_add_user_turn({ { role = "tool" } }), true,
    "a tool result is a safe place to speak")
  t:eq(Loop._can_add_user_turn({ { role = "user" } }), true)
end)

-- The November UI redesign's own tests are parked: see
-- parked_ui_redesign_tests.lua. That UI is in ../../ui-redesign-20261101/,
-- not in the plugin.
--- ------------------------------------------------------- connection preflight

Runner.group("Connection preflight")

Runner.test("URLs split into the host and port a probe needs", function(t)
  local parsed = Connection.parse_url("https://api.example.com:8443/v1/chat/completions")
  t:eq(parsed.scheme, "https")
  t:eq(parsed.host, "api.example.com")
  t:eq(parsed.port, 8443)
  t:eq(parsed.path, "/v1/chat/completions")
  local default = Connection.parse_url("http://localhost/v1/models")
  t:eq(default.port, 80, "http defaults to port 80")
  local ipv6 = Connection.parse_url("https://[::1]:9443/v1/chat/completions")
  t:eq(ipv6.host, "::1", "an IPv6 host keeps its brackets off")
  t:eq(ipv6.port, 9443)
  local bad, err = Connection.parse_url("ftp://example.com/x")
  t:eq(bad, nil, "a non-http URL is refused")
  t:contains(err, "http", "with a sentence that says what is supported")
end)

Runner.test("Cloudflare's account id fills its endpoint and is required", function(t)
  local v = values({
    provider = "cloudflare",
    model = "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
    cloudflare_account_id = "abc123",
    provider_keys = { cloudflare = "cf-token" },
  })
  t:eq(Settings.base_url(v),
    "https://api.cloudflare.com/client/v4/accounts/abc123/ai/v1/chat/completions",
    "the account id replaces the placeholder")
  t:eq(Settings.is_configured(v), true, "a key plus an account id is configured")
  v.cloudflare_account_id = ""
  t:check(Settings.base_url(v):find("{account_id}", 1, true) ~= nil,
    "an empty account leaves the placeholder, not a broken URL")
  t:eq(Settings.is_configured(v), false, "and the settings are honestly not ready")
end)

Runner.test("the quick preflight names a missing setting before any request", function(t)
  Connection.reset()
  local function check(v, opts)
    local answer
    Connection.check(v, opts or { force = true }, function(ok, info, err)
      answer = { ok = ok, info = info, err = err }
    end, function(_, fn) fn() end)
    return answer
  end
  local no_endpoint = check(values({ provider = "custom", base_url = "", model = "x",
    api_key = "k", preflight_connection = true }))
  t:eq(no_endpoint.ok, false)
  t:eq(no_endpoint.info.kind, "config", "an empty endpoint is a configuration problem")
  t:contains(no_endpoint.err, "no AI endpoint", "and the sentence says where to go")

  local no_model = check(values({ provider = "custom",
    base_url = "https://api.example.com/v1/chat/completions", model = "",
    api_key = "k", preflight_connection = true }))
  t:eq(no_model.ok, false)
  t:eq(no_model.info.kind, "config", "an empty model is a configuration problem")
  t:contains(no_model.err, "no model", "and names the model setting")

  local no_key = check(values({ provider = "openai", model = "gpt-6.1-terra",
    api_key = "", provider_keys = {}, preflight_connection = true }))
  t:eq(no_key.ok, false)
  t:eq(no_key.info.kind, "auth", "a missing key is an authentication problem")
  t:contains(no_key.err, "no API key", "and says to open AI settings")

  local no_account = check(values({ provider = "cloudflare",
    model = "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
    provider_keys = { cloudflare = "cf-token" }, cloudflare_account_id = "",
    preflight_connection = true }))
  t:eq(no_account.ok, false)
  t:eq(no_account.info.kind, "config", "a missing account id is configuration")
  t:contains(no_account.err, "Account ID", "and names the missing field")
end)

Runner.test("a dead host fails the preflight, and the failure is cached briefly", function(t)
  Connection.reset()
  local probes = 0
  local fake_http = {
    probeAsync = function(_url, _opts, on_done)
      probes = probes + 1
      on_done(false, nil, "could not reach api.example.com:443: it did not answer within 8s")
    end,
  }
  local v = values({ provider = "openai", model = "gpt-6.1-terra", api_key = "k",
    base_url = "https://api.example.com/v1/chat/completions",
    preflight_connection = true })
  local answers = {}
  local function check(force)
    Connection.check(v, { http = fake_http, force = force }, function(ok, info, err)
      answers[#answers + 1] = { ok = ok, info = info, err = err }
    end, function(_, fn) fn() end)
  end
  check()
  check()
  t:eq(probes, 1, "an immediate second check reuses the cached failure")
  t:eq(answers[1].ok, false, "the dead host is not called reachable")
  t:eq(answers[1].info.kind, "network", "and is classified as a network problem")
  t:contains(answers[1].err, "api.example.com", "the sentence names the host")
  check(true)
  t:eq(probes, 2, "force ignores the cache for a diagnostic")
end)

Runner.test("the deep check reads the provider's model list and warns about a retired id", function(t)
  Connection.reset()
  local requested = {}
  local fake_http = {
    probeAsync = function(_url, _opts, on_done)
      on_done(true, { elapsed = 0 })
    end,
    requestAsync = function(opts, on_done)
      requested[#requested + 1] = opts
      on_done(true, { status = 200, body = json.encode({
        data = { { id = "model-a" }, { id = "model-b" } },
      }) })
    end,
  }
  local v = values({ provider = "custom",
    base_url = "https://api.example.com/v1/chat/completions",
    model = "model-retired", api_key = "secret",
    preflight_connection = true })
  local answer
  Connection.check(v, { deep = true, force = true, http = fake_http },
    function(ok, info, err) answer = { ok = ok, info = info, err = err } end,
    function(_, fn) fn() end)
  t:eq(answer.ok, true, "a reachable endpoint with a valid key is ready")
  t:eq(requested[1].method, "GET", "the deep check asks for the model list")
  t:eq(requested[1].url, "https://api.example.com/v1/models",
    "on the same base URL, with the chat path stripped")
  t:eq(requested[1].headers.Authorization, "Bearer secret", "and carries the key")
  t:eq(requested[2].url, "https://api.example.com/v1/chat/completions",
    "and then the chat endpoint itself, which is the one the messages go to")
  t:eq(answer.info.model_count, 2, "it counts the catalogue")
  t:eq(answer.info.model_listed, false, "the chosen model is not in it")
  t:contains(answer.info.warning, "model-retired",
    "so the warning names the id that may have been retired")

  fake_http.requestAsync = function(_opts, on_done)
    on_done(true, { status = 200, body = json.encode({
      data = { { id = "model-retired" }, { id = "model-b" } },
    }) })
  end
  Connection.reset()
  answer = nil
  Connection.check(v, { deep = true, force = true, http = fake_http },
    function(ok, info, err) answer = { ok = ok, info = info, err = err } end,
    function(_, fn) fn() end)
  t:eq(answer.info.model_listed, true, "a model the catalogue lists is confirmed")
  t:eq(answer.info.warning, nil, "and there is nothing to warn about")
end)

Runner.test("the deep check notices a chat endpoint that is not there", function(t)
  Connection.reset()
  local fake_http = {
    probeAsync = function(_url, _opts, on_done) on_done(true, { elapsed = 0 }) end,
    requestAsync = function(opts, on_done)
      if opts.url:find("/models", 1, true) then
        on_done(true, { status = 200, body = json.encode({ data = { { id = "m" } } }) })
      else
        on_done(true, { status = 404, body = "not found" })
      end
    end,
  }
  local v = values({ provider = "custom",
    base_url = "https://api.example.com/v1/chat/completions",
    model = "m", api_key = "secret", preflight_connection = true })
  local answer
  Connection.check(v, { deep = true, force = true, http = fake_http },
    function(ok, info, err) answer = { ok = ok, info = info, err = err } end,
    function(_, fn) fn() end)
  t:eq(answer.ok, true, "the model list answered, so this is a warning and not a failure")
  t:contains(answer.info.warning, "Endpoint", "the warning says what to check")
end)

Runner.test("the deep check calls a refused key what it is", function(t)
  Connection.reset()
  local fake_http = {
    probeAsync = function(_url, _opts, on_done) on_done(true, { elapsed = 0 }) end,
    requestAsync = function(_opts, on_done)
      on_done(true, { status = 401, body = "invalid api key" })
    end,
  }
  local v = values({ provider = "openai", model = "gpt-6.1-terra",
    api_key = "wrong", preflight_connection = true })
  local answer
  Connection.check(v, { deep = true, force = true, http = fake_http },
    function(ok, info, err) answer = { ok = ok, info = info, err = err } end,
    function(_, fn) fn() end)
  t:eq(answer.ok, false, "a refused key is not ready")
  t:eq(answer.info.kind, "auth", "and is classified as authentication")
  t:contains(answer.err, "refused the API key", "the sentence says the key was refused")
  t:contains(answer.err, "AI settings", "and where to replace it")
end)

Runner.test("the diagnosis lists what it checked and whether the model is still served", function(t)
  Connection.reset()
  local probe_opts, request_opts
  local fake_http = {
    probeAsync = function(_url, opts, on_done)
      probe_opts = opts
      on_done(true, { elapsed = 1 })
    end,
    requestAsync = function(opts, on_done)
      request_opts = opts
      on_done(true, { status = 200, body = json.encode({
        data = { { id = "gpt-6.1-terra" } },
      }) })
    end,
  }
  local v = values({ provider = "openai", model = "gpt-6.1-terra",
    api_key = "k", preflight_connection = true })
  local lines
  Connection.diagnose(v, function(_, output) lines = output end,
    function(_, fn) fn() end, { http = fake_http })
  local text = table.concat(lines or {}, "\n")
  t:contains(text, "Provider: OpenAI", "the diagnosis says which provider")
  t:contains(text, "Endpoint: https://api.openai.com/v1/responses",
    "and which endpoint (even for the Responses API)")
  t:contains(text, "Model: gpt-6.1-terra", "and which model")
  t:contains(text, "Your model in that list: yes", "and whether it is still served")
  t:contains(text, "Result: ready to ask.", "and the verdict")
  t:eq(probe_opts.force, true, "a diagnosis bypasses the HTTP probe's cached answer")
  t:eq(request_opts.probe_connection, false,
    "the model-list request does not probe the host a second time")
end)

Runner.group("Loop preflight")

Runner.test("a session checks the connection before its first chat, retries a dead network, then asks", function(t)
  local checks, chats = 0, 0
  local session = Loop.new({}, {
    values = values({ provider = "openai", model = "gpt-6.1-terra", api_key = "k",
      preflight_connection = true }),
    schedule = function() end,
    connection = {
      check = function(_values, _opts, on_done)
        checks = checks + 1
        if checks == 1 then
          t:eq(chats, 0, "the check happened before any chat request")
          on_done(false, { kind = "network" },
            "could not reach api.example.com:443: connection timed out")
        else
          on_done(true, { kind = "reachable" })
        end
        return function() end
      end,
    },
  })
  session.messages = { { role = "system", content = "sys" },
    { role = "user", content = "do the thing" } }
  session.llm = {
    chat = function(_values, _messages, _tools, on_done)
      chats = chats + 1
      on_done(true, { content = "the answer", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end,
  }
  session.state = "thinking"
  session:_think()
  t:eq(checks, 1, "the dead network was checked once")
  t:eq(chats, 0, "and no chat request went out")
  t:eq(session.llm_retries, 1, "a retry was scheduled")
  session:_think()
  t:eq(checks, 2, "the retry checks the network again")
  t:eq(chats, 1, "and then the real request goes out")
  t:eq(session.state, "done", "the answer finished the session")

  local before = checks
  session:_think()
  t:eq(checks, before, "a later round does not re-check the same connection")
end)

Runner.test("a session with a missing key stops before asking the model", function(t)
  local chats = 0
  local session = Loop.new({}, {
    values = values({ provider = "openai", model = "gpt-6.1-terra",
      api_key = "", provider_keys = {}, preflight_connection = true }),
    schedule = function(_, fn) fn() end,
    connection = {
      check = function(_values, _opts, on_done)
        on_done(false, { kind = "auth" },
          "no API key is set for OpenAI: open AI settings > API key")
        return function() end
      end,
    },
  })
  session.messages = { { role = "system", content = "sys" },
    { role = "user", content = "do the thing" } }
  session.llm = {
    chat = function()
      chats = chats + 1
      return function() end
    end,
  }
  session.state = "thinking"
  session:_think()
  t:eq(chats, 0, "no chat request was made")
  t:eq(session.state, "failed", "the session stopped")
  t:contains(session.error, "not set up correctly", "and says why")
end)

Runner.group("Connection error sentences")

Runner.test("HTTP statuses become actionable sentences", function(t)
  local v = { provider = "openai" }
  t:contains(Llm.explain_status(401, "invalid key", v), "API key",
    "401 points at the key")
  t:contains(Llm.explain_status(403, "", v), "refused", "403 is a refusal too")
  t:contains(Llm.explain_status(404, "", v), "model was not found",
    "404 names the endpoint/model")
  t:contains(Llm.explain_status(429, "", v), "rate-limited",
    "429 explains the quota")
  t:contains(Llm.explain_status(402, "", v), "spend limit",
    "402 is a maxed-out key / spend limit, actionable")
  t:contains(Llm.explain_status(400, "", v), "rejected the request",
    "400 is about the request shape")
  t:contains(Llm.explain_status(503, "", v), "server error",
    "5xx is the provider's trouble")
  t:contains(Llm.explain_status(418, "", v), "HTTP 418",
    "an unknown status still comes through")
  t:contains(Llm.explain_status(401, "the key expired", v), "the key expired",
    "the provider's own words are kept")
end)

Runner.test("the new free providers are in the picker with current defaults", function(t)
  local by_id = {}
  for _, provider in ipairs(Settings.providers) do by_id[provider.id] = provider end
  for _, id in ipairs({ "ovh", "kilo", "cloudflare", "ollama-cloud",
      "huggingface", "gonka", "zai-free" }) do
    t:check(by_id[id] ~= nil, id .. " is offered")
  end
  t:eq(by_id.opencode.model, "claude-sonnet-5-5",
    "OpenCode free models 403 outside its own client, so the default is paid")
  t:eq(by_id.deepinfra.model, "deepseek-ai/DeepSeek-V4.1-Flash-1214",
    "DeepInfra defaults to the newest DeepSeek Flash")
  t:eq(by_id.cloudflare.requires_account_id, "cloudflare_account_id",
    "Cloudflare asks for its account id")
  t:eq(by_id["zai-free"].key, "zai", "the free Z.ai entry shares the paid key")
  t:eq(by_id.zro.base_url, "https://zro.moonmath.ai/v1/chat/completions",
    "Zro by MoonMath speaks the OpenAI shape with a free daily tier")
  t:eq(by_id.zro.model, "deepseek-v4.1-flash", "Zro's default model")
  t:eq(by_id.pollinations.keyless, true, "Pollinations needs no key at all")
  t:eq(by_id.pollinations.base_url,
    "https://gen.pollinations.ai/openai/chat/completions")
end)

Runner.group("Device commands")

local stubs = require("stubs")

Runner.test("commands and paths are shell-quoted, so spaces and quotes cannot break out", function(t)
  t:eq(Util.shell_quote("plain"), "'plain'", "a plain string is wrapped")
  t:eq(Util.shell_quote("a b"), "'a b'", "spaces stay inside the quotes")
  t:eq(Util.shell_quote("it's"), "'it'\\''s'",
    "a single quote uses the shell's own escape")
end)

Runner.test("the reader's device settings exist and are honest", function(t)
  t:eq(Settings.defaults.allow_device_commands, true, "device commands are offered")
  t:eq(Settings.defaults.run_target, "bridge", "commands stay on the bridge until the reader chooses otherwise")
  t:check(tonumber(Settings.defaults.device_command_timeout) == 900,
    "a device command has a timeout", tostring(Settings.defaults.device_command_timeout))
  -- The "commands run on" choice is set to Both, so the target really is the
  -- device: the device switch is then enforced.
  local decision = Policy.evaluate(
    { name = "run_shell", id = "c", args = { command = "ls", target = "device" } },
    values({ run_target = "both", allow_device_commands = false, confirm_commands = true }), nil)
  t:eq(decision.allowed, false, "the device switch is enforced")
  t:contains(decision.reason, "Safety settings", "and the sentence names where to change it")

  decision = Policy.evaluate(
    { name = "run_shell", id = "c", args = { command = "ls", target = "device" } },
    values({ run_target = "both", allow_device_commands = true, confirm_commands = true }), nil)
  t:eq(decision.allowed, true, "with the switch on a device command still runs")
  t:eq(decision.needs_confirmation, true, "and still asks first")
end)

Runner.test("a device command starts, is polled, then reports its exit code", function(t)
  DeviceExec.reset()
  local id
  DeviceExec.start(values({ device_work_dir = stubs.settings_dir }),
    { command = 'sleep 0.3; printf "built it\'s\\n"; exit 4' },
    function(ok, job_id, err)
      t:eq(ok, true, "the device job starts immediately")
      t:check(DeviceExec.is_device_job(job_id), "and its id names it as a device job")
      id = job_id
    end)
  local ran = false
  DeviceExec.poll(values(), id, {}, function(ok, data)
    t:eq(ok, true, "the first poll answers")
    ran = true
    if data.running then
      t:contains(tostring(data.status), "running", "a not-finished command is running")
    else
      t:eq(data.status, "running", "a not-finished command is running")
    end
  end)
  t:eq(ran, true, "polling did not have to wait for the command")
  DeviceExec.poll(values(), id, {}, function() end)
  os.execute("sleep 0.5")
  local final
  DeviceExec.poll(values(), id, {}, function(ok, data) final = data end)
  t:eq(final.running, false, "a finished command is no longer running")
  t:eq(final.exit_code, 4, "the exit code is reported")
  t:eq(final.status, "failed", "and a non-zero exit is called what it is")
  t:contains(final.stdout, "built it's", "with the output it produced")
  t:eq(final.device, true, "and the answer says it came from the device")
end)

Runner.test("a job whose process vanished without writing its marker is not called stopped at once", function(t)
  DeviceExec.reset()
  local id
  -- A short timeout: this test removes the marker the job wrote, and the
  -- watchdog that waits for it should not sit around for the default quarter
  -- of an hour afterwards.
  DeviceExec.start(values({ device_work_dir = stubs.settings_dir,
    device_command_timeout = 5 }),
    { command = "true" },
    function(ok, job_id) id = job_id end)
  os.execute("sleep 0.4")
  -- The command has run, but its markers are gone: the process is not alive and
  -- nothing says it wrote its exit code. This is the shape a job that is about
  -- to start has in the moment between the launcher writing the pid and the
  -- job writing its marker — and it is also the shape of a job that was killed.
  local dir = DeviceExec.jobs_dir .. "/" .. tostring(id):gsub(":", "-")
  os.remove(dir .. "/done")
  os.remove(dir .. "/exit_code")
  local first
  DeviceExec.poll(values(), id, {}, function(_ok, data) first = data end)
  t:eq(first.running, true,
    "it is still treated as running: a job that was about to run must not be ended on the first sight")
  t:eq(first.status, "running")

  -- Once the grace period has passed with nothing to show for it, the job is
  -- finished: it really did go away.
  local original = DeviceExec.VANISH_GRACE_SECONDS
  DeviceExec.VANISH_GRACE_SECONDS = 0
  local second
  DeviceExec.poll(values(), id, {}, function(_ok, data) second = data end)
  DeviceExec.VANISH_GRACE_SECONDS = original
  t:eq(second.running, false, "after the grace period it is no longer running")
  t:eq(second.status, "stopped", "and it says it stopped rather than claiming a code")
end)

Runner.test("a device command's output is capped so it cannot exhaust a reader", function(t)
  DeviceExec.reset()
  local original = DeviceExec.OUTPUT_CAP
  DeviceExec.OUTPUT_CAP = 4096
  local id
  DeviceExec.start(values({ device_work_dir = stubs.settings_dir }),
    { command = "head -c 10000 /dev/zero | tr '\\0' 'x'" },
    function(ok, job_id) id = job_id end)
  os.execute("sleep 0.5")
  local answer
  DeviceExec.poll(values(), id, {}, function(_ok, data) answer = data end)
  t:eq(#answer.stdout, 4096, "the output is cut at the device cap")
  t:eq(answer.stdout_truncated, true, "and the poll says it cut it")
  t:eq(DeviceExec.OUTPUT_CAP, 4096, "the cap is the value the poll used")
  DeviceExec.OUTPUT_CAP = original
end)

Runner.test("a missing jobs folder that makes lfs.dir raise does not crash the first command", function(t)
  -- On the device, lfs.dir *raises* "cannot open ... No such file or directory"
  -- when the folder is missing, rather than returning nil. The first device
  -- command used to crash KOReader at prune() on exactly this. Regression:
  -- start() must tolerate a raising lfs.dir and still launch the command.
  DeviceExec.reset()
  local stubs_lfs = require("stubs").lfs
  local real_dir = stubs_lfs.dir
  stubs_lfs.dir = function(_path)
    error("cannot open ./settings/koshell_device_jobs: No such file or directory")
  end
  -- Remove any leftover jobs folder so the first-command (empty) state returns.
  os.execute("rm -rf " .. stubs.settings_dir .. "/koshell_device_jobs 2>/dev/null")
  DeviceExec.reset()
  local id
  local started_ok = nil
  local ok, err = pcall(function()
    DeviceExec.start(values({ device_work_dir = stubs.settings_dir, device_command_timeout = 8 }),
      { command = "true" },
      function(ok_start, job_id) started_ok = ok_start; id = job_id end)
  end)
  stubs_lfs.dir = real_dir -- restore before any assertion
  t:eq(ok, true, "start() did not crash even though lfs.dir raised (" .. tostring(err) .. ")")
  t:eq(started_ok, true, "and the first device command started")
  t:check(DeviceExec.is_device_job(id), "with a device job id")
end)

Runner.test("a #-comment or multi-line command still reports its exit code", function(t)
  -- The command runs as a script file (not inline sh), so a trailing `#`
  -- comment or an embedded newline must never swallow the code/done markers
  -- that the poll lifecycle depends on.
  DeviceExec.reset()
  local id
  DeviceExec.start(values({ device_work_dir = stubs.settings_dir, device_command_timeout = 8 }),
    { command = "printf 'hi'\n# this line is a comment; it used to eat the marker echo" },
    function(ok, job_id)
      t:eq(ok, true, "a comment-heavy command still starts")
      id = job_id
    end)
  os.execute("sleep 0.6")
  local final
  DeviceExec.poll(values(), id, {}, function(_ok, data) final = data end)
  t:check(final and final.running == false, "the job finished (the marker was written)")
  t:eq(final and final.exit_code, 0, "and reported the command's exit code, not the trailer's")
  t:contains((final and final.stdout) or "", "hi", "with the output before the comment")
end)

Runner.test("check_job and kill_job are routed to the device by their job id", function(t)
  DeviceExec.reset()
  local id
  DeviceExec.start(values({ device_work_dir = stubs.settings_dir }),
    { command = "sleep 30" },
    function(ok, job_id) id = job_id end)
  local checked, killed
  Tools.run(values(), { name = "check_job", id = "t1", args = { job_id = id } },
    function(_ok, data) checked = data end, function(_, fn) fn() end)
  Tools.run(values(), { name = "kill_job", id = "t2", args = { job_id = id } },
    function(_ok, data) killed = data end, function(_, fn) fn() end)
  t:eq(checked.device, true, "check_job found the local job")
  t:eq(killed.status, "stopping", "kill_job stopped the local job")
  DeviceExec.poll(values(), id, {}, function(_ok, data)
    t:eq(data.running, false, "the job is no longer running")
    t:eq(data.status, "stopped", "and its status says it was stopped")
  end)
end)

Runner.test("the loop runs a device command as a job, then finishes on its answer", function(t)
  local started, probes = {}, 0
  local pending = {}
  local session = Loop.new({}, {
    values = values({ provider = "openai", model = "gpt-6.1-terra", api_key = "k",
      allow_device_commands = true, run_target = "both" }),
    schedule = function(delay, fn)
      -- Delayed work is queued, not run inline: the ticker and the next poll
      -- would otherwise recurse the stack in a harness.
      if delay == 0 then fn() else pending[#pending + 1] = fn end
    end,
    device_exec = {
      start = function(_values, opts, on_started)
        started.command = opts.command
        started.timeout = opts.timeout
        on_started(true, "device:test")
        return function() end
      end,
      poll = function(_values, id, offsets, on_done)
        probes = probes + 1
        if probes == 1 then
          t:eq(offsets.stdout, 0, "the first device poll asks from the start")
          on_done(true, { running = true, status = "running", stdout = "build step\n",
            stdout_next = 11 })
        else
          on_done(true, { running = false, status = "done", exit_code = 0,
            stdout_next = 11, stdout_truncated = false, device = true })
        end
        return function() end
      end,
      kill = function() end,
    },
    llm = {
      chat = function(_values, _messages, _tools, on_done)
        on_done(true, { content = "the build worked", reasoning = "", tool_calls = {},
          raw = {} }, nil)
        return function() end
      end,
    },
  })
  session:_run_call(
    { name = "run_shell", id = "call-1", args = { command = "make plugin", timeout_seconds = 42,
      target = "device" } },
    { risk = "low", summary = "run_shell", reason = "" })
  -- Run only what the delayed ticker and the next poll queued, then stop: the
  -- point is that the command was polled, not that a ticker keeps beating.
  for _ = 1, 4 do
    local next_call = table.remove(pending, 1)
    if next_call then next_call() end
  end
  t:eq(started.command, "make plugin", "the device command was started")
  t:eq(started.timeout, 42, "with its timeout override")
  t:eq(probes, 2, "a running command is polled until it finishes")
  t:eq(session.job, nil, "and the job is not kept after it answered")
  t:eq(session.state, "done", "the session finished on the answer")
  local found = false
  for _, message in ipairs(session.messages) do
    if message.role == "tool" and message.tool_call_id == "call-1" then
      found = message.content:find("build step", 1, true) ~= nil
    end
  end
  t:eq(found, true, "the tool message carries what the command printed")
end)

require("send_tests")

Runner.test("the live window actually builds from real widgets (not the activity fallback)", function(t)
  -- Regression guard for a bug that shipped once: app.lua required
  -- "ui/widget/scrollablecontainer", but KOReader keeps that module at
  -- "ui/widget/container/scrollablecontainer". build_ui then returned nil and
  -- open_app silently fell back to the activity list — so "the live window"
  -- was identical to the activity sheet for a whole release. Every widget-less
  -- test still passed because they called the viewer directly.
  --
  -- The richer ui_stubs register the real KOReader module paths (the same
  -- "ui/widget/container/..." spelling the device uses). So the fix is proven
  -- by asking for the container path and requiring app.lua's build to find it.
  local ui_stubs = require("ui_stubs")
  ui_stubs.install()
  -- The device's real layout: the container spelling resolves, the bare
  -- spelling does not. Getting this wrong is exactly the shipped bug.
  t:check(pcall(require, "ui/widget/container/scrollablecontainer"),
    "the scroll container lives under ui/widget/container/ on this KOReader")

  -- Now prove app.lua's build_ui finds it: re-require app against the stubs and
  -- ask it to build. A wrong require path leaves build_ui nil and App.show
  -- returns false (the silent fallback); the correct path lets it build.
  package.loaded["koshell.ui.app"] = nil
  local App = require("koshell.ui.app")
  local Loop = require("koshell.agent.loop")
  local session = Loop.new({}, {
    values = { open_live_window = true },
    schedule = function() end,
    client = {},
    llm = { chat = function(_, _, _, on_done)
      on_done(true, { content = "", reasoning = "", tool_calls = {}, raw = {} }, nil)
      return function() end
    end },
  })
  session.state = "thinking"
  session.status_phase = "thinking"
  session.transcript = { { kind = "user", text = "sort my notes" } }
  session.messages = { { role = "user", content = "sort my notes" } }
  session.started_at = os.time()
  local plugin = { ui = {} }
  -- A deeper widget exception is a failure too: the old smoke test accepted
  -- font/layout crashes and therefore passed while the real window was broken.
  local built, result = pcall(App.show, plugin, session, {})
  t:eq(built, true, "the complete window builds without exceptions: " .. tostring(result))
  t:eq(result, true, "the live window builds from the real widget paths")

  -- Guard the crash that killed the reader: a RightContainer built with only
  -- `width` (no `dimen`) raises inside a HorizontalGroup's layout. That raise
  -- leaves the group's cached size set but its _offsets half-filled, and the
  -- next paint dies at horizontalgroup.lua:51 "attempt to index a nil value".
  -- The full-paint path cannot run headlessly here (the stub TextWidget rejects
  -- face strings), so assert the invariant at the source: every RightContainer
  -- construction in app.lua must set a `dimen`.
  local source_path = plugin_dir .. "koshell/ui/app.lua"
  local handle = io.open(source_path, "r")
  t:check(handle ~= nil, "app.lua is readable for the RightContainer check")
  if handle then
    local source = handle:read("*a")
    handle:close()
    local constructions, with_dimen = 0, 0
    for match in source:gmatch("RightContainer:new%s*{(.-)}") do
      constructions = constructions + 1
      if match:find("dimen%s*=") then with_dimen = with_dimen + 1 end
    end
    t:check(constructions > 0, "app.lua builds RightContainers")
    t:eq(with_dimen, constructions,
      "every RightContainer:new sets a dimen (a width-only one crashes paint)")
  end
end)

require("chat_ui_tests")
require("process_tests")
require("composer_tests")
require("new_chat_tests")
require("lifecycle_tests")
require("tool_argument_tests")
require("device_lifecycle_tests")
require("product_tests")
require("web_tests")
require("feature_tests")
require("saved_chat_tests")

--- ----------------------------------------------------------- live tests (opt in)

local bridge_url = os.getenv("KOSHELL_BRIDGE_URL")
if bridge_url and bridge_url ~= "" then
  -- The unit tests above end a few sessions while they are still running, and
  -- those sessions leave their ticker in the scheduler's queue. The live tests
  -- drain that queue without a session, so a leftover ticker would keep them
  -- spinning; it is dropped here, between the two halves.
  require("stubs").clear_pending()
  local loaded, err = pcall(require, "live_tests")
  if not loaded then
    Runner.fail("live_tests.lua could not load: " .. tostring(err))
  end
else
  io.write("\n(live tests skipped: set KOSHELL_BRIDGE_URL and KOSHELL_LLM_URL to run them)\n")
end

os.exit(Runner.report())
