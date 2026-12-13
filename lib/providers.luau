--!nonstrict

local Formatter
do
	local ok, mod = pcall(require, "./formatter.luau")
	if not ok or type(mod) ~= "table" then
		ok, mod = pcall(require, "./lib/formatter.luau")
	end
	if ok and type(mod) == "table" then
		Formatter = mod
	else
		error("Failed to load formatter module: " .. tostring(mod))
	end
end

local Providers = {}

local function safeJsonDecode(raw: string?): any
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local ok, decoded = pcall(function()
		return noctalia.json.decode(raw)
	end)
	if ok then
		return decoded
	end
	return nil
end

local function getHeader(headers: { [string]: string }?, target: string): string?
	if type(headers) ~= "table" then
		return nil
	end
	local lowerTarget = string.lower(target)
	for k, v in pairs(headers) do
		if type(k) == "string" and string.lower(k) == lowerTarget then
			return tostring(v)
		end
	end
	return nil
end

local function getMonthStartIso(): string
	local now = os.date("!*t")
	return string.format("%04d-%02d-01T00:00:00Z", now.year, now.month)
end

local function getNowIso(): string
	local now = os.date("!*t")
	return string.format("%04d-%02d-%02dT%02d:%02d:%02dZ", now.year, now.month, now.day, now.hour, now.min, now.sec)
end

local function getTodayPrefix(): string
	local now = os.date("!*t")
	return string.format("%04d-%02d-%02d", now.year, now.month, now.day)
end

local function getMonthStartUnix(): number
	local now = os.date("!*t")
	return os.time({
		year = now.year,
		month = now.month,
		day = 1,
		hour = 0,
		min = 0,
		sec = 0,
	})
end

