-- Inspect Pi CLI availability, version, models, commands/skills, and MCP servers.
local bcn <const> = require "bcn"
local process <const> = require "bcn.process"
local errors <const> = require "errors"
local transport <const> = require "transport"
local values <const> = require "values"

local inspection <const> = {}

local EMPTY <const> = values.EMPTY
local DEFAULT_INSPECT_TIMEOUT_MS <const> = 60000
local CLOSE_TIMEOUT_MS <const> = 5000

local VERSION_ARGS <const> = { "--version" }
local RPC_ARGS <const> = { "--mode", "rpc", "--no-session", "--approve" }
local MCP_LIST_ARGS <const> = { "mcp", "list", "--json" }

local THINKING_LEVELS <const> = { "off", "minimal", "low", "medium", "high", "xhigh", "max" }

local function remaining_ms(deadline)
	local rem <const> = deadline - bcn.monotonic_ms()
	if rem <= 0 then
		error(errors.timeout("Pi inspection timed out"), 0)
	end
	return rem
end

local function cli_error(label, res)
	local detail = bcn.text.trim(res.stderr or "")
	if detail == "" then
		detail = bcn.text.trim(res.stdout or "")
	end
	if detail ~= "" then
		return detail
	end
	return label .. " exited with status " .. tostring(res.code)
end

local function run_cli(workspace, args, deadline)
	local ok, res = pcall(process.run, {
		command = "pi",
		args = args,
		dir = workspace,
		env = EMPTY,
		timeout_ms = remaining_ms(deadline),
	})
	if not ok then
		error(errors.os_error(errors.message(res), errors.io_code(res)), 0)
	end
	return res
end

