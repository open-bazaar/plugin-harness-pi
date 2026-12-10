-- Shared value helpers for the Pi harness plugin, handling bcn.json.null cleanly.
local bcn <const> = require "bcn"

local values <const> = {}

local DEFAULT_TIMEOUT_MS <const> = 600000
local SLASH_BYTE <const> = 47

-- EMPTY is a shared read-only empty table for defaulting missing objects without
-- allocating. Never write into it.
values.EMPTY = {}

function values.opt(v)
	if v == nil or v == bcn.json.null then
		return nil
	end
	return v
end

function values.nonempty_string(v)
	if type(v) == "string" and v ~= "" then
		return v
	end
	return nil
end

function values.is_int(v)
	return type(v) == "number" and math.type(v) == "integer"
end

function values.is_number(v)
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

function values.starts_with(s, prefix)
	if type(s) ~= "string" then
		return false
	end
	local n = #prefix
	if n == 0 then
		return true
	end
	return #s >= n and s:byte(1) == prefix:byte(1) and s:sub(1, n) == prefix
end

function values.copy_shallow(t)
	local out = {}
	if t ~= nil then
		for k, v in pairs(t) do
			out[k] = v
		end
	end
	return out
end

function values.clamp_timeout_ms(timeout_ms, default_ms)
	local ms = tonumber(timeout_ms)
	if ms == nil or ms ~= ms or ms == math.huge then
		ms = default_ms or DEFAULT_TIMEOUT_MS
	end
	if ms < 0 then
		ms = 0
	end
	local max_ms = bcn.timer_max_delay_ms
	if ms > max_ms then
		ms = max_ms
	end
	return math.floor(ms)
end

function values.truncate_chars(s, max_chars, suffix)
	if type(s) ~= "string" or max_chars <= 0 then
		return ""
	end
	if #s <= max_chars then
		return s
	end
	local len = utf8.len(s)
	if len == nil then
		return s:sub(1, max_chars - 1) .. (suffix or "…")
	end
	if len <= max_chars then
		return s
	end
	local cut = utf8.offset(s, max_chars)
	if cut == nil then
		return s
	end
	return s:sub(1, cut - 1) .. (suffix or "…")
end

function values.format_model(provider, id)
	local model_id = values.nonempty_string(values.opt(id))
	if model_id == nil then
		return nil
	end
	local prov = values.nonempty_string(values.opt(provider))
	if prov ~= nil then
		local plen <const> = #prov
		if #model_id > plen and model_id:byte(plen + 1) == SLASH_BYTE and values.starts_with(model_id, prov) then
			return model_id
		end
		return prov .. "/" .. model_id
	end
	return model_id
end

return values
