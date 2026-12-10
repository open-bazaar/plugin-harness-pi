-- Project Pi RPC session events into Bazaar Compute Harness turn events.
local bcn <const> = require "bcn"
local values <const> = require "values"

local events <const> = {}

local USAGE_KEYS <const> = {
	{ field = "input_tokens", key = "input" },
	{ field = "cached_input_tokens", key = "cacheRead" },
	{ field = "cache_write_input_tokens", key = "cacheWrite" },
	{ field = "output_tokens", key = "output" },
	{ field = "reasoning_output_tokens", key = "reasoning" },
}

local function extract_result_text(result)
	local v = values.opt(result)
	if type(v) == "string" then
		return v
	end
	if type(v) ~= "table" then
		return nil
	end
	local blocks = bcn.json.is_array(v) and v or values.opt(v.content)
	if type(blocks) ~= "table" or not bcn.json.is_array(blocks) then
		return nil
	end
	local n <const> = #blocks
	local parts = table.create(n, 0)
	for i = 1, n do
		local block = blocks[i]
		if type(block) == "table" and values.opt(block.type) == "text" then
			local txt = values.opt(block.text)
			if type(txt) == "string" then
				parts[#parts + 1] = txt
			end
		end
	end
	if #parts > 0 then
		return table.concat(parts, "\n")
	end
	return nil
end

local function parse_mcp_name(name, result)
	local details = type(result) == "table" and values.opt(result.details) or nil
	if type(details) == "table" then
		local server = values.nonempty_string(values.opt(details.server))
		local tool = values.nonempty_string(values.opt(details.tool))
		if server ~= nil and tool ~= nil then
			return server, tool
		end
	end
	if values.starts_with(name, "mcp__") then
		local rest = name:sub(6)
		local sep = rest:find("__", 1, true)
		local server = sep ~= nil and rest:sub(1, sep - 1) or rest
		local tool = sep ~= nil and rest:sub(sep + 2) or ""
		if server ~= "" then
			return server, tool
		end
	end
	return nil, nil
end

local function build_detail(name, args, result, workspace)
	local inp = values.opt(args)
	local has_inp = type(inp) == "table"
	if (name == "bash" or name == "powershell") and has_inp and type(values.opt(inp.command)) == "string" then
		local structured = type(result) == "table" and values.opt(result.structuredContent) or nil
		local output = nil
		local exit_code = nil
		if type(structured) == "table" then
			local out = values.opt(structured.output)
			if type(out) == "string" then
				output = out
			end
			local code = values.opt(structured.exit_code)
			if values.is_int(code) then
				exit_code = code
			end
		end
		if output == nil then
			output = extract_result_text(result)
		end
		return {
			kind = "command",
			command = inp.command,
			cwd = workspace,
			exit_code = exit_code,
			output = output,
		}
	end
	if name == "read" and has_inp and type(values.opt(inp.path)) == "string" then
		return {
			kind = "file",
			action = "read",
			path = inp.path,
		}
	end
	if (name == "write" or name == "edit") and has_inp and type(values.opt(inp.path)) == "string" then
		local change_kind = name == "write" and "add" or "update"
		return {
			kind = "change",
			changes = bcn.json.array({ { path = inp.path, kind = change_kind } }),
		}
	end
	local server, tool = parse_mcp_name(name, result)
	if server ~= nil then
		return {
			kind = "mcp",
			server = server,
			tool = tool,
			arguments = bcn.json.strip_nulls(inp),
			result = extract_result_text(result),
		}
	end
	return {
		kind = "other",
		name = name,
		input = bcn.json.strip_nulls(inp),
		output = bcn.json.strip_nulls(values.opt(result)),
	}
end

local Usage <const> = {}
Usage.__index = Usage

function events.new_usage()
	return setmetatable({
		totals = {},
		context_window = nil,
		total_cost_usd = nil,
	}, Usage)
end

function Usage:account(raw)
	if type(raw) ~= "table" then
		return nil
	end
	local last = table.create(0, 6)
	local summed = 0
	local has_any = false
	for i = 1, #USAGE_KEYS do
		local spec = USAGE_KEYS[i]
		local val = values.opt(raw[spec.key])
		if values.is_int(val) then
			last[spec.field] = val
			self.totals[spec.field] = (self.totals[spec.field] or 0) + val
			has_any = true
			if spec.field ~= "reasoning_output_tokens" then
				summed = summed + val
			end
		end
	end
	local total_tokens = values.opt(raw.totalTokens)
	if values.is_int(total_tokens) then
		last.total_tokens = total_tokens
		self.totals.total_tokens = (self.totals.total_tokens or 0) + total_tokens
		has_any = true
	elseif has_any then
		last.total_tokens = summed
		self.totals.total_tokens = (self.totals.total_tokens or 0) + summed
	end
	local cost_obj = values.opt(raw.cost)
	local cost_total = type(cost_obj) == "table" and values.opt(cost_obj.total) or nil
	if values.is_number(cost_total) then
		self.total_cost_usd = (self.total_cost_usd or 0.0) + cost_total
	end
	if not has_any and self.total_cost_usd == nil then
		return nil
	end
	return {
		type = "usage.updated",
		total = values.copy_shallow(self.totals),
		last = last,
		model_context_window = self.context_window,
		cost_usd = self.total_cost_usd,
	}
end

local TurnEvents <const> = {}
TurnEvents.__index = TurnEvents

function events.new_turn_events(usage, workspace)
	return setmetatable({
		usage = usage,
		workspace = values.nonempty_string(workspace),
		tools = {}, -- toolCallId -> { name, args, started_at_ms }
		compaction_seq = 0,
		last_model = nil,
		last_stop_reason = nil,
		last_error_message = nil,
	}, TurnEvents)
end

function TurnEvents:note_model(model)
	self.last_model = values.nonempty_string(model)
end

function TurnEvents:observe_assistant_outcome(msg)
	local stop_reason = values.nonempty_string(values.opt(msg.stopReason))
	if stop_reason ~= nil then
		self.last_stop_reason = stop_reason
	end
	local err_msg = values.nonempty_string(values.opt(msg.errorMessage))
	if err_msg ~= nil then
		self.last_error_message = err_msg
	end
end

-- handle projects a native Pi RPC event into 0, 1, or 2 Harness event payloads
-- via multi-return so hot token deltas avoid allocating a wrapper table.
function TurnEvents:handle(event)
	local kind = values.opt(event.type)
	if kind == "message_update" then
		local ame = values.opt(event.assistantMessageEvent)
		if type(ame) ~= "table" then
			return nil
		end
		local ame_type = values.opt(ame.type)
		local delta = values.opt(ame.delta)
		if type(delta) ~= "string" or delta == "" then
			return nil
		end
		if ame_type == "text_delta" then
			return {
				type = "content.delta",
				kind = "agent_message",
				text = delta,
			}
		end
		if ame_type == "thinking_delta" then
			return {
				type = "content.delta",
				kind = "reasoning_text",
				text = delta,
			}
		end
		return nil
	end
	if kind == "message_start" then
		local msg = values.opt(event.message)
		if type(msg) == "table" and values.opt(msg.role) == "assistant" then
			local model = values.format_model(msg.provider, msg.model)
			if model ~= nil and model ~= self.last_model then
				self.last_model = model
				return { type = "model.updated", model = model }
			end
		end
		return nil
	end
	if kind == "message_end" then
		local msg = values.opt(event.message)
		if type(msg) ~= "table" or values.opt(msg.role) ~= "assistant" then
			return nil
		end
		self:observe_assistant_outcome(msg)
		local ev1 = nil
		local model = values.format_model(msg.provider, msg.model)
		if model ~= nil and model ~= self.last_model then
			self.last_model = model
			ev1 = { type = "model.updated", model = model }
		end
		local ev2 = self.usage:account(values.opt(msg.usage))
		if ev1 ~= nil then
			return ev1, ev2
		end
		return ev2
	end
	if kind == "tool_execution_start" then
		local call_id = values.nonempty_string(values.opt(event.toolCallId))
		if call_id == nil then
			return nil
		end
		local name = values.nonempty_string(values.opt(event.toolName)) or "tool"
		local args = values.opt(event.args)
		self.tools[call_id] = {
			name = name,
			args = args,
			started_at_ms = bcn.monotonic_ms(),
		}
		return {
			type = "tool.started",
			call = {
				call_id = call_id,
				name = name,
				detail = build_detail(name, args, nil, self.workspace),
			},
		}
	end
	if kind == "tool_execution_end" then
		local call_id = values.nonempty_string(values.opt(event.toolCallId))
		if call_id == nil then
			return nil
		end
		local rec = self.tools[call_id]
		self.tools[call_id] = nil
		local name = values.nonempty_string(values.opt(event.toolName)) or (rec ~= nil and rec.name) or "tool"
		local args = rec ~= nil and rec.args or nil
		local duration_ms = nil
		local raw_dur = values.opt(event.durationMs)
		if values.is_number(raw_dur) then
			duration_ms = math.max(0, math.floor(raw_dur + 0.5))
		elseif rec ~= nil then
			duration_ms = math.max(0, bcn.monotonic_ms() - rec.started_at_ms)
		end
		local result = values.opt(event.result)
		local call = {
			call_id = call_id,
			name = name,
			duration_ms = duration_ms,
			detail = build_detail(name, args, result, self.workspace),
		}
		if values.opt(event.isError) == true then
			return {
				type = "tool.failed",
				call = call,
				error_message = extract_result_text(result) or "Tool execution failed",
			}
		end
		return {
			type = "tool.completed",
			call = call,
		}
	end
	if kind == "compaction_start" then
		self.compaction_seq = self.compaction_seq + 1
		return {
			type = "context.compaction.started",
			compaction_id = "compaction-" .. tostring(self.compaction_seq),
		}
	end
	if kind == "compaction_end" then
		local seq = self.compaction_seq > 0 and self.compaction_seq or 1
		return {
			type = "context.compaction.completed",
			compaction_id = "compaction-" .. tostring(seq),
		}
	end
	if kind == "agent_end" then
		if self.last_stop_reason == nil then
			local msgs = values.opt(event.messages)
			if type(msgs) == "table" and bcn.json.is_array(msgs) then
				for i = #msgs, 1, -1 do
					local msg = msgs[i]
					if type(msg) == "table" and values.opt(msg.role) == "assistant" then
						self:observe_assistant_outcome(msg)
						break
					end
				end
			end
		end
		return nil
	end
	return nil
end

return events