local function model_efforts(model)
	if values.opt(model.reasoning) ~= true then
		return bcn.json.array({ "off" })
	end
	local level_map = values.opt(model.thinkingLevelMap)
	local has_map = type(level_map) == "table"
	local out = table.create(#THINKING_LEVELS, 0)
	for i = 1, #THINKING_LEVELS do
		local level = THINKING_LEVELS[i]
		local raw = has_map and level_map[level] or nil
		if level == "xhigh" or level == "max" then
			if raw ~= nil and raw ~= bcn.json.null then
				out[#out + 1] = level
			end
		else
			if raw ~= bcn.json.null then
				out[#out + 1] = level
			end
		end
	end
	return bcn.json.array(out)
end

local function parse_models(data)
	local raw = type(data) == "table" and values.opt(data.models) or nil
	if type(raw) ~= "table" then
		return bcn.json.array({})
	end
	local n <const> = #raw
	local seen = table.create(0, n)
	local out = table.create(n, 0)
	for i = 1, n do
		local item = raw[i]
		if type(item) == "table" then
			local id = values.format_model(item.provider, item.id)
			if id ~= nil and not seen[id] then
				seen[id] = true
				local name = values.nonempty_string(values.opt(item.name)) or id
				out[#out + 1] = {
					id = id,
					name = name,
					efforts = model_efforts(item),
				}
			end
		end
	end
	return bcn.json.array(out)
end

local function parse_commands(data)
	local raw = type(data) == "table" and values.opt(data.commands) or nil
	if type(raw) ~= "table" then
		return bcn.json.array({})
	end
	local n <const> = #raw
	local seen = table.create(0, n)
	local out = table.create(n, 0)
	for i = 1, n do
		local item = raw[i]
		if type(item) == "table" then
			local name = values.nonempty_string(values.opt(item.name))
			if name ~= nil and not seen[name] then
				seen[name] = true
				local info = values.opt(item.sourceInfo)
				local scope = type(info) == "table" and values.nonempty_string(values.opt(info.scope)) or nil
				local source = "system"
				if scope == "project" then
					source = "workspace"
				elseif scope == "user" then
					source = "personal"
				end
				out[#out + 1] = {
					name = name,
					description = values.nonempty_string(values.opt(item.description)) or "",
					source = source,
				}
			end
		end
	end
	return bcn.json.array(out)
end

local function run_rpc(workspace, deadline)
	local proc = transport.start({
		args = RPC_ARGS,
		cwd = workspace,
		env = EMPTY,
		timeout_ms = remaining_ms(deadline),
	})
	local ok, result = pcall(function()
		local models_data = proc:request({ type = "get_available_models" }, remaining_ms(deadline))
		local commands_data = proc:request({ type = "get_commands" }, remaining_ms(deadline))
		return {
			models = parse_models(models_data),
			skills = parse_commands(commands_data),
		}
	end)
	local close_budget = math.min(CLOSE_TIMEOUT_MS, math.max(0, deadline - bcn.monotonic_ms()))
	pcall(proc.close, proc, close_budget > 0 and close_budget or CLOSE_TIMEOUT_MS)
	if not ok then
		error(result, 0)
	end
	return result
end

local function parse_mcp_tools(raw_tools)
	if type(raw_tools) ~= "table" then
		return bcn.json.array({})
	end
	local n <const> = #raw_tools
	local out = table.create(n, 0)
	for i = 1, n do
		local entry = raw_tools[i]
		if type(entry) == "string" and entry ~= "" then
			out[#out + 1] = { name = entry }
		elseif type(entry) == "table" then
			local name = values.nonempty_string(values.opt(entry.name))
			if name ~= nil then
				out[#out + 1] = {
					name = name,
					description = values.nonempty_string(values.opt(entry.description)),
				}
			end
		end
	end
	return bcn.json.array(out)
end

local function run_mcp(workspace, deadline)
	local res = run_cli(workspace, MCP_LIST_ARGS, deadline)
	local stdout = bcn.text.trim(res.stdout or "")
	if stdout ~= "" then
		local dec_ok, decoded = pcall(bcn.json.decode, stdout)
		if dec_ok and type(decoded) == "table" and type(values.opt(decoded.servers)) == "table" then
			local raw_servers = decoded.servers
			local n <const> = #raw_servers
			local out = table.create(n, 0)
			for i = 1, n do
				local item = raw_servers[i]
				if type(item) == "table" then
					local name = values.nonempty_string(values.opt(item.name))
					if name ~= nil then
						local state = values.nonempty_string(values.opt(item.state))
						local enabled = values.opt(item.enabled)
						local connection = nil
						local auth = nil
						if state == "connected" then
							connection = "connected"
						elseif state == "disabled" or enabled == false then
							connection = "disabled"
						elseif state == "needs-auth" then
							auth = "signed_out"
						else
							connection = {
								kind = "failed",
								reason = values.nonempty_string(values.opt(item.error)) or state or "failed",
							}
						end
						out[#out + 1] = {
							name = name,
							connection = connection,
							auth = auth,
							tools = parse_mcp_tools(values.opt(item.tools)),
						}
					end
				end
			end
			return bcn.json.array(out)
		end
	end
	if res.code ~= 0 then
		error(errors.os_error(cli_error("pi mcp list", res)), 0)
	end
	return bcn.json.array({})
end

function inspection.inspect(workspace, timeout_ms)
	local budget <const> = values.clamp_timeout_ms(timeout_ms, DEFAULT_INSPECT_TIMEOUT_MS)
	local deadline <const> = bcn.monotonic_ms() + budget

	local ok_ver, ver_res = pcall(run_cli, workspace, VERSION_ARGS, deadline)
	if not ok_ver then
		return {
			available = false,
			version = nil,
			models = bcn.json.array({}),
			skills = bcn.json.array({}),
			mcp_servers = bcn.json.array({}),
			error = errors.message(ver_res),
		}
	end
	if ver_res.code ~= 0 then
		return {
			available = false,
			version = nil,
			models = bcn.json.array({}),
			skills = bcn.json.array({}),
			mcp_servers = bcn.json.array({}),
			error = cli_error("pi --version", ver_res),
		}
	end
	local version = values.nonempty_string(bcn.text.trim(ver_res.stdout or ""))

	local pending = 2
	local waiter = nil
	local rpc_ok, rpc_res
	local mcp_ok, mcp_res

	local function on_done()
		pending = pending - 1
		if pending == 0 and waiter ~= nil then
			local co <const> = waiter
			waiter = nil
			bcn.wakeup(co)
		end
	end

	bcn.fork(function()
		rpc_ok, rpc_res = pcall(run_rpc, workspace, deadline)
		on_done()
	end)
	bcn.fork(function()
		mcp_ok, mcp_res = pcall(run_mcp, workspace, deadline)
		on_done()
	end)
	while pending > 0 do
		waiter = coroutine.running()
		bcn.wait(waiter)
	end

	local err_msg = nil
	if not rpc_ok and not mcp_ok then
		err_msg = errors.message(rpc_res) .. "; " .. errors.message(mcp_res)
	elseif not rpc_ok then
		err_msg = errors.message(rpc_res)
	elseif not mcp_ok then
		err_msg = errors.message(mcp_res)
	end

	return {
		available = true,
		version = version,
		models = rpc_ok and rpc_res.models or bcn.json.array({}),
		skills = rpc_ok and rpc_res.skills or bcn.json.array({}),
		mcp_servers = mcp_ok and mcp_res or bcn.json.array({}),
		error = err_msg,
	}
end

return inspection
