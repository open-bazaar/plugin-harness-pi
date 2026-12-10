-- Carry Pi RPC JSONL commands, responses, events, and extension UI dialogs over stdio.
local bcn <const> = require "bcn"
local process <const> = require "bcn.process"
local errors <const> = require "errors"
local values <const> = require "values"

local transport <const> = {}

local EMPTY <const> = values.EMPTY
local DEFAULT_TIMEOUT_MS <const> = 60000
local FORCE_KILL_WAIT_MS <const> = 500

local BLOCKING_UI_METHODS <const> = {
	confirm = true,
	select = true,
	input = true,
	editor = true,
}

local function validate_packet(raw)
	if type(raw) ~= "table" or bcn.json.is_array(raw) then
		error(errors.protocol("Pi RPC packet must be an object"), 0)
	end
	local kind = values.nonempty_string(values.opt(raw.type))
	if kind == nil then
		error(errors.protocol("Pi RPC packet requires a string type"), 0)
	end
	return kind
end

function transport.response_data(packet)
	if packet.success ~= true then
		local msg = values.nonempty_string(values.opt(packet.error))
			or ("Pi RPC command failed: " .. tostring(values.opt(packet.command) or "unknown"))
		error(errors.rpc(msg), 0)
	end
	local data = values.opt(packet.data)
	return type(data) == "table" and data or EMPTY
end

local PiProcess <const> = {}
PiProcess.__index = PiProcess

function transport.start(opts)
	local ok, proc = pcall(process.spawn, {
		command = "pi",
		args = opts.args or EMPTY,
		dir = opts.cwd,
		env = opts.env or EMPTY,
		trim_newline = true,
	})
	if not ok then
		error(errors.os_error(errors.message(proc), errors.io_code(proc)), 0)
	end
	local self = setmetatable({
		proc = proc,
		source = opts.source,
		on_event = opts.on_event,
		on_ui_request = opts.on_ui_request,
		on_disconnected = opts.on_disconnected,
		timeout_ms = values.clamp_timeout_ms(opts.timeout_ms, DEFAULT_TIMEOUT_MS),
		failure = nil,
		last_stderr = nil,
		sequence = 0,
		waiting = {}, -- string id -> waiter
		incoming = {}, -- string ui request id -> { cancelled = bool }
		write_queue = bcn.newqueue(),
		exit_code = nil,
		exited = false,
		exit_waiters = {},
		reader_done = false,
		errors_done = false,
		io_waiters = {},
		stdin_closed = false,
		closed = false,
		close_started = false,
		close_done = false,
		close_waiters = {},
	}, PiProcess)

	bcn.fork(function()
		self:read_errors_loop()
	end)
	bcn.fork(function()
		self:read_loop()
	end)
	bcn.fork(function()
		self:watch_loop()
	end)
	return self
end

function PiProcess:is_running()
	return self.failure == nil and not self.exited and not self.stdin_closed and not self.closed
end

function PiProcess:request_id()
	self.sequence = self.sequence + 1
	return "req-" .. tostring(self.sequence)
end

function PiProcess:wake_io_waiters()
	if self.reader_done and self.errors_done and #self.io_waiters > 0 then
		local waiters = self.io_waiters
		self.io_waiters = {}
		for i = 1, #waiters do
			bcn.wakeup(waiters[i])
		end
	end
end

local function write_line_locked(self, data)
	if not self:is_running() then
		error(errors.not_sent("The Pi RPC process is unavailable"), 0)
	end
	local ok = pcall(self.proc.write_line, self.proc, data)
	if ok then
		if self.source ~= nil then
			self.source:packet(data, "sent")
		end
		return
	end
	error(errors.disconnected("The Pi RPC input pipe closed"), 0)
end

function PiProcess:send(message)
	if not self:is_running() then
		error(errors.not_sent("The Pi RPC process is unavailable"), 0)
	end
	local data = bcn.json.encode(message)
	return self.write_queue(write_line_locked, self, data)
end

