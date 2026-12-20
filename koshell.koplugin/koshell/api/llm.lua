--[[--
The AI side of KOShell: an OpenAI-compatible /chat/completions call with tools,
plus the /responses shape for OpenAI, the ChatGPT plan (OAuth token) and
Perplexity's Agent API (which adds its own server-side web search).

OpenAI, Ollama, LM Studio, DeepSeek, Gemini, Groq, Mistral, xAI, OpenRouter,
Together, LLM7, ClinePass and opencode all speak chat/completions, so one
implementation covers them. Anthropic's own API is a different protocol and is
not implemented here; use OpenRouter, ClinePass or a proxy that speaks OpenAI's
format.

The ChatGPT-plan entry signs in with a device code (api/codex.lua) against
chatgpt.com's Codex backend; OpenAI and Perplexity use API keys on their
Responses endpoints. All three translate responses back into the same
{content, reasoning, tool_calls} the loop already reads.

Two things are deliberately careful:

* Tool calls are normalised into {id, name, args} whichever shape a provider
  uses (a JSON string, an object, or the older single function_call).
* A tool call whose arguments will not parse is reported as a result the model
  can read and fix, rather than being dropped: silently ignoring a call it made
  would look to the model like the tool did nothing.
]]

local Http = require("koshell.api.http")
local Settings = require("koshell.core.settings")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")
local Codex = require("koshell.api.codex")

local Llm = {}

-- How long a snippet of the model's reasoning KOShell will keep or show. A
-- reasoning model can publish a huge chain of thought per turn (tens of
-- kilobytes to megabytes); holding every byte alive — in last_message, in the
-- message table passed through on_done, and when the reader opens "Its own
-- thoughts" — is what OOMs the book reader on a long reasoning-heavy chat, and
-- a multiline giant string is also what crashes KOReader's text widget when it
-- is rendered. The reasoning is a look inside the model's working, not a
-- record: the head, plus a note that the tail was cut, is all the reader needs.
-- 20000 matches MAX_TOOL_BYTES, the other big-content cap; the reader-facing
-- per-thought display is already far shorter (TRANSCRIPT_ENTRY_LIMIT).
Llm.REASONING_CAP = 20000

--- Return reasoning capped to Llm.REASONING_CAP, noting when it was cut. The
--- trim is at extraction so a giant reasoning string never survives long enough
--- to be stored, passed around, or rendered (see the cap comment above).
local function cap_reasoning(reasoning)
  reasoning = tostring(reasoning or "")
  return Util.truncate(reasoning, Llm.REASONING_CAP, "reasoning")
end

--- Pull the model's reasoning out of whichever field a provider used, so the
--- reader can see it when the model publishes one.
function Llm.reasoning_of(message)
  if type(message) ~= "table" then return "" end
  for _, field in ipairs({ "reasoning_content", "reasoning", "thinking", "thinking_content" }) do
    local value = message[field]
    if type(value) == "string" and not Util.is_empty(value) then
      return cap_reasoning(value)
    end
    if type(value) == "table" and type(value.text) == "string" then
      return cap_reasoning(value.text)
    end
  end
  return ""
end

local function decode_arguments(raw, name)
  if raw == nil then return {} end
  -- Some gateways encode the arguments string twice. Unwrap only complete
  -- JSON objects; a shell line or narration is never made executable here.
  for _ = 1, 3 do
    if type(raw) == "table" then
      for key in pairs(raw) do
        if type(key) ~= "string" then
          return nil, "the arguments for " .. tostring(name) .. " must be a JSON object, not an array"
        end
      end
      return raw
    end
    if type(raw) ~= "string" then break end
    raw = Util.trim(raw)
    if raw == "" then return {} end
    local first = raw:sub(1, 1)
    if first ~= "{" and first ~= '"' then break end
    local ok, decoded = pcall(function() return require("json").decode(raw) end)
    if not ok then break end
    raw = decoded
  end
  return nil, "the arguments for " .. tostring(name) .. " were not valid JSON (expected one object)"
end

-- Wire calls and existing saved chats use .arguments; normalized calls use
-- .args. Both must survive the next request with their actual values intact.
local function arguments_of(body, call)
  for _, source in ipairs({ body, call }) do
    for _, key in ipairs({ "arguments", "args", "parameters", "input" }) do
      if source[key] ~= nil then return source[key] end
    end
  end
end

