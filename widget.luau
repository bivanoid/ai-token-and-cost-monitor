--!nonstrict

local Formatter = require("./lib/formatter.luau")

-- ---------------------------------------------------------------------------
-- Strings
-- ---------------------------------------------------------------------------

local FALLBACK_STRINGS = {
	["widget.loading"] = "Syncing...",
	["widget.no_providers"] = "No AI keys",
	["widget.tooltip.title"] = "AI Token & Cost Monitor",
	["widget.tooltip.last_sync"] = "Last sync",
	["widget.tooltip.today"] = "Today",
	["widget.tooltip.month"] = "This month",
	["widget.tooltip.empty"] = "No API keys configured. Click to open panel.",
}

local function tr(key: string): string
	if noctalia and type(noctalia.tr) == "function" then
		local ok, res = pcall(function()
			return noctalia.tr(key)
		end)
		if ok and type(res) == "string" and res ~= "" and res ~= key then
			return res
		end
	end
	return FALLBACK_STRINGS[key] or key
end

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local DEFAULT_GLYPH = "sparkles"

local shortLabels = {
	claude = "C",
	gemini = "G",
	openai = "O",
	deepseek = "DS",
	openrouter = "OR",
}

local orderedIds = { "claude", "gemini", "openai", "deepseek", "openrouter" }

local function getConfigVal(key: string): any
	local ok, val = pcall(function()
		return noctalia.getConfig(key)
	end)
	if ok then
		return val
	end
	return nil
end

local function getGlyph(): string
	local g = getConfigVal("glyph")
	if type(g) == "string" and g ~= "" then
		return g
	end
	return DEFAULT_GLYPH
end

local function getUsageData(): any
	local raw = noctalia.state.get("usage_data")
	if type(raw) == "table" then
		return raw
	end
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local ok, decoded = pcall(function()
		return noctalia.json.decode(raw)
	end)
	if ok and type(decoded) == "table" then
		return decoded
	end
	return nil
end

-- ---------------------------------------------------------------------------
-- Rendering
-- ---------------------------------------------------------------------------

local function refreshWidget()
	barWidget.setGlyph(getGlyph())

	local showBarText = getConfigVal("show_bar_text") ~= false
	local data = getUsageData()
	local isSyncing = noctalia.state.get("is_syncing") == true

	if not data then
		barWidget.setText(showBarText and (isSyncing and tr("widget.loading") or "--") or "")
		barWidget.setTooltip(tr("widget.tooltip.title") .. "\n" .. tr("widget.loading"))
		return
	end

	if not data.has_any_provider then
		barWidget.setText(showBarText and tr("widget.no_providers") or "")
		barWidget.setTooltip(tr("widget.tooltip.title") .. "\n" .. tr("widget.tooltip.empty"))
		return
	end

	local mode = getConfigVal("bar_display_mode") or "total_tokens"
	local displayText = ""

	if mode == "total_cost" then
		displayText = Formatter.formatCurrency(data.total_cost_month)
	elseif mode == "active_provider" then
		local parts = {}
		local providers = data.providers or {}
		for _, id in ipairs(orderedIds) do
			local p = providers[id]
			if type(p) == "table" and p.enabled then
				local tok = (tonumber(p.input_tokens) or 0)
					+ (tonumber(p.output_tokens) or 0)
					+ (tonumber(p.cache_tokens) or 0)
				if tok > 0 then
					table.insert(parts, string.format("%s: %s", shortLabels[id], Formatter.formatTokens(tok)))
				elseif (tonumber(p.cost_usd) or 0) > 0 then
					table.insert(parts, string.format("%s: %s", shortLabels[id], Formatter.formatCurrency(p.cost_usd)))
				else
					table.insert(parts, string.format("%s: OK", shortLabels[id]))
				end
			end
		end
		if #parts > 0 then
			displayText = table.concat(parts, " | ")
		else
			displayText = Formatter.formatTokens(data.total_tokens_month) .. " tok"
		end
	else
		displayText = Formatter.formatTokens(data.total_tokens_month) .. " tok"
	end

	barWidget.setText(showBarText and displayText or "")

	local lines = {
		tr("widget.tooltip.title"),
		string.format(
			"%s: %s tok  |  %s: %s tok (%s)",
			tr("widget.tooltip.today"),
			Formatter.formatTokens(data.total_tokens_today),
			tr("widget.tooltip.month"),
			Formatter.formatTokens(data.total_tokens_month),
			Formatter.formatCurrency(data.total_cost_month)
		),
		"--------------------------------",
	}

	local providers = data.providers or {}
	for _, id in ipairs(orderedIds) do
		local p = providers[id]
		if type(p) == "table" and p.enabled then
			local totalP = (tonumber(p.input_tokens) or 0)
				+ (tonumber(p.output_tokens) or 0)
				+ (tonumber(p.cache_tokens) or 0)
			local statusTag = ""
			if p.status == "auth_error" then
				statusTag = " [Auth Error]"
			elseif p.status == "rate_limited" then
				statusTag = " [Rate Limited]"
			end
			local detail
			if totalP > 0 then
				detail = Formatter.formatTokens(totalP) .. " tok"
			elseif type(p.limit_info) == "string" and p.limit_info ~= "" then
				detail = p.limit_info
			else
				detail = "Active"
			end
			if (tonumber(p.cost_usd) or 0) > 0 then
				detail = detail .. " (" .. Formatter.formatCurrency(p.cost_usd) .. ")"
			end
			table.insert(lines, string.format("%s: %s%s", p.name or id, detail, statusTag))
		end
	end

	table.insert(
		lines,
		string.format("%s: %s", tr("widget.tooltip.last_sync"), Formatter.formatRelativeTime(data.last_updated))
	)

	barWidget.setTooltip(table.concat(lines, "\n"))
end

-- Runs refreshWidget and shows any runtime error in the bar instead of failing silently.
local function safeRefresh()
	local ok, err = pcall(refreshWidget)
	if not ok then
		pcall(function()
			barWidget.setGlyph(getGlyph())
			barWidget.setText("ERR")
			barWidget.setTooltip("AI Token Usage widget error:\n" .. tostring(err))
		end)
	end
end

-- ---------------------------------------------------------------------------
-- Wiring & Hooks
-- ---------------------------------------------------------------------------

noctalia.state.watch("usage_data", function()
	safeRefresh()
end)

noctalia.state.watch("is_syncing", function()
	safeRefresh()
end)

function update()
	safeRefresh()
end

function onConfigChanged()
	safeRefresh()
end

function onClick()
	noctalia.togglePanel("custom/ai-token-usage:panel")
end

noctalia.setUpdateInterval(30000)
safeRefresh()