function PiProcess:request(command, timeout_ms)
	local id = self:request_id()
	command.id = id
	local waiter = {
		co = coroutine.running(),
		waiting = false,
		done = false,
		ok = false,
		packet = nil,
		err = nil,
	}
	self.waiting[id] = waiter
	local send_ok, send_err = pcall(self.send, self, command)
	if not send_ok then
		if self.waiting[id] == waiter then
			self.waiting[id] = nil
		end
		error(send_err, 0)
	end
	if not waiter.done then
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		if budget > 0 then
			waiter.waiting = true
			bcn.sleep(budget, waiter.co)
			waiter.waiting = false
		end
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = errors.timeout("Pi RPC request timed out: " .. tostring(command.type))
		end
	end
	if self.waiting[id] == waiter then
		self.waiting[id] = nil
	end
	if not waiter.ok then
		error(waiter.err, 0)
	end
	return transport.response_data(waiter.packet)
end

function PiProcess:respond_ui(packet, state)
	local id = packet.id
	local reply
	if self.on_ui_request ~= nil then
		local ok, result = pcall(self.on_ui_request, packet)
		if state.cancelled or self.closed then
			if self.incoming[id] == state then
				self.incoming[id] = nil
			end
			return
		end
		if ok and type(result) == "table" then
			result.type = "extension_ui_response"
			result.id = id
			reply = result
		else
			if not ok then
				bcn.log.warning("Pi extension UI request %s failed: %s", tostring(id), errors.message(result))
			end
			reply = { type = "extension_ui_response", id = id, cancelled = true }
		end
	else
		reply = { type = "extension_ui_response", id = id, cancelled = true }
	end
	if self:is_running() then
		pcall(self.send, self, reply)
	end
	if self.incoming[id] == state then
		self.incoming[id] = nil
	end
end

function PiProcess:fail(err)
	if self.failure == nil then
		self.failure = err
	end
	local waiting = self.waiting
	self.waiting = {}
	for _, waiter in pairs(waiting) do
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = self.failure
			if waiter.waiting then
				waiter.waiting = false
				bcn.wakeup(waiter.co)
			end
		end
	end
	for _, state in pairs(self.incoming) do
		state.cancelled = true
	end
	self.incoming = {}
	if self.on_disconnected ~= nil then
		pcall(self.on_disconnected, self.failure)
	end
end

function PiProcess:read_loop()
	local failure = nil
	local ok, err = pcall(function()
		while true do
			local line = self.proc:read_line()
			if line == nil then
				break
			end
			if self.source ~= nil then
				self.source:packet(line, "received")
			end
			local dec_ok, decoded = pcall(bcn.json.decode, line)
			if not dec_ok then
				error(errors.protocol("Invalid Pi RPC JSON: " .. tostring(decoded)), 0)
			end
			local kind = validate_packet(decoded)
			if kind == "response" then
				local id = values.nonempty_string(values.opt(decoded.id))
				local waiter = id ~= nil and self.waiting[id] or nil
				if waiter ~= nil then
					self.waiting[id] = nil
					if not waiter.done then
						waiter.done = true
						waiter.ok = true
						waiter.packet = decoded
						if waiter.waiting then
							waiter.waiting = false
							bcn.wakeup(waiter.co)
						end
					end
				elseif self.on_event ~= nil then
					self.on_event(decoded)
				end
			elseif kind == "extension_ui_request" then
				local method = values.nonempty_string(values.opt(decoded.method))
				local id = values.nonempty_string(values.opt(decoded.id))
				if method ~= nil and id ~= nil and BLOCKING_UI_METHODS[method] and not self.closed then
					local state = { cancelled = false }
					self.incoming[id] = state
					bcn.fork(function()
						self:respond_ui(decoded, state)
					end)
				end
			elseif self.on_event ~= nil then
				self.on_event(decoded)
			end
		end
	end)
	if not ok then
		failure = errors.is(err, "ProtocolError") and err
			or errors.protocol("Invalid Pi RPC message: " .. errors.message(err))
		if not self.exited then
			pcall(self.proc.kill, self.proc)
		end
	else
		local msg = "The Pi RPC output pipe closed"
		if self.last_stderr ~= nil then
			msg = msg .. ": " .. self.last_stderr
		end
		failure = errors.disconnected(msg)
	end
	self.reader_done = true
	self:wake_io_waiters()
	self:fail(failure)