local function unwrap_arguments(args, name)
  for _ = 1, 3 do
    local wrapper
    for _, key in ipairs({ "parameters", "input", "arguments", "args" }) do
      if args[key] ~= nil then wrapper = key; break end
    end
    if not wrapper then return args end
    local nested, err = decode_arguments(args[wrapper], name)
    if not nested then return nil, err end
    local merged = Util.shallow_copy(args)
    merged[wrapper] = nil
    for key, value in pairs(nested) do
      -- Preserve an explicit outer destination, directory or command.
      if merged[key] == nil then merged[key] = value end
    end
    args = merged
  end
  return nil, "the arguments for " .. tostring(name) .. " are nested too deeply"
end

--- Normalise the tool calls in one assistant message into
--- {id, name, args, raw_args, error}.
function Llm.tool_calls_of(message)
  local calls = {}
  if type(message) ~= "table" then return calls end

  local raw_calls = message.tool_calls
  if type(raw_calls) ~= "table" then
    if type(message.function_call) == "table" then
      raw_calls = { { id = "call_1", ["function"] = message.function_call } }
    else
      raw_calls = {}
    end
  end

  for index, call in ipairs(raw_calls) do
    if type(call) == "table" then
      local body = type(call["function"]) == "table" and call["function"] or call
      local name = body.name or call.name
      local raw_args = arguments_of(body, call)
      local args, error_message = decode_arguments(raw_args, name)
      if args then args, error_message = unwrap_arguments(args, name) end
      if call["function"] ~= nil and type(call["function"]) ~= "table" then
        error_message = "the tool function must be an object containing its name and arguments"
      elseif type(name) ~= "string" or Util.is_empty(name) then
        error_message = "the tool call has no valid function name"
      end
      -- Some compatible endpoints use cmd or wrap the actual parameters.
      -- Recover only explicit arguments; never infer a command from narration.
      if name == "run_shell" and type(args) == "table" and args.command == nil then
        local supplied = args.cmd or args.shell_command
        if type(supplied) == "string" then
          args = Util.shallow_copy(args)
          args.command = supplied
          args.cmd, args.shell_command = nil, nil
        end
      end
      calls[#calls + 1] = {
        id = call.call_id or call.id or ("call_" .. index),
        name = name,
        args = args or {},
        raw_args = raw_args,
        error = error_message,
        extra_content = call.extra_content,
        thought_signature = call.thought_signature,
        thinking_blocks = call.thinking_blocks,
        signature = call.signature,
      }
    end
  end
  return calls
end

--- The slim history a new assistant message is recorded with. Only what the
--- provider (and the retry/response builders) need is kept — id, name and
--- parsed args. Reasoning text, raw responses and any other decorations the
--- provider attached are left out, so later turns never re-send or re-encode
--- a growing trail of 20k reasoning dumps. Keep this in sync with what
--- build_body actually forwards.
function Llm.slim_tool_call(call)
  call = (type(call) == "table") and call or {}
  local body = type(call["function"]) == "table" and call["function"] or call
  local raw = arguments_of(body, call)
  local args = decode_arguments(raw, body.name or call.name)
  return {
    id = tostring(call.call_id or call.id or ""),
    name = tostring(body.name or call.name or ""),
    args = args or raw,
    -- Only the whitelisted provider extras ride along (Gemini's
    -- extra_content / thought_signature), never the raw payload.
    extra_content = call.extra_content,
    thought_signature = call.thought_signature,
    thinking_blocks = call.thinking_blocks,
    signature = call.signature,
  }
end

