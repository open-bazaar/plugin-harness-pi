-- Implement the public Harness contract backed by the installed Pi CLI (RPC mode).
local bcn <const> = require "bcn"
local fs <const> = require "bcn.fs"
local approval <const> = require "approval"
local errors <const> = require "errors"
local events <const> = require "events"
local source_mod <const> = require "source"
local transport <const> = require "transport"
local values <const> = require "values"

local runtime_mod <const> = {}

local EMPTY <const> = values.EMPTY
local DEFAULT_STARTUP_TIMEOUT_S <const> = 60
local DEFAULT_SHUTDOWN_TIMEOUT_S <const> = 5
local DEFAULT_TURN_TIMEOUT_MS <const> = 600000
local DEFAULT_RECONCILE_TIMEOUT_MS <const> = 60000
local FORCE_CLOSE_WAIT_MS <const> = 500

local STARTED_PAYLOAD <const> = { type = "started", event_name = "prompt" }

local WATCH_CANDIDATES <const> = {
	"AGENTS.override.md",
	"AGENTS.md",
	"CLAUDE.md",
	"~/.pi/agent/AGENTS.override.md",
	"~/.pi/agent/AGENTS.md",
	"~/.pi/agent/CLAUDE.md",
}

local function resolve_watch_path(workspace, candidate)
	if values.starts_with(candidate, "~/") then
		return candidate
	end
	local ws_base = values.nonempty_string(workspace)
	if ws_base == nil then
		return candidate
	end
	return bcn.path.join(ws_base, candidate)
end