end

function PiProcess:read_errors_loop()
	pcall(function()
		while true do
			local line = self.proc:read_error_line()
			if line == nil then
				break
			end
			local trimmed = bcn.text.trim(line)
			if trimmed ~= "" then
				self.last_stderr = trimmed
			end
			bcn.log.debug("Pi RPC stderr: %s", line)
			if self.source ~= nil then
				self.source:stderr(line)
			end
		end
	end)
	self.errors_done = true
	self:wake_io_waiters()
end

function PiProcess:watch_loop()
	local ok, code = pcall(self.proc.wait, self.proc)
	if not ok then
		code = -1
	end
	local co = coroutine.running()
	while not (self.reader_done and self.errors_done) do
		self.io_waiters[#self.io_waiters + 1] = co
		bcn.wait(co)
	end
	self.exit_code = code
	self.exited = true
	if #self.exit_waiters > 0 then
		local waiters = self.exit_waiters
		self.exit_waiters = {}
		for i = 1, #waiters do
			local w = waiters[i]
			if w.waiting then
				w.waiting = false
				bcn.wakeup(w.co)
			end
		end
	end
	if self.source ~= nil then
		pcall(self.source.close, self.source, code)
	end
	local msg = "Pi RPC process exited (" .. tostring(code) .. ")"
	if self.last_stderr ~= nil then
		msg = msg .. ": " .. self.last_stderr
	end
	self:fail(errors.disconnected(msg))
end

function PiProcess:wait_exit(timeout_ms)
	if self.exited or timeout_ms <= 0 then
		return self.exited
	end
	local co = coroutine.running()
	local state = { co = co, waiting = true }
	self.exit_waiters[#self.exit_waiters + 1] = state
	if not self.exited then
		bcn.sleep(timeout_ms, co)
	end
	state.waiting = false
	return self.exited
end

function PiProcess:close_stdin()
	if not self.stdin_closed then
		self.stdin_closed = true
		pcall(self.proc.close_stdin, self.proc)
	end
end

function PiProcess:force_kill()
	self.closed = true
	self:close_stdin()
	if not self.exited then
		pcall(self.proc.kill, self.proc)
	end
end

function PiProcess:wait_close(wait_ms)
	if self.close_done then
		return true
	end
	if wait_ms ~= nil and wait_ms <= 0 then
		return false
	end
	local co = coroutine.running()
	local state = { co = co, waiting = true }
	self.close_waiters[#self.close_waiters + 1] = state
	if not self.close_done then
		if wait_ms ~= nil then
			bcn.sleep(wait_ms, co)
		else
			bcn.wait(co)
		end
	end
	state.waiting = false
	return self.close_done
end

function PiProcess:close(timeout_ms, wait)
	self.closed = true
	for _, state in pairs(self.incoming) do
		state.cancelled = true
	end
	self.incoming = {}
	local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
	if not self.close_started then
		self.close_started = true
		bcn.fork(function()
			pcall(function()
				self:close_stdin()
				local started = bcn.monotonic_ms()
				local graceful = budget // 2
				if not self:wait_exit(graceful) then
					if not self.exited then
						pcall(self.proc.kill, self.proc)
					end
					local remaining = budget - (bcn.monotonic_ms() - started)
					if remaining > 0 then
						self:wait_exit(remaining)
					end
				end
				if not self.exited then
					pcall(self.proc.kill, self.proc)
					self:wait_exit(FORCE_KILL_WAIT_MS)
				end
			end)
			self:fail(errors.disconnected("The Pi RPC process was closed"))
			if self.source ~= nil then
				pcall(self.source.close, self.source, self.exit_code)
			end
			self.close_done = true
			local waiters = self.close_waiters
			self.close_waiters = {}
			for i = 1, #waiters do
				local w = waiters[i]
				if w.waiting then
					w.waiting = false
					bcn.wakeup(w.co)
				end
			end
		end)
	end
	if wait ~= false then
		return self:wait_close(budget)
	end
	return self.close_done
end

return transport