--- Every tool name in a list of calls, for a status line.
function Llm.describe_calls(calls)
  if #calls == 0 then return "" end
  local names = {}
  for _, call in ipairs(calls) do
    names[#names + 1] = tostring(call.name)
  end
  return table.concat(names, ", ")
end

--- Arguments back to the JSON string the wire format calls for. Tables encode
--- normally; anything else passes through untouched.
function Llm.args_string(args)
  if type(args) == "table" then
    if next(args) == nil then return "{}" end
    return Http.encode(args) or "{}"
  end
  if type(args) == "string" then return args end
  return "{}"
end

--- The tool_calls rows the API expects back: the stored slim shape
--- ({id,name,args}) re-encoded into the wire's {id, type, function={name,
--- arguments}} rows. Kept in one place so the loop stores slim history but
--- the wire still gets exactly the OpenAI shape.
function Llm.wire_tool_calls(calls)
  local rows = {}
  for _, call in ipairs(calls or {}) do
    if type(call) == "table" then
      local body = type(call["function"]) == "table" and call["function"] or call
      local row = {
        id = tostring(call.call_id or call.id or body.id or ""),
        type = "function",
        ["function"] = {
          name = tostring(body.name or call.name or ""),
          arguments = Llm.args_string(arguments_of(body, call)),
        },
      }
      -- Whitelisted small extras (Gemini thought_signature — where it lives,
      -- including nested inside extra_content.google) ride along on the stored
      -- slim call and must survive the wire re-encode, or the provider rejects
      -- the replayed functionCall.
      for _, key in ipairs({ "extra_content", "thought_signature", "thinking_blocks", "signature" }) do
        if call[key] ~= nil then row[key] = call[key] end
      end
      rows[#rows + 1] = row
    end
  end
  return rows
end

--- Build the request body. Separate from the call so a test (or a "show the
--- request" screen) can see exactly what would be sent. `messages` is copied
--- into slim {role, content, tool_calls, tool_call_id} rows — never the loop's
--- live table — so nothing a provider attached (reasoning text, raw payloads)
--- rides along and gets re-sent or re-encoded on later turns.
function Llm.build_body(values, messages, tools)
  local slim = {}
  for _, message in ipairs(messages or {}) do
    if type(message) == "table" then
      local row = { role = message.role, content = message.content }
      if message.role == "user" and type(message.images) == "table" and #message.images > 0 then
        row.content = { { type = "text", text = tostring(message.content or "") } }
        for _, img in ipairs(message.images) do
          row.content[#row.content + 1] = { type = "image_url", image_url = { url = img.url, detail = "auto" } }
        end
      end
      if type(message.tool_calls) == "table" then
        row.tool_calls = Llm.wire_tool_calls(message.tool_calls)
      end
      if message.tool_call_id ~= nil then row.tool_call_id = message.tool_call_id end
      -- Message-level provider extras (Google's extra_content can carry the
      -- thought signature here too) survive the re-encode as well.
      if message.extra_content ~= nil then row.extra_content = message.extra_content end
      slim[#slim + 1] = row
    end
  end
  local body = {
    model = Settings.model(values),
    messages = slim,
    temperature = tonumber(values.temperature) or 0.2,
    stream = false,
  }
  -- Reasoning effort only goes out when picked: models that do not reason
  -- reject the field, so "" means "leave it to the provider's default".
  local effort = Settings.reasoning_effort(values)
  if effort then body.reasoning_effort = effort end
  if tools and #tools > 0 then
    body.tools = tools
    body.tool_choice = "auto"
    if values.repair_shell_arguments then
      for _, spec in ipairs(tools) do
        if spec["function"].name == "run_shell" then
          body.tool_choice = { type = "function", ["function"] = { name = "run_shell" } }
          break
        end
      end
    end
    -- Most providers accept an explicit preference. OVH's public endpoint
    -- rejects false; omit it there and validate each returned call locally.
    if values.parallel_tool_calls == true then
      body.parallel_tool_calls = true
    elseif Settings.provider(values).supports_parallel_tool_calls_false ~= false then
      body.parallel_tool_calls = false
    end
  end
  return body
end

--- Responses uses function_call and function_call_output rows. Keep their IDs
--- and order: flattening the chat into narration lost all commands and results.
function Llm.build_responses_body(values, messages, tools)
  local input, instructions = {}, {}
  for _, message in ipairs(messages or {}) do
    if type(message) == "table" then
      local role = tostring(message.role or "")
      local content = type(message.content) == "string" and message.content or ""
      if role == "system" or role == "developer" then
        if content ~= "" then instructions[#instructions + 1] = content end
      elseif role == "tool" then
        input[#input + 1] = {
          type = "function_call_output", call_id = tostring(message.tool_call_id or ""), output = content,
        }
      else
        local images = role == "user" and type(message.images) == "table" and message.images or {}
        if #images > 0 then
          content = { { type = "input_text", text = content } }
          for _, img in ipairs(images) do
            content[#content + 1] = { type = "input_image", image_url = img.url }
          end
          input[#input + 1] = { role = role, content = content }
        elseif content ~= "" then
          input[#input + 1] = { role = role, content = content }
        end
        for _, call in ipairs(Llm.wire_tool_calls(message.tool_calls)) do
          local row = {
            type = "function_call", call_id = call.id,
            name = call["function"].name, arguments = call["function"].arguments,
          }
          -- Some Responses providers (Perplexity among them) refuse a
          -- replayed function_call without the signature they issued.
          if call.thought_signature ~= nil then
            row.thought_signature = call.thought_signature
          end
          input[#input + 1] = row
        end
      end
    end
  end
  local body = {
    model = Settings.model(values),
    input = #input > 0 and input or "",
  }
  -- The Temperature setting applies here too, except on the ChatGPT-plan
  -- backend, whose accepted fields are narrower and unverified for it.
  if not Settings.provider(values).device_login then
    body.temperature = tonumber(values.temperature) or 0.2
  end
  if #instructions > 0 then body.instructions = table.concat(instructions, "\n\n") end
  local effort = Settings.reasoning_effort(values)
  if effort then body.reasoning = { effort = effort } end
  local provider = Settings.provider(values)
  if provider.builtin_web_search and tools ~= nil then
    -- Perplexity's Agent API only grounds an answer when asked: the
    -- built-in web_search tool runs server-side and its results come back
    -- as search_results items (parsed into a Sources list below).
    -- tools == nil is a title request or the final answer-only round:
    -- neither should spend a search. An empty table is a normal agent
    -- round for a no_tools provider, and does get the search.
    body.tools = { { type = "web_search", search_type = "fast", max_results = 10 } }
    -- Direct-model requests default to one step; allow a follow-up search.
    body.max_steps = 3
    local cite = "When you use web search results, cite your sources inline "
      .. "using bracketed markers like [1][2], matching the search result ids."
    body.instructions = body.instructions and (body.instructions .. "\n\n" .. cite) or cite
  end
  if tools and #tools > 0 then
    local converted = {}
    for _, spec in ipairs(tools) do
      local fn = spec and spec["function"]
      if fn and fn.name then
        converted[#converted + 1] = {
          type = "function",
          name = fn.name,
          description = fn.description or "",
          parameters = fn.parameters or { type = "object", properties = {} },
          strict = false,
        }
      end
    end
    if #converted > 0 then
      if body.tools then
        for _, spec in ipairs(converted) do body.tools[#body.tools + 1] = spec end
      else
        body.tools = converted
      end
      -- parallel_tool_calls is not in Perplexity's Agent API schema; only
      -- send it to providers known to accept it.
      if not provider.builtin_web_search then
        body.parallel_tool_calls = values.parallel_tool_calls == true
      end
      body.tool_choice = "auto"
      if values.repair_shell_arguments then
        for _, fn in ipairs(converted) do
          if fn.name == "run_shell" then
            body.tool_choice = { type = "function", name = "run_shell" }
            break
          end
        end
      end
    end
  end
  return body
end

--- ChatGPT's backend always returns SSE. Collect only complete output items
--- and a terminal event; a disconnected stream must never run a partial call.
function Llm.collect_responses_sse(body)
  body = tostring(body or "")
  if body:match("^%s*{") then return body end -- Some proxies still return JSON.
  local completed, terminal, stream_error = {}, nil, nil
  local data_lines = {}
  local malformed = false
  local function consume()
    local payload = table.concat(data_lines, "\n")
    data_lines = {}
    if payload == "" or payload == "[DONE]" then return end
    local ok, event = pcall(function() return require("json").decode(payload) end)
    if not ok or type(event) ~= "table" then malformed = true; return end
    if event.type == "response.output_item.done" and type(event.item) == "table" then
      completed[#completed + 1] = { item = event.item, index = tonumber(event.output_index), sequence = #completed + 1 }
    elseif (event.type == "response.completed" or event.type == "response.incomplete")
        and type(event.response) == "table" then
      terminal = event.response
    elseif event.type == "response.failed" or event.type == "error" then
      local response = type(event.response) == "table" and event.response or {}
      stream_error = type(event.error) == "table" and event.error or type(event.error) == "string" and event.error
        or type(response.error) == "table" and response.error or type(response.error) == "string" and response.error or event
    end
  end
  for raw_line in (body .. "\n\n"):gmatch("([^\n]*)\n") do
    local line = raw_line:gsub("\r$", "")
    if line == "" then
      consume()
    else
      local data = line:match("^data:%s?(.*)$")
      if data then data_lines[#data_lines + 1] = data end
    end
  end
  if malformed then return nil, "the Responses stream contained invalid JSON" end
  if stream_error then
    local detail = type(stream_error) == "table" and stream_error.message or stream_error
    return nil, "the Responses stream failed: " .. Util.one_line(tostring(detail or "unknown error"), 200)
  end
  if not terminal then return nil, "the Responses stream ended without a terminal response event" end
  local output, seen = {}, {}
  local function key(item)
    if item.type == "function_call" and item.call_id then return "call:" .. tostring(item.call_id) end
    if item.id then return tostring(item.type) .. ":" .. tostring(item.id) end
    return tostring(item.type) .. ":" .. tostring(Http.encode(item))
  end
  for _, item in ipairs(type(terminal.output) == "table" and terminal.output or {}) do
    if type(item) == "table" then
      output[#output + 1] = item
      seen[key(item)] = item
    end
  end
  table.sort(completed, function(a, b)
    local ai, bi = a.index or math.huge, b.index or math.huge
    return ai == bi and a.sequence < b.sequence or ai < bi
  end)
  for _, entry in ipairs(completed) do
    local item = entry.item
    local existing = seen[key(item)]
    if existing then
      if item.type == "function_call" and (existing.arguments == nil or existing.arguments == "") then
        existing.arguments = item.arguments
      end
    else
      local position = entry.index and math.max(1, math.min(#output + 1, entry.index + 1)) or #output + 1
      table.insert(output, position, item)
      seen[key(item)] = item
    end
  end
  terminal.output = output
  local encoded = Http.encode(terminal)
  if not encoded then return nil, "the Responses stream could not be decoded" end
  return encoded
end

--- Turn a /responses answer into the {content, reasoning, tool_calls} shape the
--- loop reads. Text comes from output_text or message parts; function calls
--- become tool_calls with their arguments stringified for the normal parser.
--- `raw` is the provider's untouched answer (referenced by tests, kept out of
--- history: the loop slims before recording).
function Llm.responses_message_of(decoded)
  if type(decoded) ~= "table" then
    return { content = "", reasoning = "", tool_calls = {}, raw = decoded }
  end
  local texts, reasonings, raw_calls, sources = {}, {}, {}, {}
  local seen_source = {}
  local output = decoded.output
  if type(output) ~= "table" then output = decoded.response end
  if type(output) == "table" and type(output.output) == "table" then output = output.output end
  if type(output) == "table" then
    for index, item in ipairs(output) do
      if type(item) == "table" then
        local kind = tostring(item.type or "")
        if kind == "message" then
          for _, part in ipairs(type(item.content) == "table" and item.content or {}) do
            if type(part) == "table" and type(part.text) == "string" then
              texts[#texts + 1] = part.text
            end
          end
        elseif kind == "reasoning" then
          local summary = item.summary
          if type(summary) == "table" then
            for _, part in ipairs(summary) do
              if type(part) == "table" and type(part.text) == "string" then
                reasonings[#reasonings + 1] = part.text
              end
            end
          elseif type(item.text) == "string" then
            reasonings[#reasonings + 1] = item.text
          end
        elseif kind == "function_call" or kind == "tool_call" then
          raw_calls[#raw_calls + 1] = item
        elseif kind == "search_results" then
          -- Perplexity's built-in search returns its hits as their own
          -- output item; they become the Sources list under the answer.
          for _, result in ipairs(type(item.results) == "table" and item.results or {}) do
            if type(result) == "table" and type(result.url) == "string"
                and result.url ~= "" and not seen_source[result.url]
                and #sources < 10 then
              seen_source[result.url] = true
              sources[#sources + 1] = result
            end
          end
        end
      end
    end
  end
  if #texts == 0 and type(decoded.output_text) == "string" then texts[1] = decoded.output_text end
  local content = table.concat(texts, "\n\n")
  if #sources > 0 and content ~= "" then
    local lines = { content, "", "Sources:" }
    for index, result in ipairs(sources) do
      local title = Util.one_line(tostring(result.title or result.url), 120)
      lines[#lines + 1] = "[" .. tostring(result.id or index) .. "] "
        .. title .. " — " .. result.url
    end
    content = table.concat(lines, "\n")
  end
  return {
    content = content,
    reasoning = cap_reasoning(table.concat(reasonings, "\n\n")),
    tool_calls = Llm.tool_calls_of({ tool_calls = raw_calls }),
    raw = decoded,
  }
end

--- One turn. `on_done(ok, message, err)` where message has .content, .reasoning,
--- .tool_calls and .raw. Asynchronous: the UI loop is never held.
---
--- The message a tool-running answer is remembered with: slim {role,
--- content, tool_calls}, without the provider's raw payload or reasoning
--- text. Reasoning goes to the transcript (already capped per entry); keeping
--- it in messages too meant every later request re-sent and re-encoded the
--- whole trail — the long-chat memory and token leak.
function Llm.record_message(content, reasoning, calls)
  local slim = {}
  for _, call in ipairs(calls or {}) do
    slim[#slim + 1] = Llm.slim_tool_call(call)
  end
  return { role = "assistant", content = content, tool_calls = slim }
end

--- Turn a provider's HTTP status into a sentence that names the likely cause
--- and the next tap. The provider's own body is kept as the last line: it is
--- often the most specific clue ("model not found", "quota exceeded"), but it
--- is rarely phrased for a reader.
function Llm.explain_status(status, body, values)
  status = tonumber(status) or 0
  local provider = "the provider"
  if type(values) == "table" and values.provider then
    provider = Settings.describe(values)
  end
  local detail = Util.one_line(tostring(body or ""), 300)
  local function sentence(text)
    if detail == "" then return text end
    return text .. "\n\nThe service said: " .. detail
  end
  if status == 401 or status == 403 then
    return sentence("the API key was refused by " .. provider .. " (HTTP "
      .. tostring(status) .. "). Open AI settings > API key and paste a current "
      .. "key for this provider; a key made for another service will not work, "
      .. "and a revoked key has to be replaced.")
  elseif status == 404 then
    return sentence("the endpoint or model was not found (HTTP 404). Open AI "
      .. "settings: choose the provider again so its endpoint is restored, then "
      .. "use Fetch the current list and pick a model the provider still serves. "
      .. "The current model is \"" .. tostring(Settings.model(values or {})) .. "\".")
  elseif status == 402 then
    return sentence("the AI key for " .. provider .. " has hit its spend limit "
      .. "(HTTP 402), so no command ran. Top up the account or paste a new key "
      .. "in AI settings, then try again; until then every request fails the "
      .. "same way.")
  elseif status == 429 then
    return sentence("the provider is rate-limited or out of quota (HTTP 429). "
      .. "Wait a minute, or set a backup provider in AI settings. Free tiers "
      .. "often have a daily cap, so the same request may work tomorrow.")
  elseif status == 400 or status == 422 then
    return sentence("the provider rejected the request (HTTP " .. tostring(status)
      .. "). This usually means the model id is wrong, or the model does not "
      .. "accept an option KOShell sent; Fetch the current list and pick another "
      .. "model.")
  elseif status == 408 then
    return sentence("the provider timed out before answering (HTTP 408). Try "
      .. "again; if it keeps happening, choose a smaller model or a provider "
      .. "closer to you.")
  elseif status >= 500 then
    return sentence("the provider had a server error (HTTP " .. tostring(status)
      .. "). This is usually brief; KOShell retries, and a backup provider helps "
      .. "when it is not.")
  end
  return sentence("the AI service answered HTTP " .. tostring(status) .. ".")
end

function Llm.chat(values, messages, tools, on_done, schedule)
  local url = Settings.base_url(values)
  if Util.is_empty(url) then
    on_done(false, nil, "no AI endpoint is set: open Settings and choose a provider")
    return function() end
  end
  if url:find("{account_id}", 1, true) then
    on_done(false, nil, Settings.describe(values) .. " needs its Account ID as "
      .. "well as its API key: open AI settings > Account ID and paste the one "
      .. "from its dashboard")
    return function() end
  end
  if Util.is_empty(Settings.model(values)) then
    on_done(false, nil, "no model is set: open AI settings and pick one — "
      .. "\"Fetch the current list\" shows the provider's own models")
    return function() end
  end

  local provider = Settings.provider(values)
  if provider.responses_api then
    return Llm.chat_responses(values, messages, tools, on_done, schedule)
  end

  local encoded = Http.encode(Llm.build_body(values, messages, tools))
  if not encoded then
    on_done(false, nil, "the conversation could not be encoded for sending")
    return function() end
  end

  local headers = { ["Accept"] = "application/json" }
  local key = Settings.api_key(values)
  if not Util.is_empty(key) then
    headers["Authorization"] = "Bearer " .. key
  end

  Log.dbg("asking", Settings.describe(values), Settings.model(values),
    "with", tostring(#messages), "messages")

  -- Long-run: reasoning models can think for minutes on a big task; a low
  -- ceiling would cut off exactly the turns that need the room. The ordinary
  -- default is generous too (180s): a provider that takes two minutes to
  -- answer is working, not broken, and a too-short ceiling was one half of
  -- the "error connecting" reports. (The other half — failing fast on a dead
  -- network — is handled by the connect/receive split in http.lua.)
  local timeout = tonumber(values.request_timeout) or 180
  if values.long_run and timeout < 300 then timeout = 300 end

  return Http.json_request({
    url = url,
    method = "POST",
    headers = headers,
    body = encoded,
    timeout = timeout,
    probe_connection = values.preflight_connection ~= false,
  }, function(ok, decoded, err, result)
    if not ok then
      local status = result and tonumber(result.status) or nil
      if status and status >= 400 then
        -- The provider answered and said no: its own words are the useful part.
        on_done(false, nil, Llm.explain_status(status, result.body, values))
      else
        -- No status to explain: the request never got an answer (a dead
        -- network, a refused secure connection) or the answer was not JSON at
        -- all. That sentence is more useful than "HTTP 200", so it is kept.
        on_done(false, nil, err)
      end
      return
    end
    local status = (result and result.status) or 200
    if status < 200 or status >= 300 then
      on_done(false, nil, Llm.explain_status(status, result and result.body, values))
      return
    end
    local choices = decoded.choices
    local message = type(choices) == "table" and choices[1] and choices[1].message
    if type(message) ~= "table" then
      local reported = decoded.error
      if type(reported) == "table" then reported = reported.message end
      on_done(false, nil, "the AI service sent no message"
        .. (reported and (": " .. tostring(reported)) or " (its answer had no choices)"))
      return
    end
    local content = type(message.content) == "string" and message.content or ""
    local calls = Llm.tool_calls_of(message)
    if Util.is_empty(content) and #calls == 0 then
      on_done(false, nil, "the AI service sent an empty answer (no text or tool calls)")
      return
    end
    on_done(true, {
      content = content,
      reasoning = Llm.reasoning_of(message),
      tool_calls = calls,
      raw = message,
    }, nil)
  end, schedule)
end

--- The Responses-API path: the ChatGPT-plan entry (device sign-in tokens against
--- chatgpt.com's Codex backend) or a Responses endpoint with an API key.
function Llm.chat_responses(values, messages, tools, on_done, schedule)
  schedule = schedule or function(delay, fn) require("ui/uimanager"):scheduleIn(delay, fn) end
  local url = Settings.base_url(values)
  local provider = Settings.provider(values)
  local body = Llm.build_responses_body(values, messages, tools)
  if provider.device_login then body.stream, body.store = true, false end
  local encoded = Http.encode(body)
  if not encoded then
    on_done(false, nil, "the conversation could not be encoded for sending")
    return function() end
  end

  Log.dbg("asking", Settings.describe(values), Settings.model(values),
    "with", tostring(#messages), "messages (responses API)")

  local stopped, finished, cancel_current = false, false, nil
  local function done(...)
    if stopped or finished then return end
    finished, cancel_current = true, nil
    on_done(...)
  end
  -- Token lookup, refresh and HTTP each replace the active transport. A
  -- synchronously completed phase cannot overwrite the next phase's handle.
  local active_phase
  local function start_phase(starter)
    if stopped or finished then return end
    local phase = {}
    active_phase, cancel_current = phase, nil
    local cancel = starter()
    if stopped and cancel then pcall(cancel)
    elseif not finished and active_phase == phase then cancel_current = cancel end
  end

  local function send(auth, retried)
    if stopped or finished then return end
    local headers = { ["Accept"] = provider.device_login and "text/event-stream" or "application/json",
                      ["Authorization"] = "Bearer " .. auth.access }
    if provider.device_login then headers.originator = "koshell" end
    if not Util.is_empty(auth.account_id or "") then
      headers["ChatGPT-Account-Id"] = auth.account_id
    end
    local timeout = tonumber(values.request_timeout) or 180
    if values.long_run and timeout < 300 then timeout = 300 end
    start_phase(function() return Http.json_request({
      url = url,
      method = "POST",
      headers = headers,
      body = encoded,
      timeout = timeout,
      probe_connection = values.preflight_connection ~= false,
      response_transform = provider.device_login and Llm.collect_responses_sse or nil,
    }, function(ok, decoded, err, result)
      if stopped or finished then return end
      if not ok then
        local failed_status = result and tonumber(result.status) or nil
        if (failed_status == 401 or failed_status == 403) and provider.device_login and not retried then
          return start_phase(function() return Codex.refresh(function(refreshed, fresh, refresh_err)
            if stopped or finished then return end
            if refreshed then return send(fresh, true) end
            done(false, nil, "the ChatGPT sign-in was refused (HTTP " .. tostring(failed_status)
              .. ") and could not be refreshed: sign in again from AI settings ("
              .. tostring(refresh_err) .. ")")
          end, schedule) end)
        end
        if failed_status and failed_status >= 400 then
          done(false, nil, Llm.explain_status(failed_status, result.body, values))
        else
          done(false, nil, err)
        end
        return
      end
      local status = (result and result.status) or 200
      if (status == 401 or status == 403) and provider.device_login and not retried then
        -- The token died mid-session: refresh once and try again, the same
        -- recovery the Codex CLI does.
        return start_phase(function() return Codex.refresh(function(refreshed, fresh, refresh_err)
          if stopped or finished then return end
          if refreshed then return send(fresh, true) end
          done(false, nil, "the ChatGPT sign-in was refused (HTTP " .. tostring(status)
            .. ") and could not be refreshed: sign in again from AI settings ("
            .. tostring(refresh_err) .. ")")
        end, schedule) end)
      end
      if (status == 401 or status == 403) and provider.device_login then
        done(false, nil, "the ChatGPT sign-in was refused (HTTP " .. tostring(status)
          .. "): sign in again from AI settings")
        return
      end
      if status < 200 or status >= 300 then
        done(false, nil, Llm.explain_status(status, result and result.body, values))
        return
      end
      local message = Llm.responses_message_of(decoded)
      if (decoded.status == "failed" or decoded.status == "incomplete")
          and Util.is_empty(message.content) and #message.tool_calls == 0 then
        local reported = decoded.error
        if type(reported) == "table" then reported = reported.message end
        done(false, nil, "the AI service could not finish its answer"
          .. (reported and (": " .. tostring(reported)) or ""))
        return
      end
      if Util.is_empty(message.content) and #message.tool_calls == 0 then
        done(false, nil, "the AI service sent an empty Responses answer"
          .. " (its output had no text or tool calls)")
        return
      end
      done(true, message, nil)
    end, schedule) end)
  end

  if provider.device_login then
    start_phase(function() return Codex.access(function(ok, auth, err)
      if stopped or finished then return end
      if not ok then return done(false, nil, err) end
      send(auth, false)
    end, schedule) end)
  else
    local key = Settings.api_key(values)
    if Util.is_empty(key) then
      schedule(0, function() done(false, nil, "no API key is set: open AI settings and paste one") end)
    else
      send({ access = key, account_id = "" }, false)
    end
  end
  return function()
    if stopped or finished then return end
    stopped = true
    if cancel_current then pcall(cancel_current); cancel_current = nil end
  end
end

--- Ask the provider for its current model list: GET /models on the same base
--- URL. This is the honest way to offer "the latest models": names change far
--- faster than any shipped list, and this is the provider's own answer.
--- Some providers name the field "id", others "name" (Google's OpenAI-compatible
--- surface uses "name" and prefixes it with "models/"); both are accepted.
--- The ChatGPT plan entry has no public /models on its backend, so its curated
--- shortlist is the answer rather than a request that could only fail.
function Llm.list_models(values, on_done, schedule)
  schedule = schedule or function(delay, fn)
    require("ui/uimanager"):scheduleIn(delay, fn)
  end
  local provider = Settings.provider(values)
  if provider.device_login then
    local names = {}
    for _, entry in ipairs(Settings.models(values)) do
      names[#names + 1] = entry.id
    end
    schedule(0, function() on_done(true, names, nil) end)
    return function() end
  end
  -- The models list lives at the API root, not under the chat or responses
  -- endpoint. OpenAI's base_url ends in /responses, everyone else's in
  -- /chat/completions; strip whichever is there.
  local base = Settings.base_url(values)
    :gsub("/chat/completions$", "")
    :gsub("/responses$", "")
  if base:find("{account_id}", 1, true) then
    schedule(0, function()
      on_done(false, nil, Settings.describe(values) .. " needs its Account ID as "
        .. "well as its API key: open AI settings > Account ID and paste the one "
        .. "from its dashboard")
    end)
    return function() end
  end
  local headers = { ["Accept"] = "application/json" }
  local key = Settings.api_key(values)
  if not Util.is_empty(key) then
    headers["Authorization"] = "Bearer " .. key
  end
  return Http.json_request({
    url = Util.join_url(base, "models"),
    method = "GET",
    headers = headers,
    timeout = math.min(tonumber(values.request_timeout) or 30, 30),
    probe_connection = values.preflight_connection ~= false,
  }, function(ok, decoded, err, result)
    if not ok then
      if result and tonumber(result.status) then
        return on_done(false, nil, Llm.explain_status(result.status, result.body, values))
      end
      return on_done(false, nil, err)
    end
    local status = (result and result.status) or 200
    if status < 200 or status >= 300 then
      return on_done(false, nil, Llm.explain_status(status, result and result.body, values))
    end
    local names = {}
    local seen = {}
    -- The OpenAI shape names the list `data`; the Workers AI catalog shape
    -- calls the same list `result`; Anthropic answers with `models`. And
    -- the entries themselves are usually `{id=..}`, sometimes `{name=..}`,
    -- sometimes plain strings.
    local list = decoded.data or decoded.result or decoded.models or {}
    if type(list) == "table" then
      for _, model in ipairs(list) do
        if #names >= 2000 then break end
        local name = type(model) == "table" and (model.id or model.name) or model
        if type(name) == "string" then
          name = name:gsub("^models/", "")
          if not seen[name] then
            seen[name] = true
            names[#names + 1] = name
          end
        end
      end
    end
    table.sort(names)
    on_done(true, names, nil)
  end, schedule)
end

return Llm