local function emptyProviderState(id: string, name: string)
	return {
		id = id,
		name = name,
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
end

local function checkClaudeRateLimit(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("claude", "Anthropic Claude")
	result.enabled = true

	noctalia.http({
		url = "https://api.anthropic.com/v1/models",
		method = "GET",
		headers = {
			["x-api-key"] = apiKey,
			["anthropic-version"] = "2023-06-01",
		},
		timeout_ms = 10000,
	}, function(res)
		local status = res and res.status or 0
		if status == 401 then
			result.status = "auth_error"
			result.error = "Invalid Anthropic API key"
			callback(result)
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Rate limit exceeded"
			callback(result)
			return
		elseif status < 200 or status >= 300 then
			result.status = "error"
			result.error = string.format("HTTP %d", status)
			callback(result)
			return
		end

		local remTok = tonumber(getHeader(res.headers, "anthropic-ratelimit-tokens-remaining"))
		local limTok = tonumber(getHeader(res.headers, "anthropic-ratelimit-tokens-limit"))
		local remReq = tonumber(getHeader(res.headers, "anthropic-ratelimit-requests-remaining"))
		local limReq = tonumber(getHeader(res.headers, "anthropic-ratelimit-requests-limit"))

		local decoded = safeJsonDecode(res.body)
		if type(decoded) == "table" and type(decoded.data) == "table" then
			result.models_active = #decoded.data
		end

		if remTok and limTok and limTok > 0 then
			result.quota_used = math.max(0, limTok - remTok)
			result.quota_limit = limTok
			result.limit_info = string.format(
				"TPM: %s / %s left",
				Formatter.formatTokens(remTok),
				Formatter.formatTokens(limTok)
			)
		elseif remReq and limReq and limReq > 0 then
			result.quota_used = math.max(0, limReq - remReq)
			result.quota_limit = limReq
			result.limit_info = string.format("RPM: %d / %d left", remReq, limReq)
		elseif result.models_active > 0 then
			result.limit_info = string.format("Key valid (%d models)", result.models_active)
		else
			result.limit_info = "Standard key active"
		end

		result.status = "ok"
		callback(result)
	end)
end

function Providers.fetchClaude(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("claude", "Anthropic Claude")
	if type(apiKey) ~= "string" or apiKey == "" then
		callback(result)
		return
	end
	result.enabled = true

	local isAdminKey = string.sub(apiKey, 1, 12) == "sk-ant-admin"
	if not isAdminKey then
		checkClaudeRateLimit(apiKey, callback)
		return
	end

	local startIso = getMonthStartIso()
	local endIso = getNowIso()
	local todayPrefix = getTodayPrefix()

	local usageUrl = string.format(
		"https://api.anthropic.com/v1/organizations/usage_report/messages?starting_at=%s&ending_at=%s&bucket_width=1d",
		startIso,
		endIso
	)
	local costUrl = string.format(
		"https://api.anthropic.com/v1/organizations/cost_report?starting_at=%s&ending_at=%s&bucket_width=1d",
		startIso,
		endIso
	)

	local headers = {
		["x-api-key"] = apiKey,
		["anthropic-version"] = "2023-06-01",
	}

	local pending = 2
	local fellBack = false

	local function finishOne()
		pending -= 1
		if pending == 0 and not fellBack then
			callback(result)
		end
	end

	noctalia.http({
		url = usageUrl,
		method = "GET",
		headers = headers,
		timeout_ms = 12000,
	}, function(res)
		if fellBack then
			return
		end
		local status = res and res.status or 0
		if status == 403 then
			fellBack = true
			checkClaudeRateLimit(apiKey, callback)
			return
		elseif status == 401 then
			result.status = "auth_error"
			result.error = "Invalid Anthropic Admin key"
			finishOne()
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Rate limit exceeded"
			finishOne()
			return
		elseif status >= 200 and status < 300 then
			local decoded = safeJsonDecode(res.body)
			if type(decoded) == "table" and type(decoded.data) == "table" then
				for _, bucket in ipairs(decoded.data) do
					if type(bucket) == "table" then
						local isToday = type(bucket.starting_at) == "string"
							and string.sub(bucket.starting_at, 1, #todayPrefix) == todayPrefix
						local entries = bucket.results or { bucket }
						for _, item in ipairs(entries) do
							if type(item) == "table" then
								local inp = tonumber(item.uncached_input_tokens) or tonumber(item.input_tokens) or 0
								local out = tonumber(item.output_tokens) or 0
								local cacheCreate = tonumber(item.cache_creation_input_tokens) or 0
								local cacheRead = tonumber(item.cache_read_input_tokens) or 0
								local cache = cacheCreate + cacheRead

								result.input_tokens += inp
								result.output_tokens += out
								result.cache_tokens += cache
								if isToday then
									result.today_tokens += (inp + out + cache)
								end
							end
						end
					end
				end
			end
			result.limit_info = "Org Usage API"
		else
			result.status = "error"
			result.error = string.format("Usage HTTP %d", status)
		end
		finishOne()
	end)

	noctalia.http({
		url = costUrl,
		method = "GET",
		headers = headers,
		timeout_ms = 12000,
	}, function(res)
		if fellBack then
			return
		end
		local status = res and res.status or 0
		if status == 403 then
			fellBack = true
			checkClaudeRateLimit(apiKey, callback)
			return
		elseif status >= 200 and status < 300 then
			local decoded = safeJsonDecode(res.body)
			if type(decoded) == "table" and type(decoded.data) == "table" then
				for _, bucket in ipairs(decoded.data) do
					if type(bucket) == "table" then
						local entries = bucket.results or { bucket }
						for _, item in ipairs(entries) do
							if type(item) == "table" then
								local amt = tonumber(item.amount) or tonumber(item.total_cost_usd) or 0
								-- Anthropic cost_report returns cents as string/number in some versions or USD decimal
								if item.currency == "USD" and amt > 0 and item.unit == "cents" then
									amt = amt / 100
								end
								result.cost_usd += amt
							end
						end
					end
				end
			end
		end
		finishOne()
	end)
end

function Providers.fetchGemini(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("gemini", "Google Gemini")
	if type(apiKey) ~= "string" or apiKey == "" then
		callback(result)
		return
	end
	result.enabled = true

	noctalia.http({
		url = "https://generativelanguage.googleapis.com/v1beta/models?key=" .. apiKey,
		method = "GET",
		timeout_ms = 10000,
	}, function(res)
		local status = res and res.status or 0
		if status == 400 or status == 401 or status == 403 then
			result.status = "auth_error"
			result.error = "Invalid Gemini API key"
			callback(result)
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Quota / rate limit exceeded"
			callback(result)
			return
		elseif status < 200 or status >= 300 then
			result.status = "error"
			result.error = string.format("HTTP %d", status)
			callback(result)
			return
		end

		local decoded = safeJsonDecode(res.body)
		local hasPro = false
		local hasFlash = false
		if type(decoded) == "table" and type(decoded.models) == "table" then
			result.models_active = #decoded.models
			for _, m in ipairs(decoded.models) do
				if type(m) == "table" and type(m.name) == "string" then
					if string.find(m.name, "gemini%-2%.5%-pro") then
						hasPro = true
					elseif string.find(m.name, "gemini%-2%.5%-flash") or string.find(m.name, "gemini%-2%.0%-flash") then
						hasFlash = true
					end
				end
			end
		end

		local tierTags = {}
		if hasPro then
			table.insert(tierTags, "2.5 Pro")
		end
		if hasFlash then
			table.insert(tierTags, "Flash")
		end
		local tagStr = #tierTags > 0 and (" (" .. table.concat(tierTags, ", ") .. ")") or ""
		result.limit_info = string.format("%d models active%s", result.models_active, tagStr)
		result.status = "ok"
		callback(result)
	end)
end

local function checkOpenAIRateLimit(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("openai", "OpenAI")
	result.enabled = true

	noctalia.http({
		url = "https://api.openai.com/v1/models",
		method = "GET",
		headers = {
			["Authorization"] = "Bearer " .. apiKey,
		},
		timeout_ms = 10000,
	}, function(res)
		local status = res and res.status or 0
		if status == 401 then
			result.status = "auth_error"
			result.error = "Invalid OpenAI API key"
			callback(result)
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Rate limit exceeded"
			callback(result)
			return
		elseif status < 200 or status >= 300 then
			result.status = "error"
			result.error = string.format("HTTP %d", status)
			callback(result)
			return
		end

		local decoded = safeJsonDecode(res.body)
		if type(decoded) == "table" and type(decoded.data) == "table" then
			result.models_active = #decoded.data
		end

		local remTok = tonumber(getHeader(res.headers, "x-ratelimit-remaining-tokens"))
		local limTok = tonumber(getHeader(res.headers, "x-ratelimit-limit-tokens"))
		if remTok and limTok and limTok > 0 then
			result.quota_used = math.max(0, limTok - remTok)
			result.quota_limit = limTok
			result.limit_info = string.format(
				"TPM: %s / %s left",
				Formatter.formatTokens(remTok),
				Formatter.formatTokens(limTok)
			)
		else
			result.limit_info = string.format("Key valid (%d models)", result.models_active)
		end

		result.status = "ok"
		callback(result)
	end)
end

function Providers.fetchOpenAI(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("openai", "OpenAI")
	if type(apiKey) ~= "string" or apiKey == "" then
		callback(result)
		return
	end
	result.enabled = true

	local startTime = getMonthStartUnix()
	local todayStart = startTime
	do
		local now = os.date("!*t")
		todayStart = os.time({
			year = now.year,
			month = now.month,
			day = now.day,
			hour = 0,
			min = 0,
			sec = 0,
		})
	end

	local usageUrl = string.format(
		"https://api.openai.com/v1/organization/usage/completions?start_time=%d&bucket_width=1d",
		startTime
	)
	local costUrl = string.format(
		"https://api.openai.com/v1/organization/costs?start_time=%d&bucket_width=1d",
		startTime
	)

	local headers = {
		["Authorization"] = "Bearer " .. apiKey,
	}

	local pending = 2
	local fellBack = false

	local function finishOne()
		pending -= 1
		if pending == 0 and not fellBack then
			callback(result)
		end
	end

	noctalia.http({
		url = usageUrl,
		method = "GET",
		headers = headers,
		timeout_ms = 12000,
	}, function(res)
		if fellBack then
			return
		end
		local status = res and res.status or 0
		if status == 403 then
			fellBack = true
			checkOpenAIRateLimit(apiKey, callback)
			return
		elseif status == 401 then
			result.status = "auth_error"
			result.error = "Invalid OpenAI API key"
			finishOne()
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Rate limit exceeded"
			finishOne()
			return
		elseif status >= 200 and status < 300 then
			local decoded = safeJsonDecode(res.body)
			if type(decoded) == "table" and type(decoded.data) == "table" then
				for _, bucket in ipairs(decoded.data) do
					if type(bucket) == "table" then
						local isToday = (tonumber(bucket.start_time) or 0) >= todayStart
						local entries = bucket.results or {}
						for _, item in ipairs(entries) do
							if type(item) == "table" then
								local inp = tonumber(item.input_tokens) or 0
								local out = tonumber(item.output_tokens) or 0
								local cache = tonumber(item.input_cached_tokens) or 0
								result.input_tokens += inp
								result.output_tokens += out
								result.cache_tokens += cache
								if isToday then
									result.today_tokens += (inp + out + cache)
								end
							end
						end
					end
				end
			end
			result.limit_info = "Org Usage API"
		else
			result.status = "error"
			result.error = string.format("Usage HTTP %d", status)
		end
		finishOne()
	end)

	noctalia.http({
		url = costUrl,
		method = "GET",
		headers = headers,
		timeout_ms = 12000,
	}, function(res)
		if fellBack then
			return
		end
		local status = res and res.status or 0
		if status == 403 then
			fellBack = true
			checkOpenAIRateLimit(apiKey, callback)
			return
		elseif status >= 200 and status < 300 then
			local decoded = safeJsonDecode(res.body)
			if type(decoded) == "table" and type(decoded.data) == "table" then
				for _, bucket in ipairs(decoded.data) do
					if type(bucket) == "table" then
						local entries = bucket.results or {}
						for _, item in ipairs(entries) do
							if type(item) == "table" and type(item.amount) == "table" then
								result.cost_usd += (tonumber(item.amount.value) or 0)
							end
						end
					end
				end
			end
		end
		finishOne()
	end)
end

function Providers.fetchDeepSeek(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("deepseek", "DeepSeek")
	if type(apiKey) ~= "string" or apiKey == "" then
		callback(result)
		return
	end
	result.enabled = true

	noctalia.http({
		url = "https://api.deepseek.com/user/balance",
		method = "GET",
		headers = {
			["Authorization"] = "Bearer " .. apiKey,
			["Accept"] = "application/json",
		},
		timeout_ms = 10000,
	}, function(res)
		local status = res and res.status or 0
		if status == 401 or status == 403 then
			result.status = "auth_error"
			result.error = "Invalid DeepSeek API key"
			callback(result)
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Rate limit exceeded"
			callback(result)
			return
		elseif status < 200 or status >= 300 then
			result.status = "error"
			result.error = string.format("HTTP %d", status)
			callback(result)
			return
		end

		local decoded = safeJsonDecode(res.body)
		if type(decoded) == "table" then
			local infos = decoded.balance_infos
			if type(infos) == "table" and #infos > 0 then
				local parts = {}
				for _, info in ipairs(infos) do
					if type(info) == "table" then
						local cur = tostring(info.currency or "USD")
						local bal = tonumber(info.total_balance) or 0
						local balStr = cur == "USD" and Formatter.formatCurrency(bal)
							or string.format("%.2f %s", bal, cur)
						table.insert(parts, balStr)
					end
				end
				if #parts > 0 then
					result.limit_info = "Balance: " .. table.concat(parts, " / ")
				end
			end
			if decoded.is_available == false then
				result.status = "rate_limited"
				result.limit_info = result.limit_info ~= "" and (result.limit_info .. " (Exhausted)") or "Balance exhausted"
			else
				result.status = "ok"
				if result.limit_info == "" then
					result.limit_info = "Account active"
				end
			end
		else
			result.status = "ok"
			result.limit_info = "Account active"
		end

		callback(result)
	end)
end

function Providers.fetchOpenRouter(apiKey: string, callback: (any) -> ())
	local result = emptyProviderState("openrouter", "OpenRouter")
	if type(apiKey) ~= "string" or apiKey == "" then
		callback(result)
		return
	end
	result.enabled = true

	noctalia.http({
		url = "https://openrouter.ai/api/v1/auth/key",
		method = "GET",
		headers = {
			["Authorization"] = "Bearer " .. apiKey,
		},
		timeout_ms = 10000,
	}, function(res)
		local status = res and res.status or 0
		if status == 401 or status == 403 then
			result.status = "auth_error"
			result.error = "Invalid OpenRouter API key"
			callback(result)
			return
		elseif status == 429 then
			result.status = "rate_limited"
			result.error = "Rate limit exceeded"
			callback(result)
			return
		elseif status < 200 or status >= 300 then
			result.status = "error"
			result.error = string.format("HTTP %d", status)
			callback(result)
			return
		end

		local decoded = safeJsonDecode(res.body)
		if type(decoded) == "table" and type(decoded.data) == "table" then
			local d = decoded.data
			local usage = tonumber(d.usage) or 0
			local limit = tonumber(d.limit)
			local remaining = tonumber(d.limit_remaining)

			result.cost_usd = usage
			if limit and limit > 0 then
				result.quota_used = usage
				result.quota_limit = limit
				local remStr = remaining and Formatter.formatCurrency(remaining) or Formatter.formatCurrency(math.max(0, limit - usage))
				result.limit_info = string.format("%s remaining of %s", remStr, Formatter.formatCurrency(limit))
			elseif type(d.rate_limit) == "table" then
				local reqs = tonumber(d.rate_limit.requests) or 0
				local interval = tostring(d.rate_limit.interval or "10s")
				result.limit_info = string.format("Rate: %d req / %s", reqs, interval)
			else
				result.limit_info = d.is_free_tier and "Free tier" or "Pay-as-you-go"
			end
		end

		result.status = "ok"
		callback(result)
	end)
end

local LOCAL_SCAN_SCRIPT = [[
import json, os, glob, datetime, sqlite3

now = datetime.datetime.now(datetime.timezone.utc)
today_str = now.strftime("%Y-%m-%d")
month_str = now.strftime("%Y-%m")
month_start_ms = int(now.replace(day=1, hour=0, minute=0, second=0, microsecond=0).timestamp() * 1000)

summary = {
    "claude": {"today": 0, "input": 0, "output": 0, "cache": 0, "cost": 0.0, "found": False},
    "gemini": {"today": 0, "input": 0, "output": 0, "cache": 0, "cost": 0.0, "found": False},
    "openai": {"today": 0, "input": 0, "output": 0, "cache": 0, "cost": 0.0, "found": False},
    "deepseek": {"today": 0, "input": 0, "output": 0, "cache": 0, "cost": 0.0, "found": False},
}

def classify_provider(model_str):
    s = str(model_str or "").lower()
    if "claude" in s or "anthropic" in s:
        return "claude"
    if "gemini" in s or "google" in s:
        return "gemini"
    if "deepseek" in s:
        return "deepseek"
    if "openai" in s or "gpt" in s or "o1" in s or "o3" in s or "o4" in s or "codex" in s:
        return "openai"
    return None

def add_tokens(prov, inp, out, cache, ts_str, cost=0.0):
    if prov not in summary:
        return
    if inp <= 0 and out <= 0 and cache <= 0 and cost <= 0:
        return
    summary[prov]["found"] = True
    summary[prov]["input"] += inp
    summary[prov]["output"] += out
    summary[prov]["cache"] += cache
    summary[prov]["cost"] += float(cost or 0.0)
    if ts_str and ts_str.startswith(today_str):
        summary[prov]["today"] += (inp + out + cache)

home = os.path.expanduser("~")
claude_dir = os.path.join(home, ".claude")
if os.path.isdir(claude_dir):
    for path in glob.glob(os.path.join(claude_dir, "**", "*.jsonl"), recursive=True)[:200]:
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    if '"usage"' not in line:
                        continue
                    obj = json.loads(line)
                    ts = obj.get("timestamp", "")
                    if ts and not ts.startswith(month_str):
                        continue
                    msg = obj.get("message") or obj
                    usage = msg.get("usage")
                    if isinstance(usage, dict):
                        inp = int(usage.get("input_tokens") or 0)
                        out = int(usage.get("output_tokens") or 0)
                        cache = int(usage.get("cache_creation_input_tokens") or 0) + int(usage.get("cache_read_input_tokens") or 0)
                        add_tokens("claude", inp, out, cache, ts)
        except Exception:
            pass

xdg_data = os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local", "share")
opencode_dir = os.path.join(xdg_data, "opencode")
opencode_db = os.path.join(opencode_dir, "opencode.db")
if os.path.isfile(opencode_db):
    try:
        conn = sqlite3.connect(f"file:{opencode_db}?mode=ro", uri=True, timeout=2.0)
        rows = conn.execute("SELECT time_created, data FROM message WHERE time_created >= ?", (month_start_ms,)).fetchall()
        conn.close()
        for tc, raw in rows:
            try:
                obj = json.loads(raw)
                if not isinstance(obj, dict):
                    continue
                tokens = obj.get("tokens")
                if not isinstance(tokens, dict):
                    continue
                prov = classify_provider(f"{obj.get('providerID', '')}/{obj.get('modelID', '')}")
                if not prov:
                    continue
                inp = int(tokens.get("input") or 0)
                out = int(tokens.get("output") or 0)
                cache_obj = tokens.get("cache") or {}
                cache = int(cache_obj.get("read") or 0) + int(cache_obj.get("write") or 0) if isinstance(cache_obj, dict) else 0
                cost = float(obj.get("cost") or 0.0)
                ts_val = tc
                if not isinstance(ts_val, (int, float)):
                    ts_val = obj.get("time", {}).get("created") if isinstance(obj.get("time"), dict) else None
                ts_str = ""
                if isinstance(ts_val, (int, float)):
                    dt = datetime.datetime.fromtimestamp(ts_val / 1000.0 if ts_val > 1e12 else ts_val, datetime.timezone.utc)
                    if not dt.strftime("%Y-%m").startswith(month_str):
                        continue
                    ts_str = dt.strftime("%Y-%m-%d")
                add_tokens(prov, inp, out, cache, ts_str, cost)
            except Exception:
                pass
    except Exception:
        pass
elif os.path.isdir(opencode_dir):
    for path in glob.glob(os.path.join(opencode_dir, "**", "*.json"), recursive=True)[:300]:
        try:
            with open(path, "r", encoding="utf-8", errors="ignore") as f:
                obj = json.load(f)
            if not isinstance(obj, dict):
                continue
            tokens = obj.get("tokens")
            if isinstance(tokens, dict):
                prov = classify_provider(f"{obj.get('providerID', '')}/{obj.get('modelID', '')}")
                if prov:
                    inp = int(tokens.get("input") or 0)
                    out = int(tokens.get("output") or 0)
                    cache_obj = tokens.get("cache") or {}
                    cache = int(cache_obj.get("read") or 0) + int(cache_obj.get("write") or 0) if isinstance(cache_obj, dict) else 0
                    cost = float(obj.get("cost") or 0.0)
                    created = obj.get("time", {}).get("created") if isinstance(obj.get("time"), dict) else None
                    ts_str = ""
                    if isinstance(created, (int, float)):
                        dt = datetime.datetime.fromtimestamp(created / 1000.0 if created > 1e12 else created, datetime.timezone.utc)
                        if not dt.strftime("%Y-%m").startswith(month_str):
                            continue
                        ts_str = dt.strftime("%Y-%m-%d")
                    add_tokens(prov, inp, out, cache, ts_str, cost)
        except Exception:
            pass

print(json.dumps(summary))
]]

function Providers.scanLocalLogs(callback: (any) -> ())
	local started = noctalia.runAsync({ "python3", "-c", LOCAL_SCAN_SCRIPT }, function(res)
		if not res or res.timedOut or res.exitCode ~= 0 then
			callback(nil)
			return
		end
		callback(safeJsonDecode(res.stdout))
	end, 15000)
	if not started then
		callback(nil)
	end
end

return Providers
