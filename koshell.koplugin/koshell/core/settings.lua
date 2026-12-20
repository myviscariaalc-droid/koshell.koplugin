--[[--
KOShell settings.

Three layers, lowest first:

  1. the defaults in this file
  2. configuration.lua next to main.lua (optional, hand-written)
  3. the Settings screens inside KOReader (stored in G_reader_settings)

API keys come from apikeys.lua (also optional), so a key can be shared with
koassistant, and a key typed into the Settings screen wins over the file.
]]

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")
local Util = require("koshell.core.util")
local Log = require("koshell.core.logger")

local Settings = {}

Settings.KEY = "koshell"

--- Providers, all of them OpenAI-compatible (that is why one implementation
--- covers them all: chat/completions for most, the Responses shape for the
--- entries flagged responses_api). Every base_url below was checked to exist:
--- an unauthenticated request has to come back as 401/403/405 (the path is
--- real and wants a key) and never as 404 (the path is wrong).
---
--- "models" is a shortlist with labels, not the whole catalogue: model names
--- turn over fast, so AI settings has a "Fetch the current list" button that
--- asks the provider itself (GET /models, the same request this plugin uses for
--- the connection test). The shortlist is for when that is inconvenient, and
--- "Type a model name" is always there.
---
--- Flags:
---   keyless  - no API key needed (a local server, or a free endpoint)
---   local    - runs on your own machine (so the endpoint is http, not https)
---   no_tools - the provider cannot call tools, so KOShell can only chat with
---              it and never run anything. Warned about when selected, and
---              Tools.for_api offers it no tools at all.
---   builtin_web_search - the provider runs its own web search server-side
---              (Perplexity's Agent API); llm.lua asks for it on agent rounds.
---   responses_api - the provider speaks OpenAI's Responses shape instead of
---              chat/completions (OpenAI, the ChatGPT plan, Perplexity).
---   requires_account_id - the provider needs a second credential in its URL
---              (Cloudflare Workers AI). The value names the settings field;
---              {account_id} in base_url is replaced with it.
Settings.providers = {
  -- ------------------------------------------------- subscriptions via API keys
  {
    id = "clinepass", label = "ClinePass (subscription via API key)", key = "clinepass",
    base_url = "https://api.cline.bot/api/v1/chat/completions",
    model = "cline-pass/glm-5.3",
    models = {
      -- Ids from docs.cline.bot (ClinePass page, checked Dec 2026; the
      -- full list is 15 models). Full slug required. No GLM 5.4 or Qwen4
      -- on ClinePass yet.
      { id = "cline-pass/glm-5.3", label = "GLM 5.3 — balanced, the default" },
      { id = "cline-pass/glm-5.3-flash", label = "GLM 5.3 Flash — cheaper" },
      { id = "cline-pass/kimi-k3.1-pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "cline-pass/kimi-k3", label = "Kimi K3" },
      { id = "cline-pass/qwen3.8-max", label = "Qwen 3.8 Max — strongest Qwen here" },
      { id = "cline-pass/qwen3.7-max", label = "Qwen 3.7 Max" },
      { id = "cline-pass/qwen3.7-plus", label = "Qwen 3.7 Plus — cheaper" },
      { id = "cline-pass/deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash — cheaper" },
      { id = "cline-pass/deepseek-v4.1-flash-1017", label = "DeepSeek V4.1 Flash 1017" },
      { id = "cline-pass/deepseek-v4-pro", label = "DeepSeek V4 Pro" },
      { id = "cline-pass/minimax-m3.1-flash", label = "MiniMax M3.1 Flash" },
      { id = "cline-pass/minimax-m3", label = "MiniMax M3" },
      { id = "cline-pass/mimo-v2.6-pro", label = "MiMo V2.6 Pro" },
      { id = "cline-pass/mimo-v2.6-flash", label = "MiMo V2.6 Flash — cheaper" },
      { id = "cline-pass/muse-spark-1.3-contributor", label = "Muse Spark 1.3 Contributor" },
    },
    note = "ClinePass is a $9.99/mo subscription with 2-5x usage on open coding "
      .. "models. Sign up at app.cline.bot, then Settings > API Keys > Create API "
      .. "Key, and paste it here. Fully OpenAI-compatible: tools work.",
  },
  {
    id = "codex", label = "ChatGPT Plus/Pro (sign in with ChatGPT)", key = "codex",
    base_url = "https://chatgpt.com/backend-api/codex/responses",
    model = "gpt-6.2-sol",
    models = {
      -- The ChatGPT-plan backend follows the plan's generations (checked Dec
      -- 2026); "Fetch the current list" asks it for what your plan offers.
      { id = "gpt-6.3-astra", label = "GPT-6.3 Astra — newest flagship" },
      { id = "gpt-6.2-sol", label = "GPT-6.2 Sol — everyday work, the default" },
      { id = "gpt-6.1-terra", label = "GPT-6.1 Terra — fast, visual reasoning" },
      { id = "gpt-6.1-terra-pro", label = "GPT-6.1 Terra Pro — deepest reasoning" },
      { id = "gpt-6-luna", label = "GPT-6 Luna — cheapest, high volume" },
      { id = "gpt-6-astra", label = "GPT-6 Astra — previous flagship" },
      { id = "gpt-5.4", label = "GPT-5.4 — older" },
      { id = "gpt-5.2-codex", label = "GPT-5.2 Codex — older agentic coding" },
    },
    device_login = true,
    responses_api = true,
    note = "Your ChatGPT Plus/Pro subscription, with no API key and no per-token "
      .. "billing: the same device sign-in the official Codex CLI uses. Pick this "
      .. "provider, tap \"Sign in with ChatGPT\", open the link it shows on any "
      .. "device and type the code. Tokens refresh themselves; sign out any time.",
  },

  -- ---------------------------------------------------------------- frontier
  {
    id = "openai", label = "OpenAI", key = "openai",
    base_url = "https://api.openai.com/v1/responses",
    model = "gpt-6.2-sol",
    responses_api = true,
    models = {
      -- The current generation, refreshed against OpenAI's model pages and
      -- OpenRouter's live catalogue (which tracks OpenAI's own ids) in Dec
      -- 2026: each tier moves on its own schedule, so the lineup mixes
      -- GPT-6.3 Astra, GPT-6.2 Sol, GPT-6.1 Terra and GPT-6 Luna.
      { id = "gpt-6.3-astra", label = "GPT-6.3 Astra — newest flagship" },
      { id = "gpt-6.2-sol", label = "GPT-6.2 Sol — balanced, everyday (recommended)" },
      { id = "gpt-6.1-terra", label = "GPT-6.1 Terra — fast, visual reasoning, cheaper" },
      { id = "gpt-6.1-terra-pro", label = "GPT-6.1 Terra Pro — deepest reasoning" },
      { id = "gpt-6.2-astra", label = "GPT-6.2 Astra — previous flagship" },
      { id = "gpt-6.1-sol", label = "GPT-6.1 Sol — previous balanced" },
      { id = "gpt-6.1-sol-pro", label = "GPT-6.1 Sol Pro" },
      { id = "gpt-6-astra", label = "GPT-6 Astra — older flagship" },
      { id = "gpt-6-luna", label = "GPT-6 Luna — cheapest, high volume" },
      { id = "gpt-6-luna-pro", label = "GPT-6 Luna Pro" },
      { id = "gpt-5.4", label = "GPT-5.4 — older, strong reasoning" },
      { id = "gpt-5-mini", label = "GPT-5 mini — older, fast, cheap" },
    },
    note = "The shortlist tracks the current generation; \"Fetch the current "
      .. "list\" above asks OpenAI itself for everything your key can use, "
      .. "including older GPT-6 and GPT-5 models your key can still use.",
  },
  {
    id = "anthropic", label = "Anthropic (Claude) — through OpenRouter", key = "openrouter",
    base_url = "https://openrouter.ai/api/v1/chat/completions",
    model = "anthropic/claude-sonnet-5.5",
    models = {
      { id = "anthropic/claude-fable-5.2", label = "Claude Fable 5.2 — strongest, newest" },
      { id = "anthropic/claude-opus-5.5", label = "Claude Opus 5.5 — long agentic work" },
      { id = "anthropic/claude-sonnet-5.5", label = "Claude Sonnet 5.5 — balanced" },
      { id = "anthropic/claude-haiku-5.5", label = "Claude Haiku 5.5 — fastest" },
      { id = "anthropic/claude-opus-5", label = "Claude Opus 5" },
      { id = "anthropic/claude-sonnet-5", label = "Claude Sonnet 5" },
      { id = "anthropic/claude-opus-4.8", label = "Claude Opus 4.8" },
    },
    note = "Anthropic's own API is a different protocol, so Claude is reached "
      .. "through OpenRouter (one key, same account as openrouter).",
  },
  {
    id = "gemini", label = "Google Gemini", key = "gemini",
    base_url = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
    model = "gemini-helium",
    models = {
      -- The current generation (checked Dec 2026): Helium is the fast tier,
      -- Neon the balanced one, Carbon the deepest reasoning. Argon retired
      -- 15 Dec 2026 and its calls now route to Carbon, so it is not listed.
      { id = "gemini-helium", label = "Gemini Helium — newest, fast, the default" },
      { id = "gemini-4-neon", label = "Gemini 4 Neon — balanced, strong coding" },
      { id = "gemini-4-carbon", label = "Gemini 4 Carbon — deepest reasoning" },
      { id = "gemini-4-hydrogen", label = "Gemini 4 Hydrogen — fast, previous" },
      { id = "gemini-3.8-flash", label = "Gemini 3.8 Flash — Flash tier" },
      { id = "gemini-3.7-flash", label = "Gemini 3.7 Flash" },
      -- Older names that certainly work on this endpoint:
      { id = "gemini-2.5-flash", label = "Gemini 2.5 Flash" },
      { id = "gemini-2.5-pro", label = "Gemini 2.5 Pro" },
      { id = "gemini-2.0-flash", label = "Gemini 2.0 Flash — cheap, long context" },
    },
    note = "Uses Google's OpenAI-compatible endpoint, so no separate protocol.",
  },
  {
    id = "deepseek", label = "DeepSeek", key = "deepseek",
    base_url = "https://api.deepseek.com/v1/chat/completions",
    model = "deepseek-flash",
    models = {
      -- DeepSeek's own API lists exactly these two ids (checked Dec 2026):
      -- deepseek-flash now serves V4.1 Flash 1214, and the old deepseek-chat
      -- / deepseek-reasoner aliases retired in Jul 2026.
      { id = "deepseek-flash", label = "DeepSeek V4.1 Flash — newest, the default" },
      { id = "deepseek-v4-pro", label = "DeepSeek V4 Pro — reasoning tier" },
    },
    note = "Thinking mode is built into both models now; the reasoning "
      .. "effort setting steers it. KOShell keeps published thinking in the "
      .. "transcript as \"-- thinking --\".",
  },
  {
    id = "xai", label = "xAI (Grok)", key = "xai",
    base_url = "https://api.x.ai/v1/chat/completions",
    model = "grok-4.7",
    models = {
      -- Current names from xAI's routes in OpenRouter's live catalogue.
      { id = "grok-4.7", label = "Grok 4.7 — newest, the default" },
      { id = "grok-4.3", label = "Grok 4.3 — balanced, cheaper, 1M context" },
      { id = "grok-4.6", label = "Grok 4.6" },
      { id = "grok-4.5", label = "Grok 4.5" },
      { id = "grok-4", label = "Grok 4" },
      { id = "grok-2-latest", label = "Grok 2 (stable alias, older)" },
    },
  },
  {
    id = "mistral", label = "Mistral", key = "mistral",
    base_url = "https://api.mistral.ai/v1/chat/completions",
    model = "mistral-large-latest",
    models = {
      -- The -latest aliases always point at the current model, which is why
      -- they are the defaults here.
      { id = "mistral-large-latest", label = "Mistral Large (alias — always current)" },
      { id = "mistral-small-latest", label = "Mistral Small (alias) — cheap" },
      { id = "mistral-small-2603", label = "Mistral Small 4 — pinned, balanced" },
      -- mistral-large-4-0 is the version the Large alias points at today
      -- (checked Dec 2026). Codestral/Devstral/Medium aliases are retiring
      -- or retired, so they are no longer listed.
      { id = "mistral-large-4-0", label = "Mistral Large 4 (the current version)" },
      -- Mistral 5 previews (Dec 2026): behaviour may change before GA.
      { id = "mistral-5-flash", label = "Mistral 5 Flash — preview, agentic coding" },
      { id = "mistral-5-nano", label = "Mistral 5 Nano — preview, cheaper" },
    },
  },
  {
    id = "cohere", label = "Cohere", key = "cohere",
    base_url = "https://api.cohere.com/compatibility/v1/chat/completions",
    model = "command-a-plus-05-2026",
    models = {
      -- Direct ids from Cohere's model docs (checked Dec 2026); the plain
      -- "command-a-plus" spelling is OpenRouter's, not Cohere's.
      { id = "command-a-plus-05-2026", label = "Command A+ — newest, the default" },
      { id = "command-a-reasoning-08-2025", label = "Command A Reasoning" },
      { id = "command-a-vision-07-2025", label = "Command A Vision" },
      { id = "north-mini-code-1.0", label = "North Mini Code — for code" },
      { id = "command-a-03-2025", label = "Command A" },
      { id = "command-r-plus-08-2024", label = "Command R+ — older" },
      { id = "command-r-08-2024", label = "Command R — older" },
    },
    note = "Cohere's OpenAI-compatibility endpoint (their own API is a "
      .. "different shape).",
  },

  -- ------------------------------------------------------- open-weight hosts
  {
    id = "groq", label = "Groq (very fast)", key = "groq",
    base_url = "https://api.groq.com/openai/v1/chat/completions",
    model = "openai/gpt-oss-120b",
    models = {
      -- Groq's own model page (checked Dec 2026). The Llama 3.3/3.1 ids
      -- shut down for free/developer tiers in Aug 2026, so they are gone.
      { id = "openai/gpt-oss-120b", label = "GPT-OSS 120B — the default" },
      { id = "openai/gpt-oss-20b", label = "GPT-OSS 20B — cheap" },
      -- Preview tier, listed on the same page:
      { id = "qwen/qwen3.8-27b", label = "Qwen 3.8 27B (preview)" },
      { id = "minimaxai/minimax-m2.7", label = "MiniMax M2.7 (preview, Enterprise only)" },
      { id = "meta-models/muse-spark-open", label = "Muse Spark Open (preview, Enterprise only)" },
    },
    note = "Fastest inference there is, and has a free tier. Groq retires model "
      .. "names fairly often, so Fetch is worth a tap.",
  },
  {
    id = "cerebras", label = "Cerebras (very fast)", key = "cerebras",
    base_url = "https://api.cerebras.ai/v1/chat/completions",
    model = "gpt-oss-120b",
    models = {
      -- Cerebras' model catalog (checked Dec 2026): shared inference
      -- serves exactly these three; Kimi/GLM there are Dedicated-only.
      { id = "gpt-oss-120b", label = "GPT-OSS 120B — the default" },
      { id = "qwen-3.8-27b", label = "Qwen 3.8 27B — vision" },
      { id = "inkling-2-small", label = "Inkling 2 Small (preview)" },
    },
    note = "Wafer-scale speed, and a free tier. Only a couple of models on "
      .. "shared inference; more live behind Dedicated Inference.",
  },
  {
    id = "together", label = "Together AI", key = "together",
    base_url = "https://api.together.xyz/v1/chat/completions",
    model = "zai-org/GLM-5.3-Flash",
    models = {
      -- Ids as Together's serverless catalogue lists them (checked Dec
      -- 2026). GPT-OSS 120B, Qwen 3.8 Flash and Kimi K2.7 Code were
      -- removed from serverless in late 2026, so they are not listed.
      { id = "zai-org/GLM-5.3-Flash", label = "GLM 5.3 Flash — balanced, the default" },
      { id = "zai-org/GLM-5.3", label = "GLM 5.3" },
      { id = "deepseek-ai/DeepSeek-V4.1-Flash-1214", label = "DeepSeek V4.1 Flash 1214 — newest" },
      { id = "moonshotai/Kimi-K3.1-Pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "moonshotai/Kimi-K3", label = "Kimi K3" },
      { id = "MiniMaxAI/MiniMax-M3.1-Flash", label = "MiniMax M3.1 Flash" },
      { id = "Qwen/Qwen3.5-9B", label = "Qwen 3.5 9B — small, cheap" },
      { id = "google/Gemma-4-31B-it-FP8", label = "Gemma 4 31B" },
      { id = "meta-llama/Llama-4-Maverick", label = "Llama 4 Maverick — older" },
    },
    note = "A large open-model catalogue, including very cheap small ones. The "
      .. "featured names turn over fast, so Fetch gives today's.",
  },
  {
    id = "fireworks", label = "Fireworks AI", key = "fireworks",
    base_url = "https://api.fireworks.ai/inference/v1/chat/completions",
    model = "accounts/fireworks/models/glm-5p3-flash",
    models = {
      -- Serverless ids from Fireworks' pricing/catalogue (checked Dec
      -- 2026); the old Llama 3.3 and Kimi K2 ids are no longer served.
      { id = "accounts/fireworks/models/glm-5p3-flash",
        label = "GLM 5.3 Flash — balanced, the default" },
      { id = "accounts/fireworks/models/glm-5p3", label = "GLM 5.3" },
      { id = "accounts/fireworks/models/deepseek-v4p1-flash-1214",
        label = "DeepSeek V4.1 Flash 1214 — newest" },
      { id = "accounts/fireworks/models/kimi-k3p1-pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "accounts/fireworks/models/kimi-k3", label = "Kimi K3" },
      { id = "accounts/fireworks/models/qwen4-max", label = "Qwen4 Max — newest Qwen" },
      { id = "accounts/fireworks/models/minimax-m3p1-flash", label = "MiniMax M3.1 Flash" },
      { id = "accounts/fireworks/models/ember-1", label = "Ember 1" },
      { id = "accounts/fireworks/models/muse-spark-open", label = "Muse Spark Open" },
    },
    note = "Model ids are long paths (accounts/fireworks/models/...). Fetch "
      .. "gives the exact current id strings, so it is worth a tap here.",
  },
  {
    id = "deepinfra", label = "DeepInfra", key = "deepinfra",
    base_url = "https://api.deepinfra.com/v1/openai/chat/completions",
    model = "deepseek-ai/DeepSeek-V4.1-Flash-1214",
    models = {
      -- Ids from DeepInfra's catalogue/pricing (checked Dec 2026).
      { id = "deepseek-ai/DeepSeek-V4.1-Flash-1214",
        label = "DeepSeek V4.1 Flash 1214 — newest, the default" },
      { id = "zai-org/GLM-5.3-Flash", label = "GLM 5.3 Flash — balanced" },
      { id = "zai-org/GLM-5.3", label = "GLM 5.3" },
      { id = "moonshotai/Kimi-K3.1-Pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "Qwen/Qwen4-Max", label = "Qwen4 Max — newest Qwen" },
      { id = "Qwen/Qwen4-35B-A3B", label = "Qwen4 35B A3B — open, cheap" },
      { id = "Qwen/Qwen3.8-27B", label = "Qwen 3.8 27B" },
      { id = "Qwen/Qwen3.8-Flash", label = "Qwen 3.8 Flash — cheap" },
      { id = "openai/gpt-oss-120b", label = "GPT-OSS 120B" },
      { id = "meta-llama/Llama-3.3-70B-Instruct-Turbo", label = "Llama 3.3 70B Turbo" },
      { id = "deepseek-ai/DeepSeek-R1-0528", label = "DeepSeek R1 — reasons" },
    },
    note = "Cheap open-model hosting with a free trial credit. Names turn over "
      .. "frequently, so Fetch is worth a tap before relying on a shortlist id.",
  },
  {
    id = "sambanova", label = "SambaNova", key = "sambanova",
    base_url = "https://api.sambanova.ai/v1/chat/completions",
    model = "MiniMax-M3.1-Flash",
    models = {
      -- SambaNova's whole current catalogue (checked Dec 2026): four
      -- preview models. DeepSeek V3.x and Llama 3.3 were removed in
      -- Nov 2026 and now return 410.
      { id = "MiniMax-M3.1-Flash", label = "MiniMax M3.1 Flash — the default (preview)" },
      { id = "GLM-5.3", label = "GLM 5.3 (preview)" },
      { id = "gpt-oss-120b", label = "GPT-OSS 120B (preview)" },
      { id = "gemma-4-31B-it", label = "Gemma 4 31B (preview)" },
    },
    note = "Fast inference with a free developer tier. Fetch lists what the "
      .. "shared endpoint is serving today.",
  },
  {
    id = "nebius", label = "Nebius Token Factory (AI Studio)", key = "nebius",
    base_url = "https://api.studio.nebius.com/v1/chat/completions",
    model = "zai-org/GLM-5.3-Flash",
    models = {
      -- Token Factory catalogue (checked Dec 2026); the old Llama 3.3
      -- default was removed from serverless in Aug 2026.
      { id = "zai-org/GLM-5.3-Flash", label = "GLM 5.3 Flash — balanced, the default" },
      { id = "zai-org/GLM-5.3", label = "GLM 5.3" },
      { id = "deepseek-ai/DeepSeek-V4.1-Flash-1017", label = "DeepSeek V4.1 Flash 1017" },
      { id = "moonshotai/Kimi-K3.1-Pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "moonshotai/Kimi-K3", label = "Kimi K3" },
      { id = "Qwen/Qwen3.8-27B", label = "Qwen 3.8 27B" },
      { id = "openai/gpt-oss-120b", label = "GPT-OSS 120B" },
    },
    note = "A large open-model catalogue that changes often — Fetch works here.",
  },
  {
    id = "novita", label = "Novita AI", key = "novita",
    base_url = "https://api.novita.ai/v3/openai/chat/completions",
    model = "deepseek/deepseek-v4.1-flash-1214",
    models = {
      -- Novita's live catalogue (checked Dec 2026).
      { id = "deepseek/deepseek-v4.1-flash-1214",
        label = "DeepSeek V4.1 Flash 1214 — newest, the default" },
      { id = "zai-org/glm-5.3-flash", label = "GLM 5.3 Flash — balanced, cheaper" },
      { id = "zai-org/glm-5.4", label = "GLM 5.4 — newest GLM" },
      { id = "zai-org/glm-5.3", label = "GLM 5.3" },
      { id = "moonshotai/kimi-k3.1-pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "moonshotai/kimi-k3", label = "Kimi K3" },
      { id = "qwen/qwen4-max", label = "Qwen4 Max — newest Qwen" },
      { id = "qwen/qwen4-35b-a3b", label = "Qwen4 35B A3B — open, cheap" },
      { id = "qwen/qwen3.8-flash", label = "Qwen 3.8 Flash — cheap" },
      { id = "deepseek/deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash" },
      { id = "minimax/minimax-m3.1-flash", label = "MiniMax M3.1 Flash" },
    },
    note = "Open-model hosting with a free trial credit. Fetch, or type the id "
      .. "Novita lists for the model you want.",
  },

  -- --------------------------------------------------------- one key, many labs
  {
    id = "openrouter", label = "OpenRouter (one key, many models)", key = "openrouter",
    base_url = "https://openrouter.ai/api/v1/chat/completions",
    model = "anthropic/claude-sonnet-5.5",
    models = {
      -- Refreshed against OpenRouter's catalogue in Dec 2026. Argon retired
      -- 15 Dec 2026, so the Gemini entries are Helium/Neon/Carbon now.
      { id = "anthropic/claude-fable-5.2", label = "Claude Fable 5.2 — strongest" },
      { id = "anthropic/claude-opus-5.5", label = "Claude Opus 5.5" },
      { id = "anthropic/claude-sonnet-5.5", label = "Claude Sonnet 5.5 — balanced, the default" },
      { id = "openai/gpt-6.3-astra", label = "GPT-6.3 Astra — newest flagship" },
      { id = "openai/gpt-6.2-sol", label = "GPT-6.2 Sol — balanced" },
      { id = "openai/gpt-6.1-terra", label = "GPT-6.1 Terra — fast, cheaper" },
      { id = "google/gemini-helium", label = "Gemini Helium — newest, fast" },
      { id = "google/gemini-4-neon", label = "Gemini 4 Neon — balanced" },
      { id = "google/gemini-4-carbon", label = "Gemini 4 Carbon — deepest reasoning" },
      { id = "x-ai/grok-4.7", label = "Grok 4.7" },
      { id = "qwen/qwen4-max", label = "Qwen4 Max — newest Qwen" },
      { id = "qwen/qwen3.8-max-prime", label = "Qwen 3.8 Max Prime" },
      { id = "z-ai/glm-5.3-prime", label = "GLM 5.3 Prime" },
      { id = "deepseek/deepseek-v4.1-flash-1214", label = "DeepSeek V4.1 Flash 1214 — newest" },
      { id = "deepseek/deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash" },
      { id = "mistralai/mistral-large-4-0", label = "Mistral Large 4" },
      { id = "moonshotai/kimi-k3.1-pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "moonshotai/kimi-k3", label = "Kimi K3" },
      { id = "minimax/minimax-m4", label = "MiniMax M4 — newest MiniMax" },
      -- The :free routes cost nothing (with a daily request cap). They are
      -- deliberately at the end of the list: quality and availability vary.
      { id = "openrouter/free", label = "OpenRouter Free — automatic free route" },
      { id = "nvidia/nemotron-3.5-lightning:free", label = "Nemotron 3.5 Lightning — free" },
      { id = "nvidia/nemotron-3-ultra-550b-a55b:free", label = "Nemotron 3 Ultra — free" },
      { id = "google/gemma-4-31b-it:free", label = "Gemma 4 31B — free" },
      { id = "cohere/north-mini-code:free", label = "North Mini Code — free" },
      { id = "dots-studio/dots-3-note-preview:free", label = "Dots 3 Note — free preview" },
    },
    note = "OpenRouter's catalogue is public, so Fetch works even without a "
      .. "key. Ids ending in :free cost nothing but are capped at about 50 "
      .. "requests a day; openrouter/free picks an available free route.",
  },
  {
    id = "aihubmix", label = "AIHubMix (one key, many models)", key = "aihubmix",
    base_url = "https://aihubmix.com/v1/chat/completions",
    model = "coding-glm-5.3-free",
    models = {
      -- Paid ids as AIHubMix's own model pages list them (checked Dec
      -- 2026). A gateway's names churn quickly, so Fetch is worth a tap.
      { id = "gpt-6.3-astra", label = "GPT-6.3 Astra — OpenAI's newest flagship" },
      { id = "gpt-6.1-terra", label = "GPT-6.1 Terra — fast, cheaper" },
      { id = "gpt-6-sol", label = "GPT-6 Sol" },
      { id = "gpt-6-luna", label = "GPT-6 Luna — cheapest GPT" },
      { id = "claude-opus-5-5", label = "Claude Opus 5.5 — Anthropic's strongest here" },
      { id = "claude-sonnet-5-5", label = "Claude Sonnet 5.5 — balanced" },
      { id = "claude-haiku-5-5", label = "Claude Haiku 5.5 — fastest" },
      { id = "gemini-3.5-flash", label = "Gemini 3.5 Flash — older" },
      { id = "qwen3.8-max", label = "Qwen 3.8 Max" },
      { id = "kimi-k3.1-pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "kimi-k3", label = "Kimi K3 — 1M-token context" },
      { id = "glm-5.3", label = "GLM 5.3 — agentic coding" },
      { id = "deepseek-v4.1-flash-1017", label = "DeepSeek V4.1 Flash 1017 — cheaper" },
      { id = "deepseek-v4-pro", label = "DeepSeek V4 Pro" },
      { id = "grok-4.7", label = "Grok 4.7" },
      { id = "minimax-m3.1-flash", label = "MiniMax M3.1 Flash" },
      { id = "minimax-m3", label = "MiniMax M3 — older" },
      -- The -free ids cost nothing and need no card on file; each has its own
      -- caps (most are 5 requests/minute, 100 requests/day and 1M tokens/day).
      { id = "coding-glm-5.3-free", label = "GLM 5.3 (coding) — free, the default" },
      { id = "coding-kimi-k3-free", label = "Kimi K3 (coding) — free" },
      { id = "xiaomi-mimo-v2.6-pro-free", label = "MiMo V2.6 Pro — free, agentic" },
      { id = "glm-4.7-flash-free", label = "GLM 4.7 Flash — free, general" },
      { id = "nemotron-3.5-lightning-free", label = "Nemotron 3.5 Lightning — free" },
    },
    note = "An aggregator: one key reaches OpenAI, Anthropic, Google and the "
      .. "open-weight labs (500+ model ids). The -free models cost nothing and "
      .. "need no card (each has its own rate and daily caps), while the paid "
      .. "ids bill per token from a topped-up balance. Sign up at aihubmix.com, "
      .. "create a key at console.aihubmix.com and paste it here. The catalogue "
      .. "is public, so Fetch works even before a key is set. If aihubmix.com "
      .. "is unreachable, the same API answers at https://api.inferera.com — "
      .. "paste that in Endpoint.",
  },
  {
    id = "orcarouter", label = "OrcaRouter (one key, many models)", key = "orcarouter",
    base_url = "https://api.orcarouter.ai/v1/chat/completions",
    -- `auto` is OrcaRouter's headline feature: it routes each request to the
    -- cheapest model your key (or the free tier) covers that meets the
    -- request's needs (tools, vision, JSON), and reports the pick in the
    -- x-orca-resolved-model header.
    model = "auto",
    models = {
      { id = "auto", label = "auto — OrcaRouter picks the cheapest that fits" },
      { id = "tencent/hy4-preview-free", label = "Tencent HY4 Preview — free" },
      { id = "deepseek/deepseek-v4.1-flash-free", label = "DeepSeek V4.1 Flash — free, newest" },
      { id = "deepseek/deepseek-v4-flash-free", label = "DeepSeek V4 Flash — free, fast" },
      { id = "z-ai/glm-5.3-flash-free", label = "GLM 5.3 Flash — free, 1M context" },
      { id = "anthropic/claude-fable-5.1", label = "Anthropic Claude Fable 5.1" },
      { id = "anthropic/claude-fable-5", label = "Anthropic Claude Fable 5" },
      { id = "anthropic/claude-opus-5.5", label = "Anthropic Claude Opus 5.5" },
      { id = "anthropic/claude-opus-5", label = "Anthropic Claude Opus 5" },
      { id = "anthropic/claude-opus-4.8", label = "Anthropic Claude Opus 4.8" },
      { id = "openai/gpt-6.2-sol", label = "OpenAI GPT-6.2 Sol — balanced" },
      { id = "anthropic/claude-sonnet-5.5", label = "Anthropic Claude Sonnet 5.5 — balanced" },
      { id = "anthropic/claude-sonnet-5", label = "Anthropic Claude Sonnet 5" },
      -- OrcaRouter does not carry Haiku 5.5 (checked Dec 2026), so 4.5 is
      -- still its fastest Claude tier; do not rename this id.
      { id = "anthropic/claude-haiku-4.5", label = "Anthropic Claude Haiku 4.5 — fastest here" },
    },
    note = "A model router: one sk-orca-* key reaches Anthropic, OpenAI, Google "
      .. "and the open-weight labs through api.orcarouter.ai. The headline model "
      .. "is \"auto\" — it sends each request to the cheapest capable model your "
      .. "account covers. Ids ending in -free cost nothing (with a daily cap); "
      .. "the long tail is billed per token. Register at orcarouter.ai, copy a "
      .. "key, and Fetch confirms what your account can see.",
  },
  {
    id = "nvidia", label = "NVIDIA NIM (build.nvidia.com)", key = "nvidia",
    base_url = "https://integrate.api.nvidia.com/v1/chat/completions",
    model = "nvidia/nemotron-3.5-super-vl-120b-a12b",
    models = {
      -- These are the ids NVIDIA's own /v1/models returned when this list was
      -- built (NVIDIA's endpoint lists them without a key), so they are not
      -- guesses. Fetch gives the current ones.
      { id = "nvidia/nemotron-3.5-lightning-30b-a3b",
        label = "Nemotron 3.5 Lightning 30B — fast" },
      { id = "nvidia/nemotron-3.5-super-vl-120b-a12b",
        label = "Nemotron 3.5 Super VL 120B — balanced, vision, the default" },
      { id = "nvidia/nemotron-3.5-bolt-e4b", label = "Nemotron 3.5 Bolt E4B — small, fast" },
      { id = "nvidia/nemotron-3-super-120b-a12b", label = "Nemotron 3 Super 120B" },
      { id = "nvidia/nemotron-3-ultra-550b-a55b", label = "Nemotron 3 Ultra 550B — strongest" },
      { id = "nvidia/nemotron-nano-3-30b-a3b", label = "Nemotron Nano 3 30B — small" },
      { id = "nvidia/llama-3.1-nemotron-ultra-253b-v1", label = "Nemotron Ultra 253B (Llama base)" },
      { id = "nvidia/nemotron-4-340b-instruct", label = "Nemotron 4 340B" },
      { id = "moonshotai/kimi-k3.1-pro", label = "Kimi K3.1 Pro (hosted by NVIDIA)" },
      { id = "moonshotai/kimi-k2.6", label = "Kimi K2.6 (hosted by NVIDIA, older)" },
      { id = "deepseek-ai/deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash" },
      { id = "z-ai/glm-5.3-flash", label = "GLM 5.3 Flash" },
      { id = "openai/gpt-oss-20b", label = "GPT-OSS 20B (open weights)" },
    },
    note = "NVIDIA's hosted models. Joining the free Developer Program at "
      .. "build.nvidia.com takes an email and gives around a thousand "
      .. "inference credits; the key starts with \"nvapi-\".",
  },
  {
    id = "perplexity", label = "Perplexity (web-grounded chat — no tools)", key = "perplexity",
    -- The Agent API (checked Dec 2026): Responses-shaped, so it rides the
    -- same path as OpenAI. /v1/responses is Perplexity's accepted alias for
    -- /v1/agent, and using it keeps Fetch working (strip /responses, GET
    -- /v1/models). Sonar Chat Completions ended 2026-09-27; the legacy ids
    -- (sonar, sonar-pro, sonar-reasoning) now answer 400 and are remapped
    -- in Settings.model / Settings.base_url below.
    base_url = "https://api.perplexity.ai/v1/responses",
    model = "perplexity/sonar",
    responses_api = true,
    builtin_web_search = true,
    models = {
      { id = "perplexity/sonar", label = "Sonar — web-grounded, the default" },
      { id = "perplexity/hydra-1-flash", label = "Hydra 1 Flash — cheaper" },
      { id = "openai/gpt-6-luna", label = "GPT-6 Luna (third-party, via Perplexity)" },
    },
    no_tools = true,
    note = "Perplexity's Agent API: answers are grounded in a web search "
      .. "Perplexity runs itself, with sources listed under the answer. "
      .. "It cannot call KOShell's tools, so it can only answer questions. "
      .. "Pay-as-you-go credits; each search is billed per use on top of "
      .. "the model tokens. Fetch shows the full Agent catalogue.",
  },
  {
    id = "moonshot", label = "Moonshot (Kimi)", key = "moonshot",
    base_url = "https://api.moonshot.ai/v1/chat/completions",
    model = "kimi-k3.1-pro",
    models = {
      -- Checked Dec 2026: K3.1 Pro is the current flagship (1M context).
      -- The K2.6/K2.7 ids close to new accounts and retire by end of
      -- Dec 2026, so they are marked as going away.
      { id = "kimi-k3.1-pro", label = "Kimi K3.1 Pro — newest, the flagship" },
      { id = "kimi-k3.1-pro-highspeed", label = "Kimi K3.1 Pro Highspeed — faster, pricier" },
      { id = "kimi-k3", label = "Kimi K3 — previous flagship" },
      { id = "kimi-k2.7-code", label = "Kimi K2.7 Code — retiring Dec 2026" },
      { id = "kimi-k2.6", label = "Kimi K2.6 — retiring Dec 2026" },
    },
    note = "api.moonshot.ai is the international endpoint; the Chinese "
      .. "platform is api.moonshot.cn and the two keys are not interchangeable.",
  },
  {
    id = "qwen", label = "Qwen (DashScope)", key = "qwen",
    base_url = "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions",
    model = "qwen3.8-flash",
    models = {
      -- Ids from Alibaba's Model Studio model page (checked Dec 2026).
      -- There is no qwen4-plus/qwen4-flash yet, so Flash stays on 3.8.
      { id = "qwen4-max", label = "Qwen4 Max — newest, strongest" },
      { id = "qwen4-35b-a3b", label = "Qwen4 35B A3B — open, cheap" },
      { id = "qwen3.8-max", label = "Qwen 3.8 Max — previous flagship" },
      { id = "qwen3.8-flash", label = "Qwen 3.8 Flash — the default, fast" },
      { id = "qwen3.7-plus", label = "Qwen 3.7 Plus" },
      { id = "qwen3.8-omni-flash", label = "Qwen 3.8 Omni Flash — text, image, audio" },
      -- DashScope also hosts third-party models, same page:
      { id = "deepseek-v4-pro-0813", label = "DeepSeek V4 Pro (on DashScope)" },
      { id = "glm-5.2", label = "GLM 5.2 (on DashScope)" },
      { id = "kimi-k3", label = "Kimi K3 (on DashScope)" },
      -- The long-standing aliases, which always point at the current model:
      { id = "qwen-plus", label = "qwen-plus (alias — always current)" },
      { id = "qwen-max", label = "qwen-max (alias)" },
      { id = "qwen-turbo", label = "qwen-turbo (alias) — cheapest" },
    },
    note = "The international endpoint; for mainland China use "
      .. "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions "
      .. "in Endpoint.",
  },
  {
    id = "zai", label = "Z.ai (GLM)", key = "zai",
    base_url = "https://api.z.ai/api/paas/v4/chat/completions",
    model = "glm-5.3-flash",
    models = {
      -- Checked Dec 2026: GLM-5.4 is the flagship (public Model API since
      -- 2 Dec 2026); 5.3 Flash is the balanced value default.
      { id = "glm-5.4", label = "GLM 5.4 — newest flagship" },
      { id = "glm-5.3", label = "GLM 5.3" },
      { id = "glm-5.3-flash", label = "GLM 5.3 Flash — balanced, the default" },
      { id = "glm-5.3-flashx", label = "GLM 5.3 FlashX — fastest" },
      { id = "glm-5.2", label = "GLM 5.2" },
      { id = "glm-4.6", label = "GLM 4.6 — older, still solid" },
    },
    note = "The international endpoint. The Chinese one is open.bigmodel.cn "
      .. "(its own API shape), which is why Z.ai is the entry here.",
  },
  {
    id = "vercel", label = "Vercel AI Gateway", key = "vercel",
    base_url = "https://ai-gateway.vercel.sh/v1/chat/completions",
    model = "anthropic/claude-sonnet-5.5",
    models = {
      -- Gateway ids are vendor/model (checked Dec 2026; note Qwen is
      -- alibaba/* here). Gemini Argon retired in Dec 2026, so Neon is
      -- listed instead. Fetch gives the current list.
      { id = "anthropic/claude-sonnet-5.5", label = "Claude Sonnet 5.5 — balanced, the default" },
      { id = "anthropic/claude-fable-5.2", label = "Claude Fable 5.2 — strongest" },
      { id = "anthropic/claude-opus-5.5", label = "Claude Opus 5.5" },
      { id = "anthropic/claude-haiku-5.5", label = "Claude Haiku 5.5 — fastest" },
      { id = "openai/gpt-6.2-sol", label = "GPT-6.2 Sol — balanced" },
      { id = "google/gemini-4-neon", label = "Gemini 4 Neon — balanced" },
      { id = "alibaba/qwen4-max", label = "Qwen4 Max — newest Qwen" },
      { id = "alibaba/qwen4-35b-a3b", label = "Qwen4 35B A3B — cheap" },
      { id = "deepseek/deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash" },
      { id = "openai/gpt-oss-120b", label = "GPT-OSS 120B — open, cheap" },
    },
    note = "One key for many vendors' models, with ids like vendor/model. Fetch "
      .. "gives the current list.",
  },
  {
    id = "opencode", label = "OpenCode Console (was Zen)", key = "opencode",
    base_url = "https://opencode.ai/zen/v1/chat/completions",
    model = "claude-sonnet-5-5",
    models = {
      -- Checked Dec 2026: Zen became Console, and its free models now
      -- require the OpenCode client itself -- other clients get HTTP 403
      -- even with a key. So the default is a paid id, and the -free ids
      -- below are listed only so Fetch/typing can find them; expect 403.
      { id = "claude-sonnet-5-5", label = "Claude Sonnet 5.5 — balanced, the default (paid)" },
      { id = "gpt-6.3-astra", label = "GPT-6.3 Astra — newest flagship (paid)" },
      { id = "gpt-6.2-sol", label = "GPT-6.2 Sol — balanced (paid)" },
      { id = "claude-fable-5-2", label = "Claude Fable 5.2 — strongest (paid)" },
      { id = "claude-opus-5-5", label = "Claude Opus 5.5 (paid)" },
      { id = "claude-haiku-5-5", label = "Claude Haiku 5.5 — fastest (paid)" },
      { id = "gemini-4-neon", label = "Gemini 4 Neon (paid)" },
      { id = "gemini-4-carbon", label = "Gemini 4 Carbon (paid)" },
      { id = "qwen3.8-max", label = "Qwen 3.8 Max (paid)" },
      { id = "deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash (paid)" },
      { id = "glm-5.3", label = "GLM 5.3 (paid)" },
      { id = "kimi-k3.1-pro", label = "Kimi K3.1 Pro (paid)" },
      { id = "deepseek-v4.1-flash-free", label = "DeepSeek V4.1 Flash — free, OpenCode app only" },
      { id = "big-pickle", label = "Big Pickle — free, OpenCode app only" },
      { id = "mimo-v2.6-flash-free", label = "MiMo V2.6 Flash — free, OpenCode app only" },
      { id = "nemotron-3.5-lightning-free", label = "Nemotron 3.5 Lightning — free, app only" },
      { id = "nemotron-3.5-super-vl-free", label = "Nemotron 3.5 Super VL — free, app only" },
    },
    note = "A coding-oriented gateway (Zen is now Console). Its free models "
      .. "only work inside the OpenCode client and answer 403 to other "
      .. "clients, so KOShell needs a paid id and balance here. Fetch shows "
      .. "today's list.",
  },

  -- ------------------------------------------------------------- free tiers
  {
    id = "llm7", label = "LLM7 (free tier, many models)", key = "llm7",
    base_url = "https://api.llm7.io/v1/chat/completions",
    model = "default",
    models = {
      -- Selectors route to whatever the catalogue serves today (the catalogue
      -- at api.llm7.io/v1/models is public, so Fetch lists everything live):
      { id = "default", label = "Default — first available general model" },
      { id = "fast", label = "Fast — low latency, interactive use" },
      -- Concrete tool-capable ids from the live catalogue: the turbo (free
      -- token) ones first, then paid-tier ones worth knowing about.
      { id = "gpt-oss:20b", label = "GPT-OSS 20B — free tier, tools" },
      { id = "gemma4:31b", label = "Gemma 4 31B — free tier" },
      { id = "gpt-oss:120b", label = "GPT-OSS 120B — catalogue" },
      { id = "nemotron-3-nano:30b", label = "Nemotron 3 Nano 30B — free tier, tools" },
      { id = "deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash — free tier, tools" },
      { id = "glm-5.3", label = "GLM 5.3 — free tier, tools" },
      { id = "deepseek-v4-flash:0731", label = "DeepSeek V4 Flash — free tier, tools" },
      { id = "deepseek-v4-pro", label = "DeepSeek V4 Pro — paid tier, tools" },
      { id = "pro", label = "Pro — higher quality paid selector" },
      { id = "gpt-5.6-sol", label = "GPT-5.6 Sol — paid tier, tools" },
      { id = "kimi-k2.7-code", label = "Kimi K2.7 Code — retiring Dec 2026" },
    },
    note = "A free OpenAI-compatible API: get a free token at dash.llm7.io and "
      .. "paste it here (100k tokens/day, 60 requests/minute). "
      .. "\"Default\" and \"Fast\" route to whatever is serving; a concrete id "
      .. "pins the model. Paid Pro models need a topped-up balance. "
      .. "Fetch lists the live catalogue.",
  },
  {
    id = "freeinference", label = "Free Inference (free, research)", key = "freeinference",
    base_url = "https://freeinference.org/v1/chat/completions",
    model = "qwen3.6-35b",
    models = {
      -- The live catalogue in Oct 2026 served only this chat model (plus an
      -- embedding model), so the old GLM/Qwen 3.5/DeepSeek V4 shortlist was
      -- already retired. Fetch confirms today's list.
      { id = "qwen3.6-35b", label = "Qwen 3.6 35B — the default" },
    },
    note = "A free OpenAI-compatible API from Harvard SEAS' MadSys Lab, for "
      .. "research and education. Sign up at freeinference.org, generate a key "
      .. "from the dashboard, and paste it here. No credit card. Prompts and "
      .. "responses are logged for research. Fetch gives the current model list.",
  },

  {
    id = "ovh", label = "OVHcloud AI Endpoints (free, no key)", key = "ovh", keyless = true,
    base_url = "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1/chat/completions",
    -- The public endpoint rejects false with HTTP 400 (verified on device).
    supports_parallel_tool_calls_false = false,
    model = "gpt-oss-120b",
    models = {
      -- The public anonymous endpoint's catalogue (Oct 2026). No key, no
      -- account: useful as a first provider and as a backup.
      { id = "gpt-oss-120b", label = "GPT-OSS 120B — the default" },
      { id = "gpt-oss-20b", label = "GPT-OSS 20B — faster" },
      { id = "Qwen3.8-27B", label = "Qwen 3.8 27B" },
      { id = "Qwen3.6-27B", label = "Qwen 3.6 27B" },
      { id = "Qwen3.5-9B", label = "Qwen 3.5 9B — small" },
      { id = "Qwen3.5-397B-A17B", label = "Qwen 3.5 397B — strongest" },
      { id = "Meta-Llama-3_3-70B-Instruct", label = "Llama 3.3 70B" },
      { id = "Mistral-Small-3.2-24B-Instruct-2506", label = "Mistral Small 3.2" },
      { id = "Mistral-Nemo-Instruct-2407", label = "Mistral Nemo" },
      { id = "Qwen2.5-VL-72B-Instruct", label = "Qwen 2.5 VL 72B — vision" },
    },
    note = "A genuinely keyless free endpoint: no account and no card. The "
      .. "anonymous tier is rate-limited, so it suits a first task or a backup; "
      .. "an OVHcloud AI Endpoints token raises the limits.",
  },
  {
    id = "kilo", label = "Kilo Code (free models, no key)", key = "kilo", keyless = true,
    base_url = "https://api.kilo.ai/api/gateway/chat/completions",
    model = "kilo-auto/free",
    models = {
      -- Kilo's free gateway routes (checked Dec 2026). kilo-auto/free
      -- picks one that is available, so it survives individual free
      -- models being retired; prompts on it may be logged.
      { id = "kilo-auto/free", label = "Kilo Auto Free — picks an available free model" },
      { id = "nvidia/nemotron-3.5-super-vl:free", label = "Nemotron 3.5 Super VL — free" },
      { id = "nvidia/nemotron-3.5-lightning:free", label = "Nemotron 3.5 Lightning — free" },
      { id = "nvidia/nemotron-3-ultra-550b-a55b:free", label = "Nemotron 3 Ultra — free" },
      { id = "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free",
        label = "Nemotron 3 Nano Omni — free" },
      { id = "recursive/flint-v1.1:free", label = "Flint v1.1 — free" },
      { id = "upstage/solar-mini-4-5-free", label = "Solar Mini 4.5 — free" },
      { id = "openrouter/free", label = "OpenRouter Free route — free" },
    },
    note = "Kilo's gateway serves several free models without a key; "
      .. "kilo-auto/free picks an available one. The free tier is rate-limited "
      .. "and the catalogue changes, so Fetch is worth a tap.",
  },
  {
    id = "cloudflare", label = "Cloudflare Workers AI (free tier)", key = "cloudflare",
    base_url = "https://api.cloudflare.com/client/v4/accounts/{account_id}/ai/v1/chat/completions",
    model = "@cf/qwen/qwen3.8-27b",
    requires_account_id = "cloudflare_account_id",
    models = {
      -- Cloudflare's Workers AI catalogue (checked Dec 2026). Ids always
      -- start @cf/. The frontier ids (GLM 5.3, DeepSeek V4.1 Flash) need
      -- Workers Paid or prepaid credits, so the default stays free-tier.
      { id = "@cf/qwen/qwen3.8-27b", label = "Qwen 3.8 27B — balanced, the default" },
      { id = "@cf/zai-org/glm-5.3", label = "GLM 5.3 — paid tier" },
      { id = "@cf/deepseek-ai/deepseek-v4.1-flash-1017",
        label = "DeepSeek V4.1 Flash 1017 — paid tier" },
      { id = "@cf/meta/llama-3.3-70b-instruct-fp8-fast",
        label = "Llama 3.3 70B — older, short context" },
      { id = "@cf/meta/llama-4-scout-17b-16e-instruct", label = "Llama 4 Scout 17B" },
      { id = "@cf/openai/gpt-oss-120b", label = "GPT-OSS 120B" },
      { id = "@cf/google/gemma-4-26b-a4b-it", label = "Gemma 4 26B" },
      { id = "@cf/mistralai/mistral-small-3.1-24b-instruct", label = "Mistral Small 3.1" },
      { id = "@cf/deepseek-ai/deepseek-r1-distill-qwen-32b", label = "DeepSeek R1 Distill 32B" },
      { id = "@cf/zai-org/glm-4.7-flash", label = "GLM 4.7 Flash" },
    },
    note = "Workers AI has a free daily allocation (no card). It needs two "
      .. "things: an API token from the Cloudflare dashboard, and the Account "
      .. "ID from the same dashboard (Workers & Pages > Account details). "
      .. "Paste the Account ID into AI settings > Account ID.",
  },
  {
    id = "ollama-cloud", label = "Ollama Cloud (free tier)", key = "ollama-cloud",
    base_url = "https://ollama.com/v1/chat/completions",
    model = "deepseek-v4.1-flash",
    models = {
      -- Ollama's hosted catalogue (checked Dec 2026; the flash id now
      -- serves the 1214 build). Local Ollama remains a separate provider:
      -- this one talks to ollama.com and needs a key.
      { id = "deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash — newest, the default" },
      { id = "glm-5.4", label = "GLM 5.4 — newest GLM" },
      { id = "glm-5.3-flash", label = "GLM 5.3 Flash — balanced, cheaper" },
      { id = "glm-5.3", label = "GLM 5.3" },
      { id = "kimi-k3.1-pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "kimi-k3", label = "Kimi K3" },
      { id = "minimax-m3.1-flash", label = "MiniMax M3.1 Flash" },
      { id = "mistral-large-4", label = "Mistral Large 4" },
      { id = "gemma4:31b", label = "Gemma 4 31B — low usage" },
      { id = "gpt-oss:120b", label = "GPT-OSS 120B" },
      { id = "gpt-oss:20b", label = "GPT-OSS 20B — faster" },
      { id = "nemotron-3-ultra", label = "Nemotron 3 Ultra" },
    },
    note = "Ollama's hosted models, not your own machine (choose \"Ollama (your "
      .. "own machine)\" for that). Sign in at ollama.com, create an API key, "
      .. "and paste it here. The free tier has hourly and daily limits.",
  },
  {
    id = "huggingface", label = "Hugging Face Inference Providers (free tier)", key = "huggingface",
    base_url = "https://router.huggingface.co/v1/chat/completions",
    model = "deepseek-ai/DeepSeek-V4.1-Flash",
    models = {
      -- The router's catalogue (checked Dec 2026), served by several
      -- inference partners behind one token.
      { id = "deepseek-ai/DeepSeek-V4.1-Flash",
        label = "DeepSeek V4.1 Flash — balanced, the default" },
      { id = "deepseek-ai/DeepSeek-V4.1-Flash-1017", label = "DeepSeek V4.1 Flash 1017" },
      { id = "moonshotai/Kimi-K3.1-Pro", label = "Kimi K3.1 Pro — newest Kimi" },
      { id = "openai/gpt-oss-120b", label = "GPT-OSS 120B" },
      { id = "Qwen/Qwen3.8-27B", label = "Qwen 3.8 27B" },
      { id = "moonshotai/Kimi-K3", label = "Kimi K3" },
      { id = "zai-org/GLM-5.3", label = "GLM 5.3" },
      { id = "meta-llama/Llama-3.1-8B-Instruct", label = "Llama 3.1 8B — small" },
      { id = "MiniMaxAI/MiniMax-M3.1-Flash", label = "MiniMax M3.1 Flash" },
    },
    note = "One Hugging Face token reaches many providers through the Inference "
      .. "Providers router. The free account includes a small monthly credit; "
      .. "create a fine-grained token with \"Make calls to Inference Providers\" "
      .. "at huggingface.co/settings/tokens.",
  },
  {
    id = "gonka", label = "Gonka Broker (free tier)", key = "gonka",
    base_url = "https://proxy.gonkabroker.com/v1/chat/completions",
    model = "zai-org/GLM-5.3-Flash",
    models = {
      -- The broker's public catalogue (Oct 2026) is short and changes.
      { id = "zai-org/GLM-5.3-Flash", label = "GLM 5.3 Flash — the default" },
      { id = "MiniMaxAI/MiniMax-M2.7", label = "MiniMax M2.7" },
      { id = "deepseek-ai/DeepSeek-V4-Flash-0731", label = "DeepSeek V4 Flash" },
    },
    note = "A small free broker for open models. Create a key at "
      .. "gonkabroker.com and paste it here; Fetch shows what is being served.",
  },
  {
    id = "zai-free", label = "Z.ai free models (GLM Flash)", key = "zai",
    base_url = "https://api.z.ai/api/paas/v4/chat/completions",
    model = "glm-4.7-flash",
    models = {
      -- Z.ai's free Flash tier (checked Dec 2026: all three still free).
      -- These use the same key as the paid Z.ai entry.
      { id = "glm-4.7-flash", label = "GLM 4.7 Flash — free, the default" },
      { id = "glm-4.6v-flash", label = "GLM 4.6V Flash — free, vision" },
      { id = "glm-4.5-flash", label = "GLM 4.5 Flash — free, older" },
    },
    note = "Z.ai's free Flash models, on the same endpoint and key as the paid "
      .. "Z.ai entry. They are rate-limited but need no balance; the paid entry "
      .. "has the newest GLM models.",
  },
  {
    id = "cheapllm", label = "cheapllm.shop", key = "cheapllm",
    base_url = "https://cheapllm.shop/v1/chat/completions",
    model = "deepseek-v4.1-flash-1017",
    models = {
      -- cheapllm.shop's live /v1/models currently lists this one; Fetch the
      -- current list asks it again, and anything you pick from the fetch is
      -- remembered on this reader (see Settings.models / Settings.add_picked_model).
      { id = "deepseek-v4.1-flash-1017", label = "DeepSeek V4.1 Flash" },
    },
    note = "cheapllm.shop: a cheap OpenAI-compatible endpoint. Paste the key "
      .. "from your cheapllm.shop dashboard. Fetch the current list asks it for "
      .. "its models, and any you pick are added to this list for next time.",
  },
  {
    id = "zro", label = "Zro by MoonMath (free daily tier)", key = "zro",
    base_url = "https://zro.moonmath.ai/v1/chat/completions",
    model = "deepseek-v4.1-flash",
    models = {
      -- Zro's docs list DeepSeek V4.1 Flash and GLM-5.3 under a free daily
      -- tier that resets every day; the same ids work on the paid tiers.
      { id = "deepseek-v4.1-flash", label = "DeepSeek V4.1 Flash — free daily tier" },
      { id = "glm-5.3", label = "GLM 5.3" },
      { id = "glm-5.3-flash", label = "GLM 5.3 Flash — free daily tier" },
    },
    note = "MoonMath's Zro inference: fast open models with zero request "
      .. "retention. A small free daily allowance (Flash models) resets every "
      .. "day; create a key at zro.moonmath.ai and paste it here. Full tool "
      .. "calling works, and reasoning effort is accepted.",
  },
  {
    id = "pollinations", label = "Pollinations (free, no key)", key = "pollinations",
    keyless = true,
    base_url = "https://gen.pollinations.ai/openai/chat/completions",
    model = "openai",
    models = {
      { id = "openai", label = "GPT-OSS 120B — the default" },
      { id = "openai-large", label = "GPT-OSS 120B — large" },
      { id = "qwen", label = "Qwen" },
      { id = "deepseek", label = "DeepSeek" },
      { id = "gemini", label = "Gemini" },
    },
    note = "A free, no-key OpenAI-compatible endpoint from the open-source "
      .. "Pollinations project: no sign-up, no key, no card. Rate limits "
      .. "apply. Fetch the current list — the names change more than the "
      .. "providers.",
  },

  -- ------------------------------------------------------------------- local
  {
    id = "ollama", label = "Ollama (your own machine)", key = "ollama", keyless = true,
    local_ = true,
    base_url = "http://localhost:11434/v1/chat/completions",
    model = "qwen3.5:9b",
    models = {
      -- Tags as Ollama's own library lists them (checked Dec 2026);
      -- `ollama pull <tag>` installs whichever you pick. Qwen4's only tag
      -- is a ~37 GB download, so it is listed, not the default.
      { id = "qwen3.5:9b", label = "Qwen 3.5 9B — balanced, the default" },
      { id = "qwen3.5:4b", label = "Qwen 3.5 4B — small, general, fits a Pi" },
      { id = "gemma4:e4b", label = "Gemma 4 E4B — small, newer" },
      { id = "qwen4:35b-a3b", label = "Qwen4 35B A3B — newest, needs a strong machine" },
      { id = "qwen3.8:27b", label = "Qwen 3.8 27B — needs RAM" },
      { id = "qwen3.5:27b", label = "Qwen 3.5 27B — needs a strong machine" },
      { id = "gpt-oss:20b", label = "GPT-OSS 20B — OpenAI's open model" },
      { id = "gpt-oss:120b", label = "GPT-OSS 120B — needs a GPU box" },
      { id = "qwen3-coder:30b", label = "Qwen 3 Coder 30B — for code" },
      { id = "deepseek-r1:8b", label = "DeepSeek R1 8B — reasons" },
      { id = "gemma4:12b", label = "Gemma 4 12B" },
      { id = "llama3.1:8b", label = "Llama 3.1 8B" },
    },
    note = "Needs no key, so a fully local model works: point the plugin at "
      .. "your own machine and nothing leaves your network except the commands "
      .. "to the bridge. Models come from `ollama pull <tag>`; Fetch lists what "
      .. "you have pulled.",
  },
  {
    id = "lmstudio", label = "LM Studio (your own machine)", key = "lmstudio",
    keyless = true, local_ = true,
    base_url = "http://localhost:1234/v1/chat/completions",
    model = "",
    models = {},
    note = "Start the local server in LM Studio (Developer tab). Fetch lists "
      .. "the models you have loaded.",
  },
  {
    id = "vllm", label = "vLLM / llama.cpp server (your own machine)",
    key = "custom", keyless = true, local_ = true,
    base_url = "http://localhost:8000/v1/chat/completions",
    model = "",
    models = {},
    note = "vLLM's OpenAI server defaults to port 8000, llama.cpp's to 8080 "
      .. "(change Endpoint to match).",
  },
  {
    id = "custom", label = "Anything else (OpenAI-compatible)", key = "custom",
    base_url = "", model = "",
    models = {},
    note = "Type the full chat/completions URL in Endpoint, and the model id "
      .. "in Model. Anything that speaks OpenAI's chat format with tools works.",
  },
}

--- Some table fields clash with Lua's `local` keyword, so the flag is stored as
--- local_ and read through this helper.
function Settings.is_local(provider)
  return provider and provider.local_ and true or false
end

--- The curated shortlist for the current provider (never nil). Any models the
--- reader picked from a live fetch are merged in, newest first, so a model that
--- was not in the shipped list is offered again next time.
function Settings.models(values)
  local provider = Settings.provider(values)
  local merged = {}
  local seen = {}
  local hidden = values and values.hidden_models and values.hidden_models[provider and provider.id or ""] or {}
  -- Picked-from-fetch entries first: those are the ones the reader deliberately
  -- added, so they stay visible even if the shortlist is long.
  local picked = values and values.picked_models and values.picked_models[provider and provider.id or ""]
  if type(picked) == "table" then
    for _, id in ipairs(picked) do
      local name = tostring(id or "")
      if name ~= "" and not seen[name] and not hidden[name] then
        seen[name] = true
        merged[#merged + 1] = { id = name, label = name }
      end
    end
  end
  if provider and provider.models then
    for _, entry in ipairs(provider.models) do
      if type(entry) == "table" and entry.id and not seen[entry.id] and not hidden[entry.id] then
        seen[entry.id] = true
        merged[#merged + 1] = entry
      end
    end
  end
  return merged
end

--- Remember a model the reader picked from a live fetch, under the provider it
--- belongs to, so it joins the shortlist from now on. Idempotent, per provider,
--- bounded (a runaway fetch-pick loop cannot grow the settings without end).
Settings.PICKED_MODEL_CAP = 50
function Settings.add_picked_model(values, provider_id, model_id)
  model_id = Util.trim(tostring(model_id or ""))
  if model_id == "" then return end
  local provider = Settings.provider_by_id(provider_id) or Settings.provider(values)
  local pid = provider and provider.id or tostring(provider_id or "")
  if pid == "" then return end
  local hidden = Util.shallow_copy((values and values.hidden_models) or {})
  hidden[pid] = Util.shallow_copy(hidden[pid] or {})
  hidden[pid][model_id] = nil
  Settings.set("hidden_models", hidden)
  if values then values.hidden_models = hidden end
  local stored = Util.shallow_copy((values and values.picked_models) or {})
  local list = {}
  for _, existing in ipairs(stored[pid] or {}) do
    if existing ~= model_id then list[#list + 1] = existing end
  end
  table.insert(list, 1, model_id)
  while #list > Settings.PICKED_MODEL_CAP do table.remove(list) end
  stored[pid] = list
  Settings.set("picked_models", stored)
  if values then values.picked_models = stored end
end

function Settings.remove_model(values, model_id)
  local pid = Settings.provider(values).id
  local hidden = Util.shallow_copy(values.hidden_models or {})
  hidden[pid] = Util.shallow_copy(hidden[pid] or {})
  hidden[pid][model_id] = true
  Settings.set("hidden_models", hidden)
  values.hidden_models = hidden
  local picked = Util.shallow_copy(values.picked_models or {})
  local kept = {}
  for _, id in ipairs(picked[pid] or {}) do if id ~= model_id then kept[#kept + 1] = id end end
  picked[pid] = kept
  Settings.set("picked_models", picked)
  values.picked_models = picked
  if Settings.model(values) == model_id then
    local remaining = Settings.models(values)
    Settings.set("model", remaining[1] and remaining[1].id or "")
  end
end

--- A one-line note about the provider, if it has one.
function Settings.provider_note(values)
  local provider = Settings.provider(values)
  if not provider then return "" end
  local parts = {}
  if provider.note then parts[#parts + 1] = provider.note end
  if provider.no_tools then
    parts[#parts + 1] = "This provider cannot call tools, so KOShell can only "
      .. "answer questions with it — it will never be able to run a command or "
      .. "touch a file."
  end
  if Settings.is_local(provider) then
    parts[#parts + 1] = "This one runs on your own machine."
  end
  return table.concat(parts, " ")
end


Settings.defaults = {
  -- Legacy configuration with a paired bridge but no explicit address used this host.
  bridge_url = "http://raspberrypi.local:8788",
  bridge_token = "",
  bridge_ca_file = "",
  -- The AI that decides what to do.
  provider = "openai",
  base_url = "",
  model = "",
  api_key = "",
  -- Cloudflare Workers AI puts the account id in its endpoint path. It is not
  -- a secret, but it is not the API key either, so it has its own field.
  cloudflare_account_id = "",
  -- Check the network and the provider settings once before the first AI
  -- request of a session. A dead Wi-Fi or a missing key then fails in seconds,
  -- in plain words, instead of after a long request timeout. The check is a
  -- TCP connect and local settings only: it spends no tokens and makes no chat
  -- request. Switch it off here if a network blocks the probe but allows the
  -- request (rare), or for a provider that is only reachable through a proxy.
  preflight_connection = true,
  -- API keys saved per provider from the Settings screen. The key for the
  -- currently chosen provider lives under its id here, so switching providers
  -- never reuses the wrong key. apikeys.lua is still read as a fallback.
  provider_keys = {},
  -- A second provider, asked only when the chosen one cannot be reached at all:
  -- the reader's Wi-Fi is weak, or the service is down. There is no rescue from
  -- a wrong key or a bad request — those are decisions, not blips — so this is
  -- used for unreachable and busy, never for "the provider said no". Empty means
  -- none, and the session then simply retries and reports the failure.
  backup_provider = "",
  backup_base_url = "",
  backup_model = "",
  -- How the agent behaves.
  max_rounds = 12,
  temperature = 0.2,
  -- Let the model ask for several commands in one answer. Off by default:
  -- some providers (NVIDIA's compatible surface among them) drop the
  -- arguments of a batched answer, and the run then burns round after round
  -- on calls that arrive without a command to run — the shape that reads as
  -- "the AI keeps stopping". With this off the model asks for one step at a
  -- time, which is what it actually gets right; turn it on for a provider
  -- that handles batches cleanly.
  parallel_tool_calls = false,
  -- Where terminal commands run: "device" (this e-reader), "bridge" (the
  -- machine behind the bridge) or "both" (the model chooses per command with
  -- target=; a command that does not say runs on the bridge). "device" and
  -- "bridge" are exclusive: the reader's choice wins over the model's. The
  -- default stays the bridge: nothing runs on the reader until the reader
  -- chooses it.
  run_target = "bridge",
  -- Running commands on this reader itself. Kept as its own switch because the
  -- reader is not the machine behind the bridge: a build on it can fill the
  -- reader's flash, heat it, or leave a process running. The usual confirmations
  -- and the safety switches above still apply, and the device's working
  -- directory, output cap and timeout are set below.
  allow_device_commands = true,
  -- Where a device command starts. Empty means beside KOReader's own settings,
  -- which is always writable but is usually not where you want to build: set
  -- this to your KOReader source tree, a project folder or the plugins folder.
  device_work_dir = "",
  -- How long one device command may run before KOShell stops it. A KOReader
  -- build on a reader can take minutes; this is set in seconds (900 = 15m).
  device_command_timeout = 900,
  -- Long-run mode: "give it the prompt and leave". When on, one task may use
  -- up to long_max_rounds rounds (default 200), low-risk steps run without
  -- stopping for approval (batched: one dialog can approve many steps), and
  -- the reader is kept awake while it works. Off by default: it trades
  -- supervision for convenience, so it must be chosen, never assumed.
  long_run = false,
  long_max_rounds = 200,
  -- In long-run mode, these ask once per session instead of per step:
  -- the first command approval covers later similar commands.
  long_auto_reads = true,
  long_auto_writes = false,
  keep_awake_while_running = true,
  -- While a task runs, a cover sensor (a Kindle whose cover has a magnet) is
  -- switched off, so closing the cover cannot sleep the reader and cut the run
  -- off mid-request. It is put back exactly as it was the moment the task ends,
  -- and a device without a cover sensor is not touched at all.
  hold_cover_while_running = true,
  -- The one-line status popups that tick over the page while a session works.
  -- On by default; switched off, the reader is left alone to read and "Peek"
  -- shows the same line on demand. Approvals and the final answer appear either
  -- way, because those are the times the reader is being asked something.
  show_progress_popups = true,
  -- Monochrome symbols, or ASCII for readers with limited font coverage.
  icon_style = "symbols",
  -- How hard a reasoning model thinks before answering ("low", "medium",
  -- "high", or "" to leave it to the provider's default). Only sent when set:
  -- non-reasoning models reject the field.
  reasoning_effort = "",
  request_timeout = 180,
  job_wait_seconds = 120,
  poll_seconds = 1,
  max_result_chars = 12000,
  -- How big the conversation may grow before older turns are dropped. Big on
  -- purpose: a trim costs the model its memory of what it just did, so it
  -- should practically never fire — 512 KB is roughly a hundred-thousand-token
  -- conversation. If a provider's own context window is smaller than this, the
  -- session finds out from the provider's "too long" answer, halves its own
  -- budget for the rest of the run, trims and carries on — it never fails over
  -- it. (RAM on the reader stays bounded regardless: this is the ceiling of
  -- what is held and sent, not an invitation to grow without limit.)
  max_context_bytes = 524288,
  -- "Do not tidy the conversation" — this reader's standing choice, on. While
  -- it is on, KOShell never drops older turns on its own: no round-boundary
  -- trim, and picking a parked run up loses nothing the run still had. Two
  -- things still bound a conversation, both physical rather than chosen: the
  -- provider's own context window (when the service itself answers "too
  -- long", the session halves its own budget, trims and carries on — keeping
  -- the original request word for word), and a 4 MB backstop
  -- (Loop.UNTRIMMED_CONTEXT_BYTES) that keeps a runaway session from running
  -- a memory-limited e-reader out of RAM. Switch it off in Safety settings,
  -- or with /memory off, to go back to the working budget above.
  no_context_compaction = true,
  -- What it may do without asking. Commands are always confirmed by default.
  confirm_commands = true,
  confirm_writes = true,
  confirm_reads = false,
  allow_writes = true,
  allow_remove = false,
  allow_sudo = false,
  allow_network_commands = true,
  allow_web = true,
  -- Automatic uses a configured bridge when available, otherwise a reader-side
  -- backend (DuckDuckGo needs no key). Commands and web lookups are independent.
  search_provider = "auto",
  search_api_key = "",
  search_keys = {},
  search_searxng_url = "",
  search_max_results = 8,

  -- Plan mode (Cline-style): the model may look (list, read, search, web) but
  -- may not change anything (no shell writes, no file writes, no deletes —
  -- run_shell is read-only too). Switched per session from the menu.
  plan_mode = false,
  -- Where on the machine work happens by default, if you picked a folder.
  work_dir = "",
  -- The live activity window opens on its own when a task starts, so the whole
  -- run is visible as it happens — thinking, commands, results, questions —
  -- like a chat with the machine. Switched off, the one-line progress popups
  -- (show_progress_popups) are the working view and the window is one tap
  -- away in the menu.
  open_live_window = true,
  -- Where finished sessions are kept: on the machine behind the bridge (the
  -- Raspberry Pi) when it can be reached — its disk and CPU do the storing
  -- and the rendering, and opening a saved chat fetches one bounded text
  -- instead of decoding a transcript on the e-reader. When the machine cannot
  -- be reached, records are written next to KOReader's settings instead, and
  -- both lists are merged so nothing is lost.
  save_sessions_remote = true,
  -- Where a file sent from the machine is saved on this reader. Empty means
  -- KOReader's own download folder (its "download_dir", then its home
  -- folder). The Transfer screen can change it without a settings page.
  transfer_dir = "",
  -- Housekeeping.
  save_sessions = true,
  debug = false,
}

--- The reader's choice of where terminal commands run. Unknown or missing
--- values mean the bridge, the historical behaviour.
function Settings.run_target(values)
  local mode = tostring((values or {}).run_target or "bridge")
  if mode == "bridge" and values and values.bridge_url == "" then return "chat" end
  if mode ~= "chat" and mode ~= "device" and mode ~= "bridge" and mode ~= "both" then mode = "bridge" end
  return mode
end

--- Where one run_shell call actually runs. "device" and "bridge" are the
--- reader's exclusive choices — the model cannot override them — while "both"
--- lets the model pick per call, with the bridge as the default.
function Settings.resolve_run_target(values, requested)
  local mode = Settings.run_target(values)
  if mode ~= "both" then return mode end
  return tostring(requested or "") == "device" and "device" or "bridge"
end

local load_errors = {}

local function plugin_dir()
  local source = debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")
  return source:match("^(.*[/])koshell/core/settings%.lua$") or "./"
end

Settings.dir = plugin_dir()

local file_cache = {}

--- Read the file next to main.lua, with a fallback for installations that
--- placed it next to this module. Reuse the parsed table until the file changes.
local function load_optional(name)
  local path = Settings.dir .. name
  local attributes = lfs.attributes(path)
  if not attributes then
    path = Settings.dir .. "koshell/core/" .. name
    attributes = lfs.attributes(path)
  end
  if not attributes then
    file_cache[name] = nil
    return nil
  end
  local cached = file_cache[name]
  if cached and cached.path == path and cached.modification == attributes.modification
      and cached.size == attributes.size then
    if cached.error then
      load_errors[#load_errors + 1] = name .. ": " .. cached.error
      return nil
    end
    return cached.value
  end

  local entry = { path = path, modification = attributes.modification,
    size = attributes.size }
  local ok, value = pcall(dofile, path)
  if not ok then
    entry.error = tostring(value)
  elseif type(value) ~= "table" then
    entry.error = name .. " must return a table"
  else
    entry.value = value
  end
  file_cache[name] = entry
  if entry.error then
    load_errors[#load_errors + 1] = name .. ": " .. entry.error
    return nil
  end
  return entry.value
end

Settings.settings_path = DataStorage:getSettingsDir() .. "/koshell_settings.lua"

function Settings.open()
  if not Settings.store then
    Settings.store = LuaSettings:open(Settings.settings_path)
  end
  return Settings.store
end

--- The merged, effective settings. Read fresh every time: the menus and the
--- agent must never disagree about what is switched on.
function Settings.values()
  load_errors = {}
  local file_config = load_optional("configuration.lua")
  local file_keys = load_optional("apikeys.lua")
  local store = Settings.open()
  local saved = store:readSetting("values") or {}
  local values = Util.merge(Settings.defaults, file_config or {}, saved)
  local config = file_config or {}
  if saved.bridge_url == nil and config.bridge_url == nil and Util.is_empty(values.bridge_token) then
    values.bridge_url = ""
  end
  if saved.run_target == nil and config.run_target == nil and Util.is_empty(values.bridge_url) then
    values.run_target = "chat"
  end
  -- Old preferences cannot restore removed decoration.
  values.show_status_dot = false
  if values.icon_style ~= "plain" then values.icon_style = "symbols" end
  values.api_keys = file_keys or {}
  values.load_errors = load_errors
  values.dir = Settings.dir
  return values
end

function Settings.save(values)
  local store = Settings.open()
  local to_save = Util.shallow_copy(values)
  to_save.api_keys = nil
  to_save.load_errors = nil
  to_save.dir = nil
  store:saveSetting("values", to_save)
  store:flush()
  Log.dbg("settings saved")
  return values
end

function Settings.set(key, value)
  local store = Settings.open()
  local saved = store:readSetting("values") or {}
  saved[key] = value
  store:saveSetting("values", saved)
  store:flush()
  return value
end

--- The web-search backends the reader can pick from. Same shape as the AI
--- provider list: an id, a label to show, and whether it needs a key.
---
--- SearXNG is offered but not recommended: it needs a second server to run and
--- maintain, while Tavily or Exa give an agent-ready answer with one key.
--- The bridge accepts every name below in its own policy file.
Settings.search_providers = {
  { id = "auto", label = "Automatic", key = false,
    note = "Use the computer's configured search when available, otherwise search "
      .. "from this reader. DuckDuckGo works without an API key." },
  { id = "tavily", label = "Tavily", key = true,
    note = "One key from tavily.com, no server of your own, and its answers are "
      .. "written for AI agents. The best default." },
  { id = "exa", label = "Exa", key = true,
    note = "A key from exa.ai. Semantic search, good for finding papers and code." },
  { id = "brave", label = "Brave Search", key = true,
    note = "A key from brave.com/search/api. Independent index, generous free tier." },
  { id = "serper", label = "Serper", key = true,
    note = "A key from serper.dev. Google's results, cheap, fast." },
  { id = "firecrawl", label = "Firecrawl", key = true,
    note = "A key from firecrawl.dev. Search plus clean page extracts." },
  { id = "searxng", label = "SearXNG", key = false,
    note = "Your own SearXNG instance (set its address below). No key, but you "
      .. "run and maintain the server." },
  { id = "duckduckgo", label = "DuckDuckGo", key = false,
    note = "No key at all, but the results are scraped from a web page: it can "
      .. "break without warning and returns less than the others." },
  { id = "none", label = "None", key = false,
    note = "No web search. The AI will not be offered web_search or fetch_page." },
}

function Settings.search_provider(values)
  for _, entry in ipairs(Settings.search_providers) do
    if entry.id == values.search_provider then return entry end
  end
  return Settings.search_providers[1]
end

function Settings.search_provider_note(values)
  return Settings.search_provider(values).note or ""
end

--- The search key: typed into Web search settings first, then apikeys.lua
--- (`search = { tavily = "..." }`), then a shared `search_api_key` there.
function Settings.search_key_for(values, provider)
  if provider == "auto" then provider = "tavily" end
  local stored = (values.search_keys or {})[provider]
  if type(stored) == "string" and not Util.is_empty(stored) then return Util.trim(stored) end
  local selected = Settings.search_provider(values).id
  if (selected == provider or (selected == "auto" and provider == "tavily"))
      and not Util.is_empty(values.search_api_key) then
    return Util.trim(values.search_api_key)
  end
  local keys = values.api_keys or {}
  local search = keys.search
  if type(search) == "table" then
    local key = search[provider]
    if type(key) == "string" and not Util.is_empty(key) then return Util.trim(key) end
    local shared = search.api_key
    if selected == provider and type(shared) == "string" and not Util.is_empty(shared) then
      return Util.trim(shared)
    end
  end
  return ""
end

function Settings.search_key(values)
  return Settings.search_key_for(values, Settings.search_provider(values).id)
end

function Settings.set_search_key(values, key)
  local provider = Settings.search_provider(values).id
  if provider == "auto" then provider = "tavily" end
  local keys = Util.shallow_copy(values.search_keys or {})
  keys[provider] = Util.trim(key or "")
  Settings.set("search_keys", keys)
  Settings.set("search_api_key", "")
  return key
end

function Settings.set_search_provider(provider)
  local values = Settings.values()
  -- Keep a legacy shared key attached to its original provider when switching.
  if not Util.is_empty(values.search_api_key) then
    Settings.set_search_key(values, values.search_api_key)
  end
  return Settings.set("search_provider", provider)
end

--- Everything one search needs, in one place, however the values were loaded.
function Settings.search(values)
  local entry = Settings.search_provider(values)
  local limit = tonumber(values.search_max_results) or 8
  return {
    provider = entry.id,
    label = entry.label,
    api_key = Settings.search_key(values),
    needs_key = entry.key and true or false,
    searxng_url = Util.trim(tostring(values.search_searxng_url or "")),
    max_results = math.max(1, math.min(20, math.floor(limit))),
  }
end

--- True when a search can actually happen: a backend is chosen, and if that
--- backend needs a key, there is one.
function Settings.search_configured(values)
  local search = Settings.search(values)
  if search.provider == "none" then return false end
  if search.needs_key and search.api_key == "" then return false end
  if search.provider == "searxng" and search.searxng_url == "" then return false end
  return true
end

function Settings.web_enabled(values)
  return values.allow_web and values.allow_network_commands
    and Settings.search_provider(values).id ~= "none"
end

--- A usable reader-side backend. Older installations often selected Tavily
--- without a key; use the keyless backend until their preferred one is ready.
--- An explicit model override must have its own credentials instead.
function Settings.local_search(values, override)
  local search = Settings.search(values)
  local selected = override or search.provider
  local entry
  for _, candidate in ipairs(Settings.search_providers) do
    if candidate.id == selected then entry = candidate break end
  end
  if not entry then return nil, "unknown search provider: " .. tostring(selected) end
  if selected == "none" then return nil, "web search is switched off in Web search settings" end
  if selected == "auto" then
    selected = "duckduckgo"
    for _, candidate in ipairs(Settings.search_providers) do
      if candidate.key and Settings.search_key_for(values, candidate.id) ~= "" then
        selected = candidate.id
        break
      end
    end
  end
  local key = Settings.search_key_for(values, selected)
  local needs_key = selected ~= "duckduckgo" and selected ~= "searxng"
  local missing = needs_key and key == "" and "API key"
    or selected == "searxng" and search.searxng_url == "" and "SearXNG address"
  if missing then
    if override then return nil, "there is no " .. missing .. " for " .. selected
      .. ": set it in Web search settings" end
    search.note = selected .. " has no " .. missing .. "; using DuckDuckGo."
    selected, key = "duckduckgo", ""
  end
  search.provider, search.api_key = selected, key
  search.needs_key = selected ~= "duckduckgo" and selected ~= "searxng"
  return search
end

--- One line for the settings screens: "Tavily, key set, 8 results".
function Settings.describe_search(values)
  local search = Settings.search(values)
  local parts = { search.label }
  if search.provider == "auto" then
    parts[#parts + 1] = "bridge or reader; no key required"
  elseif search.provider == "none" then
    return "Off"
  end
  if search.needs_key then
    parts[#parts + 1] = search.api_key ~= "" and "key set" or "no key; DuckDuckGo fallback"
  elseif search.provider ~= "auto" then
    parts[#parts + 1] = "no key needed"
  end
  parts[#parts + 1] = tostring(search.max_results) .. " results"
  return table.concat(parts, ", ")
end

function Settings.provider(values)
  for _, entry in ipairs(Settings.providers) do
    if entry.id == values.provider then return entry end
  end
  return Settings.providers[#Settings.providers]
end

--- One provider from the list, by id (nil when the id is not one of ours).
function Settings.provider_by_id(id)
  id = Util.trim(tostring(id or ""))
  if id == "" then return nil end
  for _, entry in ipairs(Settings.providers) do
    if entry.id == id then return entry end
  end
  return nil
end

--- The provider chosen as the backup, or nil when none is set (or the stored id
--- is not one of ours any more, which a renamed provider would leave behind).
function Settings.backup(values)
  values = values or Settings.values()
  return Settings.provider_by_id(values.backup_provider)
end

--- The settings a request should use when a session falls back to the backup
--- provider: the same settings pointed at that provider, with its own endpoint,
--- its own model (unless the reader typed overrides for the backup) and its own
--- key. Nothing about what the reader chose as the main provider changes —
--- falling back is a decision for this session, not a rewrite of the settings.
--- Returns nil when there is no backup to fall back to.
function Settings.backup_values(values)
  values = values or Settings.values()
  local provider = Settings.backup(values)
  if not provider then return nil end
  local copy = Util.shallow_copy(values)
  copy.provider = provider.id
  copy.base_url = tostring(values.backup_base_url or "")
  copy.model = tostring(values.backup_model or "")
  return copy
end

--- True when the backup has everything a request needs. A backup that cannot
--- work is worse than no backup: the reader would be left waiting for a rescue
--- that was never going to come, so the settings screen says so plainly.
function Settings.backup_ready(values)
  local backup = Settings.backup_values(values)
  if not backup then return false end
  return Settings.is_configured(backup)
end

--- A one-line description of the backup, for a menu entry: "off", the provider,
--- or the provider and the model when the reader pinned one.
function Settings.describe_backup(values)
  values = values or Settings.values()
  local provider = Settings.backup(values)
  if not provider then return "off" end
  local model = tostring(values.backup_model or "")
  if Util.is_empty(model) then model = provider.model or "" end
  if Util.is_empty(model) then return provider.label end
  return provider.label .. " · " .. model
end

--- The URL a request goes to: the provider's, unless overridden by hand.
--- A provider may put {account_id} in its path (Cloudflare Workers AI does);
--- it is filled from the reader's Account ID, and left alone when that is
--- empty so is_configured can say what is missing instead of sending a URL
--- with a placeholder in it.
function Settings.base_url(values)
  local url
  if not Util.is_empty(values.base_url) then
    url = values.base_url
  else
    url = Settings.provider(values).base_url or ""
  end
  -- A saved Perplexity endpoint from before the Agent API move points at
  -- the ended Sonar chat API; send those readers to the current one.
  if values.provider == "perplexity"
      and url == "https://api.perplexity.ai/chat/completions" then
    url = Settings.provider(values).base_url
  end
  if type(url) == "string" and url:find("{account_id}", 1, true) then
    local account = Util.trim(tostring(values.cloudflare_account_id or ""))
    if account ~= "" then
      url = url:gsub("{account_id}", function() return account end)
    end
  end
  return url
end

function Settings.model(values)
  if not Util.is_empty(values.model) then
    -- Legacy Sonar ids answer 400 on the Agent API; a saved one means the
    -- reader picked Perplexity before the move and wants its successor.
    if values.provider == "perplexity"
        and (values.model == "sonar" or values.model == "sonar-pro"
          or values.model == "sonar-reasoning") then
      return "perplexity/sonar"
    end
    return values.model
  end
  return Settings.provider(values).model or ""
end

local REASONING_EFFORT_RULES = {
  -- Only models known to accept the effort may be offered it. Sending the
  -- field to anything else fails the whole request: OpenAI answers 400
  -- "Unsupported parameter: 'reasoning.effort' is not supported with this
  -- model" (seen with gpt-4o-mini), and gateways pass that error through.
  -- So an unmatched model gets nil (no setting, nothing sent) rather than
  -- the old permissive low/medium/high.
  codex = {
    { match = "^gpt%-5%.4", values = { none = true, low = true, medium = true, high = true, xhigh = true } },
    { match = "^gpt%-5%.2", values = { none = true, low = true, medium = true, high = true, xhigh = true } },
    { match = "^gpt%-5", values = { low = true, medium = true, high = true } },
    { match = "^gpt%-6", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
  },
  openai = {
    -- GPT-6 and GPT-5.6 take the full ladder (none..max; max needs the
    -- Responses API, which this provider uses). GPT-5.4 and GPT-5.2 go up to
    -- xhigh. Earlier GPT-5.x (5, 5.1, 5-mini) stop at high, so the generic
    -- ^gpt%-5 rule below stays low/medium/high.
    { match = "^gpt%-6%.3%-astra", values = { low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%.2%-sol", values = { low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%.2%-astra", values = { low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%.1%-terra", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%-luna", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%.1%-sol", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%-astra", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-6%-sol", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-5%.6", values = { none = true, low = true, medium = true, high = true, xhigh = true, max = true } },
    { match = "^gpt%-5%.4", values = { none = true, low = true, medium = true, high = true, xhigh = true } },
    { match = "^gpt%-5%.2", values = { none = true, low = true, medium = true, high = true, xhigh = true } },
    { match = "^gpt%-5", values = { low = true, medium = true, high = true } },
    { match = "^o1", values = { low = true, medium = true, high = true } },
    { match = "^o3", values = { low = true, medium = true, high = true } },
    { match = "^o4", values = { low = true, medium = true, high = true } },
    -- Anything else unmatched gets deliberately no rule — effort stays
    -- unavailable rather than risking a 400.
  },
  llm7 = {
    -- LLM7's reasoning-capable models accept an effort hint; plain chat ones
    -- (gpt-oss:20b, gemma4:31b, kimi-k3, ...) ignore unknown fields at
    -- best and 400 at worst, so only known-reasoning ids are listed. The
    -- default/fast selectors route to a general model that reasons.
    { match = "^default$", values = { low = true, medium = true, high = true } },
    { match = "^fast$", values = { low = true, medium = true, high = true } },
    { match = "^pro$", values = { low = true, medium = true, high = true } },
    { match = "glm%-5", values = { low = true, medium = true, high = true } },
    { match = "deepseek", values = { low = true, medium = true, high = true } },
    { match = "minimax", values = { low = true, medium = true, high = true } },
    { match = "nemotron", values = { low = true, medium = true, high = true } },
    { match = "gpt%-5%.6", values = { none = true, low = true, medium = true, high = true, xhigh = true } },
    { match = "gpt%-5", values = { low = true, medium = true, high = true } },
    -- llm7 serves chat/completions, where max is not available (it needs the
    -- Responses API), so GPT-6 tops out at xhigh here.
    { match = "gpt%-6", values = { none = true, low = true, medium = true, high = true, xhigh = true } },
    { match = "kimi%-k2", values = { low = true, medium = true, high = true } },
  },
  gemini = {
    { match = "^gemini%-helium", values = { low = true, medium = true, high = true } },
    { match = "^gemini%-3", values = { low = true, medium = true, high = true } },
    { match = "^gemini%-4", values = { low = true, medium = true, high = true } },
  },
  deepseek = {
    { match = "^deepseek%-flash$", values = { low = true, high = true, max = true } },
    { match = "^deepseek%-v4%-pro$", values = { low = true, high = true, max = true } },
  },
  xai = {
    { match = "^grok%-4%.7$", values = { low = true, medium = true, high = true } },
    { match = "^grok%-4%.6$", values = { low = true, medium = true, high = true } },
    { match = "^grok%-4%.5$", values = { low = true, medium = true, high = true } },
    { match = "^grok%-4%.3$", values = { none = true, low = true, medium = true, high = true } },
  },
  groq = {
    { match = "^openai/gpt%-oss%-120b$", values = { low = true, medium = true, high = true } },
    { match = "^openai/gpt%-oss%-20b$", values = { low = true, medium = true, high = true } },
    { match = "^qwen/qwen3%.8%-27b$", values = { none = true, low = true, medium = true, high = true } },
  },
  cerebras = {
    { match = "^gpt%-oss%-120b$", values = { low = true, medium = true, high = true } },
    { match = "^qwen%-3%.8%-27b$", values = { none = true, low = true, medium = true, high = true } },
  },
  together = {
    { match = "^zai%-org/GLM%-5%.3%-Flash$", values = { low = true, medium = true, high = true } },
    { match = "^deepseek%-ai/DeepSeek%-V4%.1%-Flash", values = { low = true, medium = true, high = true } },
    { match = "^openai/gpt%-oss%-120b$", values = { low = true, medium = true, high = true } },
  },
  fireworks = {
    { match = "^accounts/fireworks/models/gpt%-oss%-120b$", values = { low = true, medium = true, high = true } },
    { match = "^accounts/fireworks/models/glm%-5p3%-flash$", values = { low = true, medium = true, high = true } },
    { match = "^accounts/fireworks/models/deepseek%-v4p1%-flash", values = { low = true, medium = true, high = true } },
  },
  freeinference = {
    { match = "^glm%-5%.1$", values = { low = true, high = true, max = true } },
  },
  ollama = {
    { match = "^qwen4:", values = { low = true, medium = true, high = true } },
    { match = "^qwen3%.8:", values = { low = true, medium = true, high = true } },
    { match = "^qwen3%.5:", values = { low = true, medium = true, high = true } },
    { match = "^gpt%-oss:", values = { low = true, medium = true, high = true } },
    { match = "^deepseek%-r1:", values = { low = true, medium = true, high = true } },
  },
}

function Settings.reasoning_effort_options(values)
  local provider = Settings.provider(values)
  local provider_id = tostring(provider.id or values.provider or "")
  local model = tostring(Settings.model(values) or "")
  local rules = REASONING_EFFORT_RULES[provider_id] or {}
  for _, rule in ipairs(rules) do
    if model:match(rule.match) then return rule.values end
  end
  -- No rule matched: the model is not known to accept an effort, so there
  -- is no setting to offer and nothing is ever sent. This strictness is the
  -- fix for gpt-4o-mini failing with 400 "reasoning.effort is not supported
  -- with this model": the old code offered the standard set to everything.
  -- A fetched-live id that reasons but matches nothing lands here too --
  -- safe (works at default effort) rather than erroring the session.
  return nil
end

--- Return the chosen reasoning effort only for models/providers that are known to
--- accept it. Unknown combinations get nil so the field is omitted.
function Settings.reasoning_effort(values)
  local effort = Util.trim(tostring(values.reasoning_effort or ""))
  if effort == "" then return nil end
  local allowed = Settings.reasoning_effort_options(values)
  if not allowed or not allowed[effort] then return nil end
  if effort == "none" then return nil end
  return effort
end

--- Where one provider's API key comes from: the per-provider key saved from the
--- Settings screen first, then the old single api_key field, then apikeys.lua.
--- Takes the provider id rather than the current settings' provider so the
--- backup can be asked the same question about its own key.
function Settings.api_key_for(values, provider_id)
  local provider = Settings.provider_by_id(provider_id) or Settings.provider(values)
  local pid = provider.id or provider_id
  local saved = (values.provider_keys or {})[pid]
  if type(saved) == "string" and not Util.is_empty(saved) then
    return Util.trim(saved)
  end
  -- The legacy single key belongs to the chosen provider only: handing it
  -- to the backup (or any other provider) would send one service's key to
  -- another and shadow that provider's own apikeys.lua entry.
  if pid == values.provider and not Util.is_empty(values.api_key) then
    return Util.trim(values.api_key)
  end
  local field = provider.key or pid
  local key = (values.api_keys or {})[field]
  if type(key) == "table" then
    key = key[1] and (key[1].key or key[1]) or nil
  end
  if type(key) == "string" and not Util.is_empty(key) then
    return Util.trim(key)
  end
  return ""
end

--- Where the API key comes from: the per-provider key saved from the Settings
--- screen first, then the old single api_key field, then apikeys.lua.
function Settings.api_key(values)
  return Settings.api_key_for(values, Settings.provider(values).id)
end

--- Save an API key for the currently chosen provider. The key is stored under
--- that provider's id, so each provider keeps its own key and switching
--- providers never leaks one key into another. The old single api_key field is
--- cleared so it cannot shadow the per-provider value.
function Settings.set_api_key(values, key)
  return Settings.set_api_key_for(values, Settings.provider(values).id, key)
end

--- The same save, for any provider in the list — which is how the backup gets a
--- key of its own without the reader having to make it the chosen provider.
function Settings.set_api_key_for(values, provider_id, key)
  local provider = Settings.provider_by_id(provider_id)
  if not provider then return key end
  local keys = Util.shallow_copy(values.provider_keys or {})
  keys[provider.id] = Util.trim(key or "")
  Settings.set("provider_keys", keys)
  Settings.set("api_key", "")
  return key
end

--- True when this provider has what it needs. A keyless provider still needs a
--- model name, because a request without one cannot be made at all. The ChatGPT
--- plan entry needs a completed device sign-in instead of a key.
function Settings.is_configured(values)
  local provider = Settings.provider(values)
  local url = Settings.base_url(values)
  if Util.is_empty(url) then return false end
  if url:find("{account_id}", 1, true) then return false end
  if Util.is_empty(Settings.model(values)) then return false end
  if provider.requires_account_id then
    local account = Util.trim(tostring(values[provider.requires_account_id] or ""))
    if account == "" then return false end
  end
  if provider.device_login then
    local auth = values.codex_auth
    return type(auth) == "table" and not Util.is_empty(auth.access or "")
  end
  if provider.keyless then return true end
  return not Util.is_empty(Settings.api_key(values))
end

function Settings.describe(values)
  return Settings.provider(values).label or values.provider
end

return Settings
