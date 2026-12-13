--!nonstrict

local Providers = require("./lib/providers.luau")

local isFetching = false

local function getEnv(name: string): string?
	if type(noctalia.getenv) == "function" then
		return noctalia.getenv(name)
	end
	if type(os) == "table" and type((os :: any).getenv) == "function" then
		return (os :: any).getenv(name)
	end
	return nil
end

local function resolveKey(configVal: any, envFallback: string?): string
	if type(configVal) == "string" and configVal ~= "" then
		return configVal
	end
	if type(envFallback) == "string" and envFallback ~= "" then
		local envVal = getEnv(envFallback)
		if type(envVal) == "string" and envVal ~= "" then
			return envVal
		end
	end
	return ""
end

local function getPollIntervalMs(): number
	local sec = tonumber(noctalia.getConfig("poll_interval_sec")) or 300
	if sec < 30 then
		sec = 30
	elseif sec > 3600 then
		sec = 3600
	end
	return math.floor(sec * 1000)
end

local function publishState(providersMap: { [string]: any }, localData: any)
	local orderedIds = { "claude", "gemini", "openai", "deepseek", "openrouter" }
	local defaultNames = {
		claude = "Anthropic Claude",
		gemini = "Google Gemini",
		openai = "OpenAI",
		deepseek = "DeepSeek",
		openrouter = "OpenRouter",
	}

	local totalToday = 0
	local totalMonth = 0
	local totalInput = 0
	local totalOutput = 0
	local totalCost = 0.0
	local hasAny = false

	for _, id in ipairs(orderedIds) do
		local p = providersMap[id]
		if not p then
			p = {
				id = id,
				name = defaultNames[id],
				enabled = false,
				status = "ok",
				input_tokens = 0,
				output_tokens = 0,
				cache_tokens = 0,
				today_tokens = 0,
				cost_usd = 0.0,
				limit_info = "",
				quota_used = nil,
				quota_limit = nil,
				models_active = 0,
				error = nil,
			}
			providersMap[id] = p
		end

		if type(localData) == "table" and type(localData[id]) == "table" then
			local loc = localData[id]
			if loc.found == true then
				if not p.enabled then
					p.enabled = true
					p.status = "local"
					p.limit_info = "Local coding agent logs"
				end
				-- Merge local token counts if the API didn't return org-level token counts
				if p.input_tokens == 0 and p.output_tokens == 0 then
					p.input_tokens = tonumber(loc.input) or 0
					p.output_tokens = tonumber(loc.output) or 0
					p.cache_tokens = tonumber(loc.cache) or 0
					p.today_tokens = tonumber(loc.today) or 0
				end
				if (tonumber(p.cost_usd) or 0) == 0 and (tonumber(loc.cost) or 0) > 0 then
					p.cost_usd = tonumber(loc.cost) or 0.0
				end
			end
		end

		if p.enabled then
			hasAny = true
			totalToday += (tonumber(p.today_tokens) or 0)
			totalInput += (tonumber(p.input_tokens) or 0)
			totalOutput += (tonumber(p.output_tokens) or 0)
			local pCache = tonumber(p.cache_tokens) or 0
			totalMonth += (tonumber(p.input_tokens) or 0) + (tonumber(p.output_tokens) or 0) + pCache
			totalCost += (tonumber(p.cost_usd) or 0)
		end
	end

	local payload = {
		last_updated = os.time(),
		total_tokens_today = totalToday,
		total_tokens_month = totalMonth,
		total_input_month = totalInput,
		total_output_month = totalOutput,
		total_cost_month = totalCost,
		has_any_provider = hasAny,
		providers = providersMap,
	}

	noctalia.state.set("usage_data", noctalia.json.encode(payload))
	noctalia.state.set("is_syncing", false)
end

function update()
	if isFetching then
		return
	end
	isFetching = true
	noctalia.state.set("is_syncing", true)

	local claudeKey = resolveKey(noctalia.getConfig("anthropic_api_key"), "ANTHROPIC_API_KEY")
	local geminiKey = resolveKey(noctalia.getConfig("gemini_api_key"), "GEMINI_API_KEY")
	local openaiKey = resolveKey(noctalia.getConfig("openai_api_key"), "OPENAI_API_KEY")
	local openrouterKey = resolveKey(noctalia.getConfig("openrouter_api_key"), "OPENROUTER_API_KEY")
	local deepseekKey = resolveKey(noctalia.getConfig("deepseek_api_key"), "DEEPSEEK_API_KEY")

	local scanLocal = noctalia.getConfig("scan_local_logs")
	if scanLocal == nil then
		scanLocal = true
	end

	local providersMap: { [string]: any } = {}
	local localData: any = nil
	local pending = 0

	local function checkDone()
		pending -= 1
		if pending <= 0 then
			isFetching = false
			publishState(providersMap, localData)
		end
	end

	if claudeKey ~= "" then
		pending += 1
	end
	if geminiKey ~= "" then
		pending += 1
	end
	if openaiKey ~= "" then
		pending += 1
	end
	if openrouterKey ~= "" then
		pending += 1
	end
	if deepseekKey ~= "" then
		pending += 1
	end
	if scanLocal then
		pending += 1
	end

	if pending == 0 then
		isFetching = false
		publishState(providersMap, nil)
		return
	end

	if claudeKey ~= "" then
		Providers.fetchClaude(claudeKey, function(res)
			providersMap.claude = res
			checkDone()
		end)
	end

	if geminiKey ~= "" then
		Providers.fetchGemini(geminiKey, function(res)
			providersMap.gemini = res
			checkDone()
		end)
	end

	if openaiKey ~= "" then
		Providers.fetchOpenAI(openaiKey, function(res)
			providersMap.openai = res
			checkDone()
		end)
	end

	if openrouterKey ~= "" then
		Providers.fetchOpenRouter(openrouterKey, function(res)
			providersMap.openrouter = res
			checkDone()
		end)
	end

	if deepseekKey ~= "" then
		Providers.fetchDeepSeek(deepseekKey, function(res)
			providersMap.deepseek = res
			checkDone()
		end)
	end

	if scanLocal then
		Providers.scanLocalLogs(function(res)
			localData = res
			checkDone()
		end)
	end
end

noctalia.state.watch("command", function(cmd)
	if type(cmd) == "table" and cmd.action == "refresh" then
		update()
	end
end)

function onConfigChanged()
	noctalia.setUpdateInterval(getPollIntervalMs())
	update()
end

function onIpc(event: string, _payload: string?)
	if event == "refresh" then
		update()
	end
end

noctalia.setUpdateInterval(getPollIntervalMs())
update()
