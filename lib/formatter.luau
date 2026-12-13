--!nonstrict

local Formatter = {}

function Formatter.clamp01(value: number?): number
	if type(value) ~= "number" then
		return 0
	end
	if value < 0 then
		return 0
	end
	if value > 1 then
		return 1
	end
	return value
end

function Formatter.formatTokens(count: number?): string
	if type(count) ~= "number" or count <= 0 then
		return "0"
	end
	local n = math.floor(count + 0.5)
	if n >= 1000000000 then
		return string.format("%.2fB", n / 1000000000)
	elseif n >= 1000000 then
		return string.format("%.2fM", n / 1000000)
	elseif n >= 10000 then
		return string.format("%.1fK", n / 1000)
	elseif n >= 1000 then
		return string.format("%.2fK", n / 1000)
	end
	return tostring(n)
end

function Formatter.formatCurrency(amount: number?): string
	if type(amount) ~= "number" then
		return "$0.00"
	end
	if amount < 0 then
		return string.format("-$%.2f", math.abs(amount))
	end
	if amount > 0 and amount < 0.01 then
		return string.format("$%.4f", amount)
	end
	return string.format("$%.2f", amount)
end

function Formatter.formatPercent(ratio: number?): string
	local clamped = Formatter.clamp01(ratio)
	return string.format("%d%%", math.floor(clamped * 100 + 0.5))
end

function Formatter.formatRelativeTime(ts: number?): string
	if type(ts) ~= "number" or ts <= 0 then
		return "Never"
	end
	local diff = os.time() - ts
	if diff < 0 then
		diff = 0
	end
	if diff < 10 then
		return "Just now"
	elseif diff < 60 then
		return string.format("%ds ago", diff)
	elseif diff < 3600 then
		return string.format("%dm ago", math.floor(diff / 60))
	elseif diff < 86400 then
		return string.format("%dh ago", math.floor(diff / 3600))
	end
	return string.format("%dd ago", math.floor(diff / 86400))
end

function Formatter.formatClockTime(ts: number?): string
	if type(ts) ~= "number" or ts <= 0 then
		return "--:--:--"
	end
	return os.date("%H:%M:%S", ts)
end

function Formatter.truncate(text: string?, maxLen: number): string
	if type(text) ~= "string" then
		return ""
	end
	if #text <= maxLen then
		return text
	end
	if maxLen <= 3 then
		return string.sub(text, 1, maxLen)
	end
	return string.sub(text, 1, maxLen - 3) .. "..."
end

return Formatter