local function prepare_prompt(input_text, attachments)
	local base = type(input_text) == "string" and input_text or ""
	if type(attachments) ~= "table" or #attachments == 0 then
		return base, nil
	end
	local count <const> = #attachments
	local images = table.create(count, 0)
	local notes = table.create(count, 0)
	for i = 1, count do
		local att = attachments[i]
		if type(att) == "table" then
			local path = values.nonempty_string(values.opt(att.path))
			if path ~= nil then
				local mime = values.nonempty_string(values.opt(att.media_type))
				if mime == nil then
					local guessed = bcn.mime.type(path)
					if guessed ~= "" then
						mime = guessed
					end
				end
				if mime ~= nil and values.starts_with(mime, "image/") then
					local data = fs.read(path)
					images[#images + 1] = {
						type = "image",
						mimeType = mime,
						data = bcn.base64.encode(data, "standard"),
					}
				else
					notes[#notes + 1] = "Attached file: " .. path
				end
			end
		end
	end
	local message = base
	if #notes > 0 then
		local extra = table.concat(notes, "\n")
		message = base ~= "" and (base .. "\n\n" .. extra) or extra
	end
	return message, #images > 0 and bcn.json.array(images) or nil
end

local Turn <const> = {}
Turn.__index = Turn

local function new_turn(connection, turn, stream_id, timeout_ms)
	local turn_events = events.new_turn_events(connection.usage, connection.workspace)
	if connection.model ~= nil then
		turn_events:note_model(connection.model)
	end
	return setmetatable({
		connection = connection,
		id = turn.id,
		session_id = turn.session_id,
		stream_id = stream_id,
		timeout_ms = timeout_ms,
		events = turn_events,
		attached = false,
		buffered = {},
		eof_sent = false,
		finished = false,
		cancel_requested = false,
	}, Turn)
end

function Turn:send_raw(event)
	bcn.send(self.connection.owner.agent_address, "turn_event", self.stream_id, event)
end

function Turn:build_event(payload, event_name)
	return {
		session_id = self.connection.session.id,
		provider_session_id = self.connection.session.provider_thread_id,
		turn_id = self.id,
		provider = "pi",
		provider_event = event_name,
		occurred_at_ms = bcn.now(),
		payload = payload,
	}
end

function Turn:emit(payload, event_name)
	local ev = self:build_event(payload, event_name)
	if self.attached then
		self:send_raw(ev)
	else
		self.buffered[#self.buffered + 1] = ev
	end
end

function Turn:attach(model)
	self:send_raw(self:build_event(STARTED_PAYLOAD, "prompt"))
	if model ~= nil then
		self.events:note_model(model)
		self:send_raw(self:build_event({ type = "model.updated", model = model }, "prompt"))
	end
	self.attached = true
	if #self.buffered > 0 then
		local buf = self.buffered
		self.buffered = {}
		for i = 1, #buf do
			self:send_raw(buf[i])
		end
	end
	if self.finished and not self.eof_sent then
		self.eof_sent = true
		self:send_raw(nil)
	end
end

function Turn:clear_owner()
	if self.connection.turn == self then
		self.connection.turn = nil
		if self.connection.source ~= nil then
			self.connection.source:set_turn_id(nil)
		end
	end
end

function Turn:finish(payload, event_name)
	if self.finished then
		return
	end
	self.finished = true
	self:clear_owner()
	self:emit(payload, event_name)
	if self.attached and not self.eof_sent then
		self.eof_sent = true
		self:send_raw(nil)
	end
end

function Turn:close()
	self.cancel_requested = true
	if not self.finished then
		self.finished = true
		self:clear_owner()
	end
	if not self.eof_sent then
		self.eof_sent = true
		self:send_raw(nil)
	end
end

local PiHarness <const> = {}
PiHarness.__index = PiHarness

function runtime_mod.new(input, options)
	options = options or EMPTY
	local startup_sec = tonumber(input.startup_timeout) or DEFAULT_STARTUP_TIMEOUT_S
	local shutdown_sec = tonumber(input.shutdown_timeout) or DEFAULT_SHUTDOWN_TIMEOUT_S
	return setmetatable({
		input = input,
		agent_address = ".agent." .. input.agent_id,
		startup_timeout_ms = values.clamp_timeout_ms(startup_sec * 1000, DEFAULT_STARTUP_TIMEOUT_S * 1000),
		shutdown_timeout_ms = values.clamp_timeout_ms(shutdown_sec * 1000, DEFAULT_SHUTDOWN_TIMEOUT_S * 1000),
		model = values.nonempty_string(values.opt(options.model)),
		effort = values.nonempty_string(values.opt(options.effort)),
		api_key = values.nonempty_string(values.opt(options.api_key)),
		sessions = {}, -- session_id -> SessionInput
		connections = {}, -- session_id -> connection
		closing = {}, -- list of closing PiProcess handles
		stopping = false,
	}, PiHarness)
end

function PiHarness:stop_watch(connection)
	if connection == nil then
		return
	end
	connection.watch_stopped = true
	local watcher = connection.watcher
	connection.watcher = nil
	if watcher ~= nil then
		pcall(watcher.close, watcher)
	end
end

function PiHarness:start_watch(session_id, connection)
	local workspace = values.opt(connection.workspace)
	local paths = table.create(#WATCH_CANDIDATES, 0)
	for i = 1, #WATCH_CANDIDATES do
		paths[i] = resolve_watch_path(workspace, WATCH_CANDIDATES[i])
	end
	local ok, watcher = pcall(fs.watch, paths)
	if not ok or watcher == nil then
		return
	end
	if connection.watch_stopped or self.stopping then
		pcall(watcher.close, watcher)
		return
	end
	connection.watcher = watcher
	bcn.fork(function()
		while not connection.watch_stopped and not self.stopping do
			local next_ok, path, kind = pcall(watcher.next, watcher)
			if not next_ok or path == nil then
				break
			end
			if kind ~= "error" and not connection.watch_stopped and not self.stopping then
				bcn.send(self.agent_address, "harness_expire", session_id)
			end
		end
		pcall(watcher.close, watcher)
	end)
end

function PiHarness:prune_closing()
	local n <const> = #self.closing
	local kept = table.create(n, 0)
	for i = 1, n do
		local proc = self.closing[i]
		if not proc.close_done then
			kept[#kept + 1] = proc
		end
	end
	self.closing = kept
end

function PiHarness:close_connection(connection, timeout_ms)
	if connection == nil then
		return nil
	end
	self:stop_watch(connection)
	if connection.turn ~= nil then
		connection.turn:close()
	end
	local proc = connection.process
	if proc ~= nil then
		self.closing[#self.closing + 1] = proc
		proc:close(timeout_ms, false)
	end
	return proc
end

function PiHarness:handle_event(connection, event)
	local kind = values.opt(event.type)
	if kind == "extension_error" then
		bcn.log.warning(
			"Pi extension error (%s/%s): %s",
			tostring(values.opt(event.extensionPath) or ""),
			tostring(values.opt(event.event) or ""),
			tostring(values.opt(event.error) or "")
		)
		return
	end
	local active = connection.turn
	if active == nil or active.finished then
		return
	end
	if kind == "agent_settled" then
		if active.cancel_requested or values.opt(event.aborted) == true or active.events.last_stop_reason == "aborted" then
			active:finish({ type = "cancelled", event_name = "agent_settled" }, "agent_settled")
		elseif active.events.last_stop_reason == "error" then
			active:finish({
				type = "failed",
				event_name = "agent_settled",
				failure = {
					reason = "execution",
					message = active.events.last_error_message or "Pi turn failed",
					needs_reconciliation = false,
				},
			}, "agent_settled")
		else
			active:finish({ type = "completed", event_name = "agent_settled" }, "agent_settled")
		end
		return
	end
	local ev1, ev2 = active.events:handle(event)
	if ev1 ~= nil then
		if ev1.type == "model.updated" then
			connection.model = ev1.model
		end
		active:emit(ev1, kind)
	end
	if ev2 ~= nil then
		active:emit(ev2, kind)
	end
end

function PiHarness:handle_ui_request(connection, packet)
	local active = connection.turn
	if active == nil or active.finished or active.cancel_requested then
		return { cancelled = true }
	end
	local req, options = approval.build_request(packet, connection.session.id, active.id)
	if req == nil then
		return { cancelled = true }
	end
	local ok, decision = pcall(bcn.call, self.agent_address, "request_approval", req, active.timeout_ms)
	if not ok then
		return { cancelled = true }
	end
	return approval.build_response(packet, decision, options)
end

function PiHarness:handle_disconnected(connection, err)
	local active = connection.turn
	if active == nil or active.finished then
		return
	end
	if active.cancel_requested then
		active:finish({ type = "cancelled", event_name = "abort" }, "abort")
		return
	end
	local is_proto = errors.is(err, "ProtocolError")
	active:finish({
		type = "failed",
		event_name = "disconnect",
		failure = {
			reason = is_proto and "protocol" or "connection_lost",
			message = errors.message(err),
			needs_reconciliation = not is_proto,
		},
	}, "disconnect")
end

function PiHarness:build_args(request, provider_thread_id)
	local args = { "--mode", "rpc", "--session-id", provider_thread_id, "--approve" }
	local instructions = values.opt(request.instructions)
	if type(instructions) == "table" and #instructions > 0 then
		local prompt = table.concat(instructions, "\n\n")
		if prompt ~= "" then
			args[#args + 1] = "--append-system-prompt"
			args[#args + 1] = prompt
		end
	end
	if self.model ~= nil then
		args[#args + 1] = "--model"
		args[#args + 1] = self.model
	end
	if self.effort ~= nil then
		args[#args + 1] = "--thinking"
		args[#args + 1] = self.effort
	end
	if self.api_key ~= nil then
		args[#args + 1] = "--api-key"
		args[#args + 1] = self.api_key
	end
	return args
end

function PiHarness:open_connection(request, provider_thread_id, timeout_ms)
	local budget = math.min(values.clamp_timeout_ms(timeout_ms, self.startup_timeout_ms), self.startup_timeout_ms)
	local deadline = bcn.monotonic_ms() + budget
	local function remaining()
		local rem = deadline - bcn.monotonic_ms()
		if rem <= 0 then
			error(errors.timeout("Pi session startup timed out"), 0)
		end
		return rem
	end

	local session = {
		id = request.id,
		provider_thread_id = provider_thread_id,
	}
	local src = source_mod.new({
		agent_id = self.input.agent_id,
		harness = "pi",
		session_id = request.id,
		provider_session_id = provider_thread_id,
	})
	local connection = {
		owner = self,
		session = session,
		workspace = values.nonempty_string(values.opt(request.workspace)),
		source = src,
		process = nil,
		usage = events.new_usage(),
		model = nil,
		turn = nil,
		watcher = nil,
		watch_stopped = false,
	}

	local proc = transport.start({
		args = self:build_args(request, provider_thread_id),
		cwd = connection.workspace,
		env = request.environment or EMPTY,
		timeout_ms = remaining(),
		source = src,
		on_event = function(event)
			self:handle_event(connection, event)
		end,
		on_ui_request = function(packet)
			return self:handle_ui_request(connection, packet)
		end,
		on_disconnected = function(err)
			self:handle_disconnected(connection, err)
		end,
	})
	connection.process = proc

	local ok, state = pcall(proc.request, proc, { type = "get_state" }, remaining())
	if not ok then
		pcall(proc.close, proc, self.shutdown_timeout_ms)
		error(state, 0)
	end
	local model_obj = values.opt(state.model)
	if type(model_obj) == "table" then
		connection.model = values.format_model(model_obj.provider, model_obj.id)
		local ctx_window = values.opt(model_obj.contextWindow)
		if values.is_int(ctx_window) then
			connection.usage.context_window = ctx_window
		end
	end
	local actual_session_id = values.nonempty_string(values.opt(state.sessionId))
	if actual_session_id ~= nil then
		session.provider_thread_id = actual_session_id
		src:set_provider_session_id(actual_session_id)
	end

	self:start_watch(request.id, connection)
	return connection
end

function PiHarness:start_session(request, timeout_ms)
	if self.stopping then
		error("Pi runtime is not started", 0)
	end
	self.sessions[request.id] = request
	local budget = math.min(values.clamp_timeout_ms(timeout_ms, self.startup_timeout_ms), self.startup_timeout_ms)
	local close_budget = math.min(values.clamp_timeout_ms(timeout_ms, self.shutdown_timeout_ms), self.shutdown_timeout_ms)
	local previous = self.connections[request.id]
	self.connections[request.id] = nil
	if previous ~= nil then
		local proc = self:close_connection(previous, close_budget)
		if proc ~= nil then
			proc:wait_close(close_budget)
		end
	end
	self:prune_closing()

	local provider_thread_id = bcn.uuid.v7()
	local ok, conn = pcall(self.open_connection, self, request, provider_thread_id, budget)
	if not ok then
		return {
			status = "failed",
			failure = errors.failure(conn),
		}
	end
	self.connections[request.id] = conn
	return {
		status = "confirmed",
		value = {
			id = request.id,
			provider_thread_id = conn.session.provider_thread_id,
		},
		receipt = {
			provider_thread_id = conn.session.provider_thread_id,
		},
	}
end

function PiHarness:reconcile_session(session, _turn, _stream_id, _has_approval, timeout_ms)
	if self.stopping then
		error("Pi runtime is not started", 0)
	end
	local provider_thread_id = values.nonempty_string(values.opt(session.provider_thread_id))
	if provider_thread_id == nil then
		return {
			status = "failed",
			failure = {
				reason = "state_mismatch",
				message = "cannot reconcile without a provider thread",
				needs_reconciliation = false,
			},
		}
	end
	local request = self.sessions[session.id]
	if request == nil then
		return {
			status = "failed",
			failure = {
				reason = "unavailable",
				message = "No session input owns this Pi session",
				needs_reconciliation = false,
			},
		}
	end
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_RECONCILE_TIMEOUT_MS)
	local close_budget = math.min(budget, self.shutdown_timeout_ms)
	local previous = self.connections[session.id]
	self.connections[session.id] = nil
	if previous ~= nil then
		local proc = self:close_connection(previous, close_budget)
		if proc ~= nil then
			proc:wait_close(close_budget)
		end
	end
	self:prune_closing()

	local ok, conn = pcall(self.open_connection, self, request, provider_thread_id, budget)
	if not ok then
		return {
			status = "failed",
			failure = errors.failure(conn),
		}
	end
	self.connections[session.id] = conn
	return {
		status = "confirmed",
		value = {
			session = conn.session,
			has_stream = false,
		},
		receipt = {
			provider_thread_id = conn.session.provider_thread_id,
		},
	}
end

function PiHarness:start_turn(session, turn, stream_id, timeout_ms)
	if self.stopping then
		return { unavailable = true, message = "Pi runtime is not started" }
	end
	local connection = self.connections[session.id]
	if connection == nil or not connection.process:is_running() then
		return { unavailable = true, message = "Pi process is not running" }
	end
	if connection.turn ~= nil and not connection.turn.finished then
		error("Pi session already has an active turn", 0)
	end
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	local active = new_turn(connection, turn, stream_id, budget)
	local prep_ok, message, images = pcall(prepare_prompt, turn.input_text, values.opt(turn.attachments))
	if not prep_ok then
		active.attached = true
		active:finish({
			type = "failed",
			event_name = "attachment.read",
			failure = {
				reason = "execution",
				message = errors.message(message),
				needs_reconciliation = false,
			},
		}, "attachment.read")
		return { ok = true }
	end
	local cmd = {
		type = "prompt",
		message = message,
	}
	if images ~= nil then
		cmd.images = images
	end

	connection.turn = active
	if connection.source ~= nil then
		connection.source:set_turn_id(turn.id)
	end

	local ok, res = pcall(connection.process.request, connection.process, cmd, budget)
	if not ok then
		if errors.is(res, "NotSent") or errors.is_disconnected(res) then
			active:clear_owner()
			return { unavailable = true, message = errors.message(res) }
		end
		active:attach(connection.model)
		active:finish({
			type = "failed",
			event_name = "prompt",
			failure = errors.failure(res),
		}, "prompt")
		return { ok = true }
	end

	active:attach(connection.model)
	if values.nonempty_string(values.opt(res.disposition)) == "handled" then
		active:finish({ type = "completed", event_name = "prompt" }, "prompt")
	end
	return { ok = true }
end

function PiHarness:close_turn(session_id, stream_id)
	local connection = self.connections[session_id]
	if connection == nil then
		return
	end
	local active = connection.turn
	if active == nil then
		return
	end
	if stream_id ~= nil and active.stream_id ~= stream_id then
		return
	end
	active.cancel_requested = true
	if not active.finished and connection.process:is_running() then
		pcall(connection.process.send, connection.process, { type = "clear_queue" })
		pcall(connection.process.send, connection.process, { type = "abort" })
	end
	active:close()
end

function PiHarness:steer_turn(session, turn, input_text, timeout_ms)
	if self.stopping then
		return false
	end
	local connection = self.connections[session.id]
	if connection == nil or not connection.process:is_running() then
		return false
	end
	local active = connection.turn
	if active == nil or active.finished or active.id ~= turn.id then
		return false
	end
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	local ok, data = pcall(connection.process.request, connection.process, {
		type = "steer",
		message = input_text,
	}, budget)
	if not ok then
		return false
	end
	local disp = values.nonempty_string(values.opt(data.disposition))
	return disp == "queued" or disp == "handled" or disp == nil
end

function PiHarness:has_background_job()
	return false
end

function PiHarness:stop_session(session, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, self.shutdown_timeout_ms)
	self.sessions[session.id] = nil
	local connection = self.connections[session.id]
	self.connections[session.id] = nil
	if connection ~= nil then
		local proc = self:close_connection(connection, budget)
		if proc ~= nil then
			proc:wait_close(budget)
		end
	end
	self:prune_closing()
	return {
		status = "confirmed",
		value = session,
	}
end

function PiHarness:read_quota()
	return nil
end

function PiHarness:close()
	self.stopping = true
	local connections = self.connections
	self.connections = {}
	self.sessions = {}
	for _, connection in pairs(connections) do
		self:close_connection(connection, self.shutdown_timeout_ms)
	end
	local deadline = bcn.monotonic_ms() + self.shutdown_timeout_ms
	for i = 1, #self.closing do
		local proc = self.closing[i]
		local rem = deadline - bcn.monotonic_ms()
		if rem <= 0 then
			break
		end
		proc:wait_close(rem)
	end
	for i = 1, #self.closing do
		local proc = self.closing[i]
		if not proc.close_done then
			proc:force_kill()
			proc:wait_close(FORCE_CLOSE_WAIT_MS)
		end
	end
	self.closing = {}
end

return runtime_mod
