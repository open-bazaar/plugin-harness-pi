-- Map Pi RPC extension_ui_request dialogs to Bazaar Compute ApprovalRequest payloads.
local bcn <const> = require "bcn"
local values <const> = require "values"

local approval <const> = {}

local MAX_APPROVAL_DETAIL <const> = 4000

local function trimmed_string(value)
	local s = values.nonempty_string(values.opt(value))
	if s == nil then
		return nil
	end
	local trimmed = bcn.text.trim(s)
	return trimmed ~= "" and trimmed or nil
end

local function collect_options(raw)
	if type(raw) ~= "table" or not bcn.json.is_array(raw) then
		return {}
	end
	local n <const> = #raw
	local out = table.create(n, 0)
	for i = 1, n do
		local item = values.opt(raw[i])
		if type(item) == "string" then
			out[#out + 1] = item
		end
	end
	return out
end

function approval.build_request(packet, session_id, turn_id)
	local id = values.nonempty_string(values.opt(packet.id))
	local method = values.nonempty_string(values.opt(packet.method))
	if id == nil or (method ~= "confirm" and method ~= "select") then
		return nil, nil
	end
	local title = trimmed_string(packet.title)
	local action = title or ("extension_" .. method)
	local details = { method = method }
	if title ~= nil then
		details.title = values.truncate_chars(title, MAX_APPROVAL_DETAIL, "…")
	end
	local options = nil
	if method == "confirm" then
		local message = trimmed_string(packet.message)
		if message ~= nil then
			details.reason = values.truncate_chars(message, MAX_APPROVAL_DETAIL, "…")
		end
	else
		options = collect_options(packet.options)
		if #options > 0 then
			details.options = bcn.json.array(options)
		end
	end
	return {
		request_id = id,
		session_id = session_id,
		turn_id = turn_id,
		action = action,
		details = details,
		allowed_scopes = bcn.json.array({ "once" }),
		created_at_ms = bcn.now(),
	}, options
end

function approval.build_response(packet, decision, options)
	local id = values.nonempty_string(values.opt(packet.id))
	local method = values.nonempty_string(values.opt(packet.method))
	local approved = type(decision) == "table" and values.opt(decision.decision) == "approved"
	if method == "confirm" then
		return {
			type = "extension_ui_response",
			id = id,
			confirmed = approved,
		}
	end
	if method == "select" then
		if approved and type(options) == "table" and #options > 0 then
			return {
				type = "extension_ui_response",
				id = id,
				value = options[1],
			}
		end
		return {
			type = "extension_ui_response",
			id = id,
			cancelled = true,
		}
	end
	return {
		type = "extension_ui_response",
		id = id,
		cancelled = true,
	}
end

return approval
