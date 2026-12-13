--!nonstrict

local Formatter = require("./lib/formatter.luau")

-- ---------------------------------------------------------------------------
-- Strings
-- ---------------------------------------------------------------------------

local FALLBACK_STRINGS = {
	["panel.title"] = "AI Token & Cost Monitor",
	["panel.refresh"] = "Refresh",
	["panel.refreshing"] = "Syncing...",
	["panel.settings"] = "Settings",
	["panel.close"] = "Close",
	["panel.last_synced"] = "Last synced",
	["panel.summary.title"] = "Monthly Overview",
	["panel.summary.total_tokens"] = "Total Tokens (Month)",
	["panel.summary.today_tokens"] = "Today",
	["panel.summary.input"] = "Input",
	["panel.summary.output"] = "Output",
	["panel.summary.budget"] = "Monthly Spend",
	["panel.empty.title"] = "No AI Providers Configured",
	["panel.empty.body"] = "Add one or more API keys in Settings -> Plugins -> AI Token Usage, or enable local coding agent log scanning to start tracking token usage and costs.",
	["panel.empty.action"] = "Open Settings",

	["panel.provider.input_tokens"] = "Input",
	["panel.provider.output_tokens"] = "Output",
	["panel.provider.cache_tokens"] = "Cached",
	["panel.provider.cost"] = "Cost",
	["panel.provider.monthly_spend"] = "Monthly Spend",
	["panel.provider.daily_quota"] = "Daily Quota",
	["panel.provider.today"] = "Today",
	["panel.provider.quota"] = "Quota / Rate Limit",
	["panel.provider.status.ok"] = "Active",
	["panel.provider.status.local"] = "Local Logs",
	["panel.provider.status.rate_limited"] = "Rate Limited",
	["panel.provider.status.auth_error"] = "Auth Error",
	["panel.provider.status.error"] = "Error",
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
-- State & Helpers
-- ---------------------------------------------------------------------------

local orderedIds = { "claude", "gemini", "openai", "deepseek", "openrouter" }
local isPanelOpen = false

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

local function getConfigVal(key: string): any
	local ok, val = pcall(function()
		return noctalia.getConfig(key)
	end)
	if ok then
		return val
	end
	return nil
end

local function triggerRefresh()
	if noctalia.state.get("is_syncing") == true then
		return
	end
	noctalia.state.set("command", { action = "refresh", ts = os.time() })
end

local function openPluginSettings()
	noctalia.openSettings()
end

-- ---------------------------------------------------------------------------
-- UI Builders (Noctalia ui.* API)
-- ---------------------------------------------------------------------------

local CARD_PROPS = {
	gap = 8,
	padding = 12,
	radius = 0,
	fill = "surface_container",
	border = "outline_variant/0.45",
	borderWidth = 1,
	align = "stretch",
}

local function getStatusBadge(status: string?): (string, string)
	if status == "rate_limited" then
		return tr("panel.provider.status.rate_limited"), "warning"
	elseif status == "auth_error" then
		return tr("panel.provider.status.auth_error"), "error"
	elseif status == "error" then
		return tr("panel.provider.status.error"), "error"
	elseif status == "local" then
		return tr("panel.provider.status.local"), "secondary"
	end
	return tr("panel.provider.status.ok"), "primary"
end

local function statusPill(labelText: string, roleColor: string)
	return ui.row({
		paddingH = 8,
		paddingV = 2,
		radius = 0,
		fill = roleColor .. "/0.16",
		align = "center",
	}, {
		ui.label({
			text = labelText,
			fontSize = 11,
			fontWeight = "semibold",
			color = roleColor,
			maxLines = 1,
		}),
	})
end

local function metricColumn(labelText: string, valueText: string, bold: boolean?)
	return ui.column({
		flexGrow = 1,
		gap = 2,
		align = "start",
	}, {
		ui.label({
			text = labelText,
			fontSize = 11,
			color = "on_surface_variant",
			maxLines = 1,
		}),
		ui.label({
			text = valueText,
			fontSize = 13,
			fontWeight = bold and "bold" or "semibold",
			color = "on_surface",
			maxLines = 1,
		}),
	})
end

local function buildProviderCard(p: any)
	local statusLabel, statusColor = getStatusBadge(p.status)
	local totalTokens = (tonumber(p.input_tokens) or 0)
		+ (tonumber(p.output_tokens) or 0)
		+ (tonumber(p.cache_tokens) or 0)
	local todayTokens = tonumber(p.today_tokens) or 0
	local cost = tonumber(p.cost_usd) or 0
	local budget = tonumber(getConfigVal("monthly_budget_usd")) or 50.0
	local spendRatio = budget > 0 and Formatter.clamp01(cost / budget) or 0
	local spendColor = "primary"
	if spendRatio >= 0.95 then
		spendColor = "error"
	elseif spendRatio >= 0.75 then
		spendColor = "warning"
	end

	local children = {
		ui.row({ gap = 8, align = "center" }, {
			ui.label({
				text = p.name or p.id,
				fontSize = 14,
				fontWeight = "bold",
				color = "on_surface",
				flexGrow = 1,
				maxLines = 1,
			}),
			ui.label({
				text = tr("panel.provider.today") .. ": " .. Formatter.formatTokens(todayTokens),
				fontSize = 11,
				color = "on_surface_variant",
				maxLines = 1,
			}),
			statusPill(statusLabel, statusColor),
		}),
	}

	if type(p.error) == "string" and p.error ~= "" then
		table.insert(children, ui.label({
			text = p.error,
			fontSize = 12,
			color = "error",
			maxLines = 3,
		}))
	end

	if totalTokens > 0 then
		local metrics = {
			metricColumn(tr("panel.provider.input_tokens"), Formatter.formatTokens(p.input_tokens), false),
			metricColumn(tr("panel.provider.output_tokens"), Formatter.formatTokens(p.output_tokens), false),
		}
		if (tonumber(p.cache_tokens) or 0) > 0 then
			table.insert(
				metrics,
				metricColumn(tr("panel.provider.cache_tokens"), Formatter.formatTokens(p.cache_tokens), false)
			)
		end
		table.insert(metrics, metricColumn(tr("panel.provider.cost"), Formatter.formatCurrency(cost), true))

		table.insert(children, ui.row({ gap = 8, align = "center" }, metrics))
	end

	-- Daily token quota progress bar per provider
	local dailyLimit = tonumber(getConfigVal("daily_token_limit")) or 1000000
	if dailyLimit > 0 then
		local dailyRatio = Formatter.clamp01(todayTokens / dailyLimit)
		local dailyColor = "primary"
		if dailyRatio >= 0.95 then
			dailyColor = "error"
		elseif dailyRatio >= 0.75 then
			dailyColor = "warning"
		end
		table.insert(children, ui.column({ gap = 4, align = "stretch" }, {
			ui.row({ gap = 8, align = "center" }, {
				ui.label({
					text = tr("panel.provider.daily_quota"),
					fontSize = 11,
					color = "on_surface_variant",
					flexGrow = 1,
					maxLines = 1,
				}),
				ui.label({
					text = string.format(
						"%s / %s (%s)",
						Formatter.formatTokens(todayTokens),
						Formatter.formatTokens(dailyLimit),
						Formatter.formatPercent(dailyRatio)
					),
					fontSize = 11,
					fontWeight = "medium",
					color = "on_surface",
					maxLines = 1,
				}),
			}),
			ui.progress({
				progress = dailyRatio,
				fill = dailyColor,
				track = "on_surface/0.12",
				radius = 0,
				height = 6,
			}),
		}))
	end

	-- Monthly spend / budget progress bar per provider
	table.insert(children, ui.column({ gap = 4, align = "stretch" }, {
		ui.row({ gap = 8, align = "center" }, {
			ui.label({
				text = tr("panel.provider.monthly_spend"),
				fontSize = 11,
				color = "on_surface_variant",
				flexGrow = 1,
				maxLines = 1,
			}),
			ui.label({
				text = string.format(
					"%s / %s (%s)",
					Formatter.formatCurrency(cost),
					Formatter.formatCurrency(budget),
					Formatter.formatPercent(spendRatio)
				),
				fontSize = 11,
				fontWeight = "medium",
				color = "on_surface",
				maxLines = 1,
			}),
		}),
		ui.progress({
			progress = spendRatio,
			fill = spendColor,
			track = "on_surface/0.12",
			radius = 0,
			height = 6,
		}),
	}))

	local limitInfo = type(p.limit_info) == "string" and p.limit_info or ""
	local quotaUsed = tonumber(p.quota_used)
	local quotaLimit = tonumber(p.quota_limit)

	if quotaUsed and quotaLimit and quotaLimit > 0 then
		local ratio = Formatter.clamp01(quotaUsed / quotaLimit)
		local barColor = "primary"
		if ratio >= 0.9 then
			barColor = "error"
		elseif ratio >= 0.7 then
			barColor = "warning"
		end
		table.insert(children, ui.column({ gap = 4, align = "stretch" }, {
			ui.row({ gap = 6, align = "center" }, {
				ui.label({
					text = tr("panel.provider.quota"),
					fontSize = 11,
					color = "on_surface_variant",
					flexGrow = 1,
					maxLines = 1,
				}),
				ui.label({
					text = limitInfo ~= "" and limitInfo or Formatter.formatPercent(ratio),
					fontSize = 11,
					color = "on_surface",
					maxLines = 1,
				}),
			}),
			ui.progress({
				progress = ratio,
				fill = barColor,
				track = "on_surface/0.12",
				radius = 0,
				height = 6,
			}),
		}))
	elseif limitInfo ~= "" then
		table.insert(children, ui.row({ gap = 6, align = "center" }, {
			ui.label({
				text = tr("panel.provider.quota"),
				fontSize = 11,
				color = "on_surface_variant",
				flexGrow = 1,
				maxLines = 1,
			}),
			ui.label({
				text = limitInfo,
				fontSize = 11,
				color = "on_surface",
				maxLines = 1,
			}),
		}))
	end

	local cardProps = {
		key = "provider-" .. tostring(p.id),
		gap = CARD_PROPS.gap,
		padding = CARD_PROPS.padding,
		radius = CARD_PROPS.radius,
		fill = CARD_PROPS.fill,
		border = CARD_PROPS.border,
		borderWidth = CARD_PROPS.borderWidth,
		align = CARD_PROPS.align,
	}
	return ui.column(cardProps, children)
end

local function buildEmptyCard()
	return ui.column({
		key = "empty-card",
		gap = 10,
		padding = 16,
		radius = CARD_PROPS.radius,
		fill = CARD_PROPS.fill,
		border = CARD_PROPS.border,
		borderWidth = CARD_PROPS.borderWidth,
		align = "stretch",
	}, {
		ui.label({
			text = tr("panel.empty.title"),
			fontSize = 14,
			fontWeight = "bold",
			color = "on_surface",
		}),
		ui.label({
			text = tr("panel.empty.body"),
			fontSize = 12,
			color = "on_surface_variant",
			maxLines = 5,
		}),
		ui.row({ justify = "start" }, {
			ui.button({
				text = tr("panel.empty.action"),
				glyph = "settings",
				variant = "primary",
				onClick = openPluginSettings,
			}),
		}),
	})
end

local function buildTree(): (any, number)
	local data = getUsageData()
	local isSyncing = noctalia.state.get("is_syncing") == true

	local lastSyncStr = data and Formatter.formatRelativeTime(data.last_updated) or "Never"
	local glyphName = getConfigVal("glyph")
	if type(glyphName) ~= "string" or glyphName == "" then
		glyphName = "sparkles"
	end

	local rootChildren = {
		ui.row({ gap = 8, align = "center" }, {
			ui.glyph({ name = glyphName, size = 18, color = "primary" }),
			ui.column({ flexGrow = 1, gap = 2, align = "start" }, {
				ui.label({
					text = tr("panel.title"),
					fontSize = 15,
					fontWeight = "bold",
					color = "on_surface",
					maxLines = 1,
				}),
				ui.label({
					text = tr("panel.last_synced") .. ": " .. lastSyncStr,
					fontSize = 11,
					color = "on_surface_variant",
					maxLines = 1,
				}),
			}),
			ui.button({
				text = isSyncing and tr("panel.refreshing") or tr("panel.refresh"),
				glyph = "refresh",
				glyphSize = 14,
				controlSize = "sm",
				variant = "outline",
				enabled = not isSyncing,
				onClick = triggerRefresh,
			}),
			ui.button({
				glyph = "settings",
				glyphSize = 14,
				controlSize = "sm",
				variant = "ghost",
				tooltip = tr("panel.settings"),
				onClick = openPluginSettings,
			}),
			ui.button({
				glyph = "close",
				glyphSize = 14,
				controlSize = "sm",
				variant = "ghost",
				tooltip = tr("panel.close"),
				onClick = function()
					panel.close()
				end,
			}),
		}),
		ui.separator({ orientation = "horizontal", color = "outline_variant", opacity = 0.25 }),
	}

	local targetHeight = 250

	if not data or not data.has_any_provider then
		table.insert(rootChildren, buildEmptyCard())
	else
		local providers = data.providers or {}
		local cards = {}
		for _, id in ipairs(orderedIds) do
			local p = providers[id]
			if type(p) == "table" and p.enabled then
				table.insert(cards, buildProviderCard(p))
			end
		end

		targetHeight = math.max(240, math.min(560, 95 + #cards * 195))

		table.insert(rootChildren, ui.scroll({
			key = "providers-scroll",
			flexGrow = 1,
			gap = 8,
			align = "stretch",
		}, cards))
	end

	return ui.column({
		key = "root",
		height = targetHeight,
		padding = 14,
		gap = 10,
		flexGrow = 1,
		align = "stretch",
	}, rootChildren)
end

local function render()
	local ok, result = pcall(buildTree)
	if ok then
		panel.render(result)
		return
	end
	panel.render(ui.column({
		key = "error-root",
		height = 200,
		padding = 14,
		gap = 8,
		flexGrow = 1,
		align = "stretch",
	}, {
		ui.label({
			text = "AI Token Usage panel error",
			fontSize = 14,
			fontWeight = "bold",
			color = "error",
		}),
		ui.label({
			text = tostring(result),
			fontSize = 12,
			color = "on_surface",
			maxLines = 6,
		}),
	}))
end

-- ---------------------------------------------------------------------------
-- Wiring & Hooks
-- ---------------------------------------------------------------------------

noctalia.state.watch("usage_data", function()
	if isPanelOpen then
		render()
	end
end)

noctalia.state.watch("is_syncing", function()
	if isPanelOpen then
		render()
	end
end)

function onOpen(_context)
	isPanelOpen = true
	render()
end

function onClose()
	isPanelOpen = false
end

function onConfigChanged()
	if isPanelOpen then
		render()
	end
end

function onIpc(event: string, _payload: string?)
	if event == "refresh" then
		triggerRefresh()
	end
end
