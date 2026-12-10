package tests

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"path"
	"strings"
	"testing"

	"github.com/yuchanns/moelua"
	"github.com/yuchanns/moelua/vm"
)

type inspectResult struct {
	Available  bool        `json:"available"`
	Version    *string     `json:"version"`
	Models     []modelInfo `json:"models"`
	Skills     []skillInfo `json:"skills"`
	MCPServers []mcpInfo   `json:"mcp_servers"`
	Error      *string     `json:"error"`
}

type modelInfo struct {
	ID      string   `json:"id"`
	Name    string   `json:"name"`
	Efforts []string `json:"efforts"`
}

type skillInfo struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Source      string `json:"source"`
}

type mcpInfo struct {
	Name       string    `json:"name"`
	Connection any       `json:"connection"`
	Auth       *string   `json:"auth"`
	Tools      []mcpTool `json:"tools"`
}

type mcpTool struct {
	Name        string `json:"name"`
	Description string `json:"description"`
}

const luaSchedulerBootstrap = `
	local bcn = require "bcn"
	local ready = {}
	local function enqueue(co)
		ready[#ready + 1] = co
	end
	function bcn.fork(fn)
		enqueue(coroutine.create(fn))
	end
	function bcn.wait(co)
		coroutine.yield("wait", co)
	end
	function bcn.sleep(_ms, co)
		coroutine.yield("sleep", co)
	end
	function bcn.wakeup(co)
		enqueue(co)
	end
	function bcn.newqueue()
		return function(fn, ...)
			return fn(...)
		end
	end
	function bcn.run_scheduler(main_fn)
		local done = false
		local out, err
		local root = coroutine.create(function()
			local ok, res = pcall(main_fn)
			if ok then
				out = res
			else
				err = res
			end
			done = true
		end)
		enqueue(root)
		local guard = 0
		while not done do
			guard = guard + 1
			if guard > 5000 then
				error("scheduler deadlock", 0)
			end
			local co = table.remove(ready, 1)
			if co == nil then
				error("scheduler exhausted before completion", 0)
			end
			local ok, status = coroutine.resume(co)
			if not ok then
				error("coroutine failed: " .. tostring(status), 0)
			end
			if coroutine.status(co) ~= "dead" and status == "yield" then
				enqueue(co)
			end
		end
		if err ~= nil then
			error(err, 0)
		end
		return out
	end
`

type luaHarnessEnv struct {
	state      *moelua.State
	nowMS      int64
	monoMS     int64
	monoNS     int64
	uuidSeq    int64
	sent       []sentMessage
	auditEvs   []auditRecord
	callResult func(address, method string, payload any) (any, error)
}

type sentMessage struct {
	Address string
	Topic   string
	Args    []any
}

type auditRecord struct {
	Name    string
	Context map[string]any
	Payload map[string]any
}

func newLuaEnv(t *testing.T) *luaHarnessEnv {
	t.Helper()
	env := &luaHarnessEnv{
		nowMS:  1_700_000_000_000,
		monoMS: 1000,
		monoNS: 1_000_000_000,
	}
	s := moelua.New(
		moelua.WithLibs(moelua.LibSafe|moelua.LibPackageSafe),
		moelua.WithFS(os.DirFS("..")),
	)
	t.Cleanup(func() { s.Close() })
	env.state = s

	var nullSentinel moelua.Value
	const arrayMTName = "bcn.json.array"

	var goToLua func(cur *moelua.State, v any) moelua.Value
	goToLua = func(cur *moelua.State, v any) moelua.Value {
		switch x := v.(type) {
		case nil:
			return nullSentinel
		case bool:
			return moelua.Bool(x)
		case int:
			return moelua.Int(int64(x))
		case int64:
			return moelua.Int(x)
		case float64:
			if float64(int64(x)) == x {
				return moelua.Int(int64(x))
			}
			return moelua.Float(x)
		case string:
			return cur.String(x)
		case []any:
			tbl := cur.NewTable(len(x), 0)
			for i, item := range x {
				_ = tbl.SetInt(int64(i+1), goToLua(cur, item))
			}
			_ = tbl.SetMetatable(cur.GetMetatableByName(arrayMTName))
			return tbl.Value()
		case map[string]any:
			tbl := cur.NewTable(0, len(x))
			for k, item := range x {
				_ = tbl.SetString(k, goToLua(cur, item))
			}
			return tbl.Value()
		default:
			return moelua.Nil()
		}
	}

	var luaToGo func(cur *moelua.State, v moelua.Value) any
	luaToGo = func(cur *moelua.State, v moelua.Value) any {
		if v.IsNil() || cur.RawEqual(v, nullSentinel) {
			return nil
		}
		if v.IsBool() {
			return v.IsTrue()
		}
		if i, ok := v.ToInt(); ok {
			return i
		}
		if f, ok := v.ToFloat(); ok {
			return f
		}
		if str, ok := cur.ToString(v); ok {
			return str
		}
		if tbl := cur.TableOf(v); tbl != nil {
			arrayMT := cur.GetMetatableByName(arrayMTName)
			if mt := tbl.Metatable(); mt != nil && arrayMT != nil && cur.RawEqual(mt.Value(), arrayMT.Value()) {
				n := int(tbl.Len())
				arr := make([]any, 0, n)
				for i := 1; i <= n; i++ {
					arr = append(arr, luaToGo(cur, tbl.GetInt(int64(i))))
				}
				return arr
			}
			m := map[string]any{}
			_ = tbl.ForEach(func(k, val moelua.Value) error {
				ks, _ := cur.ToString(k)
				m[ks] = luaToGo(cur, val)
				return nil
			})
			return m
		}
		return nil
	}

	if err := s.Preload("bcn", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		mod := st.NewTable(0, 16)
		nullSentinel = st.NewTable(0, 0).Value()
		_, _ = st.NewMetatable(arrayMTName)

		jsonMod := st.NewTable(0, 6)
		_ = jsonMod.SetString("null", nullSentinel)
		_ = jsonMod.SetString("array", st.NewFunc1("bcn.json.array", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			var tbl *moelua.Table
			if len(args) > 0 {
				tbl = cur.TableOf(args[0])
			}
			if tbl == nil {
				tbl = cur.NewTable(0, 0)
			}
			_ = tbl.SetMetatable(cur.GetMetatableByName(arrayMTName))
			return tbl.Value(), nil
		}))
		_ = jsonMod.SetString("is_array", st.NewFunc1("bcn.json.is_array", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			if len(args) == 0 {
				return moelua.Bool(false), nil
			}
			tbl := cur.TableOf(args[0])
			if tbl == nil {
				return moelua.Bool(false), nil
			}
			mt := tbl.Metatable()
			arrayMT := cur.GetMetatableByName(arrayMTName)
			return moelua.Bool(mt != nil && arrayMT != nil && cur.RawEqual(mt.Value(), arrayMT.Value())), nil
		}))
		_ = jsonMod.SetString("strip_nulls", st.NewFunc1("bcn.json.strip_nulls", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			if len(args) == 0 || args[0].IsNil() || cur.RawEqual(args[0], nullSentinel) {
				return moelua.Nil(), nil
			}
			return args[0], nil
		}))
		_ = jsonMod.SetString("decode", st.NewFunc1("bcn.json.decode", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			var v any
			if err := json.Unmarshal([]byte(raw), &v); err != nil {
				return moelua.Nil(), err
			}
			return goToLua(cur, v), nil
		}))
		_ = jsonMod.SetString("encode", st.NewFunc1("bcn.json.encode", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			b, err := json.Marshal(luaToGo(cur, args[0]))
			if err != nil {
				return moelua.Nil(), err
			}
			return cur.String(string(b)), nil
		}))
		_ = mod.SetString("json", jsonMod.Value())

		textMod := st.NewTable(0, 1)
		_ = textMod.SetString("trim", st.NewFunc1("bcn.text.trim", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			return cur.String(strings.TrimSpace(raw)), nil
		}))
		_ = mod.SetString("text", textMod.Value())

		pathMod := st.NewTable(0, 1)
		_ = pathMod.SetString("join", st.NewFunc1("bcn.path.join", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			parts := make([]string, 0, len(args))
			for _, a := range args {
				p, _ := cur.ToString(a)
				parts = append(parts, p)
			}
			return cur.String(path.Join(parts...)), nil
		}))
		_ = mod.SetString("path", pathMod.Value())

		base64Mod := st.NewTable(0, 1)
		_ = base64Mod.SetString("encode", st.NewFunc1("bcn.base64.encode", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			raw, _ := cur.ToString(args[0])
			return cur.String(base64.StdEncoding.EncodeToString([]byte(raw))), nil
		}))
		_ = mod.SetString("base64", base64Mod.Value())

		mimeMod := st.NewTable(0, 1)
		_ = mimeMod.SetString("type", st.NewFunc1("bcn.mime.type", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			p, _ := cur.ToString(args[0])
			if strings.HasSuffix(p, ".png") {
				return cur.String("image/png"), nil
			}
			return cur.String(""), nil
		}))
		_ = mod.SetString("mime", mimeMod.Value())

		uuidMod := st.NewTable(0, 1)
		_ = uuidMod.SetString("v7", st.NewFunc1("bcn.uuid.v7", func(cur *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			env.uuidSeq++
			return cur.String("00000000-0000-7000-8000-00000000000" + string(rune('0'+env.uuidSeq))), nil
		}))
		_ = mod.SetString("uuid", uuidMod.Value())

		logMod := st.NewTable(0, 4)
		noop := st.NewFunc1("bcn.log.noop", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) { return moelua.Nil(), nil })
		_ = logMod.SetString("debug", noop)
		_ = logMod.SetString("info", noop)
		_ = logMod.SetString("warning", noop)
		_ = logMod.SetString("error", noop)
		_ = mod.SetString("log", logMod.Value())

		eventsMod := st.NewTable(0, 2)
		_ = eventsMod.SetString("subscribed", st.NewFunc1("bcn.events.subscribed", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Bool(true), nil
		}))
		_ = eventsMod.SetString("publish", st.NewFunc1("bcn.events.publish", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			name, _ := cur.ToString(args[0])
			ctx, _ := luaToGo(cur, args[1]).(map[string]any)
			payload, _ := luaToGo(cur, args[2]).(map[string]any)
			env.auditEvs = append(env.auditEvs, auditRecord{Name: name, Context: ctx, Payload: payload})
			return moelua.Nil(), nil
		}))
		_ = mod.SetString("events", eventsMod.Value())

		_ = mod.SetString("timer_max_delay_ms", moelua.Int(21474836460))
		_ = mod.SetString("now", st.NewFunc1("bcn.now", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			env.nowMS++
			return moelua.Int(env.nowMS), nil
		}))
		_ = mod.SetString("monotonic_ms", st.NewFunc1("bcn.monotonic_ms", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Int(env.monoMS), nil
		}))
		_ = mod.SetString("monotonic_ns", st.NewFunc1("bcn.monotonic_ns", func(_ *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			env.monoNS += 1000
			return moelua.Int(env.monoNS), nil
		}))
		_ = mod.SetString("send", st.NewFunc1("bcn.send", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			addr, _ := cur.ToString(args[0])
			topic, _ := cur.ToString(args[1])
			rest := make([]any, 0, len(args)-2)
			for i := 2; i < len(args); i++ {
				rest = append(rest, luaToGo(cur, args[i]))
			}
			env.sent = append(env.sent, sentMessage{Address: addr, Topic: topic, Args: rest})
			return moelua.Nil(), nil
		}))
		_ = mod.SetString("call", st.NewFunc1("bcn.call", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			addr, _ := cur.ToString(args[0])
			method, _ := cur.ToString(args[1])
			var payload any
			if len(args) > 2 {
				payload = luaToGo(cur, args[2])
			}
			if env.callResult == nil {
				return moelua.Nil(), &vm.LuaError{Val: cur.String("unexpected bcn.call")}
			}
			res, err := env.callResult(addr, method, payload)
			if err != nil {
				return moelua.Nil(), &vm.LuaError{Val: cur.String(err.Error())}
			}
			return goToLua(cur, res), nil
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn: %v", err)
	}

	if err := s.Preload("bcn.fs", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		mod := st.NewTable(0, 2)
		_ = mod.SetString("read", st.NewFunc1("bcn.fs.read", func(cur *moelua.State, args []moelua.Value) (moelua.Value, error) {
			if len(args) > 0 {
				if p, ok := cur.ToString(args[0]); ok && strings.Contains(p, "missing") {
					return moelua.Nil(), &vm.LuaError{Val: cur.String("open " + p + ": no such file")}
				}
			}
			return cur.String("PNGDATA"), nil
		}))
		_ = mod.SetString("watch", st.NewFunc1("bcn.fs.watch", func(cur *moelua.State, _ []moelua.Value) (moelua.Value, error) {
			return moelua.Nil(), &vm.LuaError{Val: cur.String("watch disabled in offline test")}
		}))
		return []moelua.Value{mod.Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn.fs: %v", err)
	}

	return env
}

func TestOfflineInspectFullAndPartial(t *testing.T) {
	t.Run("full_models_commands_and_mcp_with_mixed_states", func(t *testing.T) {
		env := newLuaEnv(t)
		if err := env.state.Preload("bcn.process", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
			return []moelua.Value{st.NewTable(0, 2).Value()}, nil
		}); err != nil {
			t.Fatalf("preload bcn.process: %v", err)
		}
		vals, err := env.state.DoString(luaSchedulerBootstrap + `
			local bcn = require "bcn"
			local proc_mod = require "bcn.process"
			local inspection = require "inspection"

			function proc_mod.run(opts)
				local key = table.concat(opts.args, " ")
				if key == "--version" then
					return { code = 0, stdout = "1.9.0\n", stderr = "" }
				end
				if key == "mcp list --json" then
					-- Pi exits 1 whenever any enabled server is not connected, while still printing valid JSON.
					return {
						code = 1,
						stdout = bcn.json.encode({
							servers = bcn.json.array({
								{ name = "test", enabled = true, state = "connected", tools = bcn.json.array({ "get_value" }) },
								{ name = "oauth_srv", enabled = true, state = "needs-auth", tools = bcn.json.array({}) },
								{ name = "broken", enabled = true, state = "failed", error = "boom", tools = bcn.json.array({}) },
								{ name = "off", enabled = false, state = "disabled", tools = bcn.json.array({}) },
							}),
							errors = bcn.json.array({}),
						}),
						stderr = "",
					}
				end
				error("unexpected process.run: " .. key)
			end

			function proc_mod.spawn(opts)
				local out_q = {}
				local closed = false
				local read_waiter = nil
				local exit_waiter = nil
				local handle = {}
				local function push_line(tbl)
					out_q[#out_q + 1] = bcn.json.encode(tbl)
					if read_waiter ~= nil then
						local w = read_waiter
						read_waiter = nil
						bcn.wakeup(w)
					end
				end
				function handle:write_line(line)
					local cmd = bcn.json.decode(line)
					if cmd.type == "get_available_models" then
						push_line({
							type = "response",
							id = cmd.id,
							command = "get_available_models",
							success = true,
							data = {
								models = bcn.json.array({
									{
										provider = "anthropic",
										id = "claude-opus-5-5",
										name = "Claude Opus 5.5",
										reasoning = true,
										thinkingLevelMap = { minimal = bcn.json.null, xhigh = "xhigh", max = "max" },
									},
									{
										provider = "gateway",
										id = "qwen3.5-9b",
										name = "Qwen 3.5",
										reasoning = false,
									},
								}),
							},
						})
					elseif cmd.type == "get_commands" then
						push_line({
							type = "response",
							id = cmd.id,
							command = "get_commands",
							success = true,
							data = {
								commands = bcn.json.array({
									{ name = "skill:deploy", description = "Deploy project", source = "skill", sourceInfo = { scope = "project" } },
									{ name = "skill:notes", description = "User notes", source = "skill", sourceInfo = { scope = "user" } },
									{ name = "ext-cmd", description = "Temp command", source = "extension", sourceInfo = { scope = "temporary" } },
								}),
							},
						})
					end
				end
				function handle:read_line()
					while #out_q == 0 and not closed do
						read_waiter = coroutine.running()
						bcn.wait(read_waiter)
					end
					if #out_q > 0 then
						return table.remove(out_q, 1)
					end
					return nil
				end
				function handle:read_error_line()
					return nil
				end
				function handle:close_stdin()
					closed = true
					if read_waiter ~= nil then
						local w = read_waiter
						read_waiter = nil
						bcn.wakeup(w)
					end
					if exit_waiter ~= nil then
						local w = exit_waiter
						exit_waiter = nil
						bcn.wakeup(w)
					end
				end
				function handle:kill()
					self:close_stdin()
				end
				function handle:wait()
					while not closed do
						exit_waiter = coroutine.running()
						bcn.wait(exit_waiter)
					end
					return 0
				end
				return handle
			end

			local res = bcn.run_scheduler(function()
				return inspection.inspect("/workspace", 30000)
			end)
			return bcn.json.encode(res)
		`)
		if err != nil {
			t.Fatalf("inspect lua failed: %v", err)
		}
		raw, _ := env.state.ToString(vals[0])
		var got inspectResult
		if err := json.Unmarshal([]byte(raw), &got); err != nil {
			t.Fatalf("decode inspect result: %v\nraw=%s", err, raw)
		}
		if !got.Available || got.Version == nil || *got.Version != "1.9.0" || got.Error != nil {
			t.Fatalf("unexpected inspect header: %+v", got)
		}
		if len(got.Models) != 2 {
			t.Fatalf("expected 2 models, got %+v", got.Models)
		}
		if got.Models[0].ID != "anthropic/claude-opus-5-5" || strings.Join(got.Models[0].Efforts, ",") != "off,low,medium,high,xhigh,max" {
			t.Fatalf("unexpected reasoning model efforts: %+v", got.Models[0])
		}
		if got.Models[1].ID != "gateway/qwen3.5-9b" || strings.Join(got.Models[1].Efforts, ",") != "off" {
			t.Fatalf("unexpected non-reasoning model efforts: %+v", got.Models[1])
		}
		if len(got.Skills) != 3 || got.Skills[0].Source != "workspace" || got.Skills[1].Source != "personal" || got.Skills[2].Source != "system" {
			t.Fatalf("unexpected skills: %+v", got.Skills)
		}
		if len(got.MCPServers) != 4 {
			t.Fatalf("expected 4 MCP servers, got %+v", got.MCPServers)
		}
		if got.MCPServers[0].Connection != "connected" || len(got.MCPServers[0].Tools) != 1 || got.MCPServers[0].Tools[0].Name != "get_value" {
			t.Fatalf("unexpected connected server: %+v", got.MCPServers[0])
		}
		if got.MCPServers[1].Auth == nil || *got.MCPServers[1].Auth != "signed_out" {
			t.Fatalf("unexpected needs-auth server: %+v", got.MCPServers[1])
		}
		failedConn, _ := got.MCPServers[2].Connection.(map[string]any)
		if failedConn["kind"] != "failed" || failedConn["reason"] != "boom" {
			t.Fatalf("unexpected failed server: %+v", got.MCPServers[2])
		}
		if got.MCPServers[3].Connection != "disabled" {
			t.Fatalf("unexpected disabled server: %+v", got.MCPServers[3])
		}
	})

	t.Run("partial_failure_keeps_available_and_mcp", func(t *testing.T) {
		env := newLuaEnv(t)
		if err := env.state.Preload("bcn.process", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
			return []moelua.Value{st.NewTable(0, 2).Value()}, nil
		}); err != nil {
			t.Fatalf("preload bcn.process: %v", err)
		}
		vals, err := env.state.DoString(luaSchedulerBootstrap + `
			local bcn = require "bcn"
			local proc_mod = require "bcn.process"
			local inspection = require "inspection"

			function proc_mod.run(opts)
				local key = table.concat(opts.args, " ")
				if key == "--version" then
					return { code = 0, stdout = "1.9.0", stderr = "" }
				end
				if key == "mcp list --json" then
					return { code = 0, stdout = '{"servers":[{"name":"test","enabled":true,"state":"connected","tools":["get_value"]}],"errors":[]}', stderr = "" }
				end
				error("unexpected: " .. key)
			end

			function proc_mod.spawn()
				local err_sent = false
				local handle = {}
				function handle:write_line() end
				function handle:read_line() return nil end
				function handle:read_error_line()
					if not err_sent then
						err_sent = true
						return "Error: No models available."
					end
					return nil
				end
				function handle:close_stdin() end
				function handle:kill() end
				function handle:wait() return 1 end
				return handle
			end

			local res = bcn.run_scheduler(function()
				return inspection.inspect("/workspace", 30000)
			end)
			return bcn.json.encode(res)
		`)
		if err != nil {
			t.Fatalf("partial inspect failed: %v", err)
		}
		raw, _ := env.state.ToString(vals[0])
		var got inspectResult
		if err := json.Unmarshal([]byte(raw), &got); err != nil {
			t.Fatalf("decode: %v", err)
		}
		if !got.Available || got.Version == nil || *got.Version != "1.9.0" {
			t.Fatalf("expected available=true version=1.9.0, got %+v", got)
		}
		if len(got.MCPServers) != 1 || got.MCPServers[0].Name != "test" {
			t.Fatalf("expected MCP preserved, got %+v", got.MCPServers)
		}
		if got.Error == nil || !strings.Contains(*got.Error, "No models available") {
			errText := "<nil>"
			if got.Error != nil {
				errText = *got.Error
			}
			t.Fatalf("expected stderr detail in error, got %q", errText)
		}
	})

	t.Run("unavailable_when_version_fails", func(t *testing.T) {
		env := newLuaEnv(t)
		if err := env.state.Preload("bcn.process", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
			return []moelua.Value{st.NewTable(0, 1).Value()}, nil
		}); err != nil {
			t.Fatalf("preload bcn.process: %v", err)
		}
		vals, err := env.state.DoString(luaSchedulerBootstrap + `
			local bcn = require "bcn"
			local proc_mod = require "bcn.process"
			local inspection = require "inspection"
			function proc_mod.run()
				error({ code = "ENOENT", message = "pi not found" })
			end
			local res = bcn.run_scheduler(function()
				return inspection.inspect("/workspace", 30000)
			end)
			return bcn.json.encode(res)
		`)
		if err != nil {
			t.Fatalf("unavailable inspect failed: %v", err)
		}
		raw, _ := env.state.ToString(vals[0])
		var got inspectResult
		_ = json.Unmarshal([]byte(raw), &got)
		if got.Available || got.Error == nil || !strings.Contains(*got.Error, "pi not found") {
			t.Fatalf("expected unavailable with error, got %+v", got)
		}
	})
}

func TestOfflineEventsAndApprovalProjection(t *testing.T) {
	env := newLuaEnv(t)
	vals, err := env.state.DoString(`
		local bcn = require "bcn"
		local events = require "events"
		local approval = require "approval"

		local usage = events.new_usage()
		usage.context_window = 131072
		local te = events.new_turn_events(usage, "/tmp/ws")

		local out = {}
		local function push(...)
			local a, b = ...
			if a ~= nil then out[#out + 1] = a end
			if b ~= nil then out[#out + 1] = b end
		end

		push(te:handle({ type = "message_start", message = { role = "assistant", provider = "gateway", model = "qwen3.5" } }))
		push(te:handle({ type = "message_update", assistantMessageEvent = { type = "thinking_delta", delta = "hmm" } }))
		push(te:handle({ type = "message_update", assistantMessageEvent = { type = "text_delta", delta = "hi" } }))
		-- bash completed with float durationMs
		push(te:handle({ type = "tool_execution_start", toolCallId = "tc-1", toolName = "bash", args = { command = "echo ok" } }))
		push(te:handle({
			type = "tool_execution_end",
			toolCallId = "tc-1",
			toolName = "bash",
			isError = false,
			durationMs = 12.6,
			result = {
				content = bcn.json.array({ { type = "text", text = "ok\n" } }),
				structuredContent = { output = "ok\n", exit_code = 0, truncated = false },
			},
		}))
		-- bash blocked immediately by extension (no durationMs, no structuredContent)
		push(te:handle({ type = "tool_execution_start", toolCallId = "tc-2", toolName = "bash", args = { command = "bcc message check" } }))
		push(te:handle({
			type = "tool_execution_end",
			toolCallId = "tc-2",
			toolName = "bash",
			isError = true,
			result = { content = bcn.json.array({ { type = "text", text = "Blocked by user" } }) },
		}))
		-- read / write / edit / mcp / other
		push(te:handle({ type = "tool_execution_start", toolCallId = "tc-3", toolName = "read", args = { path = "a.txt" } }))
		push(te:handle({ type = "tool_execution_start", toolCallId = "tc-4", toolName = "write", args = { path = "b.txt" } }))
		push(te:handle({ type = "tool_execution_start", toolCallId = "tc-5", toolName = "edit", args = { path = "c.txt" } }))
		push(te:handle({ type = "tool_execution_start", toolCallId = "tc-6", toolName = "mcp__test__get_value", args = { key = "once" } }))
		push(te:handle({
			type = "tool_execution_end",
			toolCallId = "tc-6",
			toolName = "mcp__test__get_value",
			isError = false,
			durationMs = 5.2,
			result = {
				content = bcn.json.array({ { type = "text", text = '{"key":"once","value":"MCP_OK"}' } }),
				details = { server = "test", tool = "get_value" },
			},
		}))
		push(te:handle({ type = "compaction_start", reason = "threshold" }))
		push(te:handle({ type = "compaction_end", reason = "threshold", aborted = false }))
		push(te:handle({
			type = "message_end",
			message = {
				role = "assistant",
				provider = "gateway",
				model = "qwen3.5",
				stopReason = "stop",
				usage = { input = 10, output = 5, cacheRead = 2, cacheWrite = 1, totalTokens = 18, cost = { total = 0.001 } },
			},
		}))

		local values = require "values"
		assert(values.format_model("gateway", "gateway/qwen3.5") == "gateway/qwen3.5")
		assert(values.format_model("gateway", "qwen3.5") == "gateway/qwen3.5")
		local long_action = "mcp__very_long_server_namespace_" .. string.rep("x", 110) .. "__tool"
		local long_req = approval.build_request({ id = "u4", method = "confirm", title = long_action, message = "ok" }, "s1", "t1")
		assert(long_req.action == long_action, "approval action must not be truncated")

		local confirm_req = approval.build_request({ id = "u1", method = "confirm", title = "mcp__test__get_value", message = '{"key":"once"}' }, "s1", "t1")
		local confirm_yes = approval.build_response({ id = "u1", method = "confirm" }, { decision = "approved" })
		local confirm_no = approval.build_response({ id = "u1", method = "confirm" }, { decision = "rejected" })
		local sel_req, sel_opts = approval.build_request({ id = "u2", method = "select", title = "Allow?", options = bcn.json.array({ "Yes", "No" }) }, "s1", "t1")
		local sel_yes = approval.build_response({ id = "u2", method = "select" }, { decision = "approved" }, sel_opts)
		local sel_no = approval.build_response({ id = "u2", method = "select" }, { decision = "rejected" }, sel_opts)
		local inp_req = approval.build_request({ id = "u3", method = "input", title = "Name?" }, "s1", "t1")

		return bcn.json.encode({
			events = bcn.json.array(out),
			confirm_req = confirm_req,
			confirm_yes = confirm_yes,
			confirm_no = confirm_no,
			sel_req = sel_req,
			sel_yes = sel_yes,
			sel_no = sel_no,
			inp_req = inp_req,
		})
	`)
	if err != nil {
		t.Fatalf("events/approval lua failed: %v", err)
	}
	raw, _ := env.state.ToString(vals[0])
	var got struct {
		Events     []map[string]any `json:"events"`
		ConfirmReq map[string]any   `json:"confirm_req"`
		ConfirmYes map[string]any   `json:"confirm_yes"`
		ConfirmNo  map[string]any   `json:"confirm_no"`
		SelReq     map[string]any   `json:"sel_req"`
		SelYes     map[string]any   `json:"sel_yes"`
		SelNo      map[string]any   `json:"sel_no"`
		InpReq     any              `json:"inp_req"`
	}
	if err := json.Unmarshal([]byte(raw), &got); err != nil {
		t.Fatalf("decode: %v\nraw=%s", err, raw)
	}
	if len(got.Events) != 15 {
		t.Fatalf("expected 15 events, got %d: %s", len(got.Events), raw)
	}
	if got.Events[0]["type"] != "model.updated" || got.Events[0]["model"] != "gateway/qwen3.5" {
		t.Fatalf("event[0] = %+v", got.Events[0])
	}
	if got.Events[1]["type"] != "content.delta" || got.Events[1]["kind"] != "reasoning_text" {
		t.Fatalf("event[1] = %+v", got.Events[1])
	}
	if got.Events[2]["type"] != "content.delta" || got.Events[2]["kind"] != "agent_message" {
		t.Fatalf("event[2] = %+v", got.Events[2])
	}
	bashDone := got.Events[4]
	call1 := bashDone["call"].(map[string]any)
	detail1 := call1["detail"].(map[string]any)
	if bashDone["type"] != "tool.completed" || call1["duration_ms"].(float64) != 13 || detail1["exit_code"].(float64) != 0 || detail1["cwd"] != "/tmp/ws" {
		t.Fatalf("bash completed = %+v", bashDone)
	}
	bashBlocked := got.Events[6]
	call2 := bashBlocked["call"].(map[string]any)
	detail2 := call2["detail"].(map[string]any)
	if bashBlocked["type"] != "tool.failed" || call2["duration_ms"] == nil || detail2["exit_code"] != nil || detail2["cwd"] != "/tmp/ws" || detail2["output"] != "Blocked by user" {
		t.Fatalf("bash blocked = %+v", bashBlocked)
	}
	mcpDone := got.Events[11]
	mcpDetail := mcpDone["call"].(map[string]any)["detail"].(map[string]any)
	if mcpDetail["kind"] != "mcp" || mcpDetail["server"] != "test" || mcpDetail["tool"] != "get_value" || mcpDetail["result"] != `{"key":"once","value":"MCP_OK"}` {
		t.Fatalf("mcp done = %+v", mcpDone)
	}
	usageEv := got.Events[14]
	if usageEv["type"] != "usage.updated" || usageEv["model_context_window"].(float64) != 131072 {
		t.Fatalf("usage = %+v", usageEv)
	}
	if got.ConfirmReq["action"] != "mcp__test__get_value" || got.ConfirmYes["confirmed"] != true || got.ConfirmNo["confirmed"] != false {
		t.Fatalf("confirm mapping unexpected: req=%+v yes=%+v no=%+v", got.ConfirmReq, got.ConfirmYes, got.ConfirmNo)
	}
	if got.SelYes["value"] != "Yes" || got.SelNo["cancelled"] != true || got.InpReq != nil {
		t.Fatalf("select/input mapping unexpected: yes=%+v no=%+v inp=%+v", got.SelYes, got.SelNo, got.InpReq)
	}
}

func TestOfflineRuntimeLifecycleAndSourceAudit(t *testing.T) {
	env := newLuaEnv(t)
	var approvalRequests []map[string]any
	env.callResult = func(addr, method string, payload any) (any, error) {
		if method == "request_approval" {
			m, _ := payload.(map[string]any)
			approvalRequests = append(approvalRequests, m)
			return map[string]any{"decision": "approved", "scope": "once"}, nil
		}
		return nil, nil
	}
	if err := env.state.Preload("bcn.process", func(st *moelua.State, _ []moelua.Value) ([]moelua.Value, error) {
		return []moelua.Value{st.NewTable(0, 2).Value()}, nil
	}); err != nil {
		t.Fatalf("preload bcn.process: %v", err)
	}

	vals, err := env.state.DoString(luaSchedulerBootstrap + `
		local bcn = require "bcn"
		local proc_mod = require "bcn.process"
		local runtime_mod = require "runtime"

		local spawned = {}
		function proc_mod.spawn(opts)
			local rec = { args = opts.args, sent = {}, closed = false }
			spawned[#spawned + 1] = rec
			local out_q = {}
			local read_waiter = nil
			local exit_waiter = nil
			local function push(tbl)
				out_q[#out_q + 1] = bcn.json.encode(tbl)
				if read_waiter ~= nil then
					local w = read_waiter
					read_waiter = nil
					bcn.wakeup(w)
				end
			end
			local handle = {}
			function handle:write_line(line)
				local msg = bcn.json.decode(line)
				rec.sent[#rec.sent + 1] = msg
				if msg.type == "get_state" then
					local sid = opts.args[4]
					if #spawned == 2 then
						sid = sid .. "-canonical"
					end
					push({
						type = "response",
						id = msg.id,
						command = "get_state",
						success = true,
						data = {
							sessionId = sid,
							model = { provider = "gateway", id = "qwen3.5", contextWindow = 131072 },
						},
					})
				elseif msg.type == "prompt" then
					if msg.message == "/instant" then
						push({ type = "response", id = msg.id, command = "prompt", success = true, data = { disposition = "handled" } })
					else
						push({ type = "response", id = msg.id, command = "prompt", success = true, data = { disposition = "started" } })
						push({ type = "agent_start" })
						push({ type = "tool_execution_start", toolCallId = "tc-1", toolName = "mcp__test__get_value", args = { key = "once" } })
						push({ type = "extension_ui_request", id = "ui-1", method = "confirm", title = "mcp__test__get_value", message = '{"key":"once"}' })
						push({ type = "extension_ui_request", id = "ui-2", method = "input", title = "ignored" })
					end
				elseif msg.type == "extension_ui_response" then
					if msg.id == "ui-1" and msg.confirmed == true then
						push({
							type = "tool_execution_end",
							toolCallId = "tc-1",
							toolName = "mcp__test__get_value",
							isError = false,
							durationMs = 8.4,
							result = { content = bcn.json.array({ { type = "text", text = '{"key":"once","value":"MCP_OK"}' } }) },
						})
						push({ type = "message_update", assistantMessageEvent = { type = "text_delta", delta = "MCP_OK" } })
						push({ type = "agent_settled", aborted = false })
					end
				elseif msg.type == "steer" then
					push({ type = "response", id = msg.id, command = "steer", success = true, data = { disposition = "queued" } })
				end
			end
			function handle:read_line()
				while #out_q == 0 and not rec.closed do
					read_waiter = coroutine.running()
					bcn.wait(read_waiter)
				end
				if #out_q > 0 then
					return table.remove(out_q, 1)
				end
				return nil
			end
			function handle:read_error_line()
				return nil
			end
			function handle:close_stdin()
				rec.closed = true
				if read_waiter ~= nil then
					local w = read_waiter
					read_waiter = nil
					bcn.wakeup(w)
				end
				if exit_waiter ~= nil then
					local w = exit_waiter
					exit_waiter = nil
					bcn.wakeup(w)
				end
			end
			function handle:kill() self:close_stdin() end
			function handle:wait()
				while not rec.closed do
					exit_waiter = coroutine.running()
					bcn.wait(exit_waiter)
				end
				return 0
			end
			return handle
		end

		local result = bcn.run_scheduler(function()
			local h = runtime_mod.new(
				{ agent_id = "agent-1", startup_timeout = 30, shutdown_timeout = 5 },
				{ model = "gateway/qwen3.5", effort = "medium", api_key = "secret-key" }
			)
			local s = h:start_session({
				id = "sess-1",
				workspace = "/tmp/ws",
				instructions = { "Be concise." },
				environment = {},
			}, 30000)
			assert(s.status == "confirmed", "start_session failed")
			assert(h:has_background_job(s.value) == false)
			assert(h:read_quota() == nil)

			local t1 = h:start_turn(s.value, {
				id = "turn-1",
				session_id = "sess-1",
				input_text = "call mcp",
				attachments = {
					{ path = "/tmp/ws/pic.png", media_type = "image/png" },
					{ path = "/tmp/ws/notes.txt", media_type = "text/plain" },
				},
			}, "stream-1", 30000)
			assert(t1.ok == true)
			local steered = h:steer_turn(s.value, { id = "turn-1" }, "keep brief", 5000)
			assert(steered == true)
			-- Yield so read_loop & respond_ui complete turn-1
			for _ = 1, 20 do
				coroutine.yield("yield")
			end

			-- Immediate handled extension command finishes without agent_settled
			local t2 = h:start_turn(s.value, { id = "turn-2", session_id = "sess-1", input_text = "/instant" }, "stream-2", 30000)
			assert(t2.ok == true)

			-- Missing image attachment fails the turn cleanly instead of throwing
			local t3 = h:start_turn(s.value, {
				id = "turn-3",
				session_id = "sess-1",
				input_text = "read missing",
				attachments = {
					{ path = "/tmp/ws/missing.png", media_type = "image/png" },
				},
			}, "stream-3", 30000)
			assert(t3.ok == true)

			-- Reconcile returns updated conn.session when get_state reports canonical sessionId
			local rec = h:reconcile_session(s.value, nil, nil, false, 30000)
			local want_reconciled = s.value.provider_thread_id .. "-canonical"
			assert(rec.status == "confirmed" and rec.receipt.provider_thread_id == want_reconciled)
			assert(rec.value.session.provider_thread_id == want_reconciled, "reconcile value.session must reflect updated provider_thread_id")

			h:stop_session(rec.value.session, 5000)
			return {
				provider_thread_id = s.value.provider_thread_id,
				spawn_count = #spawned,
				first_args = bcn.json.array(spawned[1].args),
				second_args = bcn.json.array(spawned[2].args),
				first_sent = bcn.json.array(spawned[1].sent),
			}
		end)
		return bcn.json.encode(result)
	`)
	if err != nil {
		t.Fatalf("runtime lifecycle lua failed: %v", err)
	}
	raw, _ := env.state.ToString(vals[0])
	var got struct {
		ProviderThreadID string           `json:"provider_thread_id"`
		SpawnCount       int              `json:"spawn_count"`
		FirstArgs        []string         `json:"first_args"`
		SecondArgs       []string         `json:"second_args"`
		FirstSent        []map[string]any `json:"first_sent"`
	}
	if err := json.Unmarshal([]byte(raw), &got); err != nil {
		t.Fatalf("decode lifecycle result: %v", err)
	}
	if got.SpawnCount != 2 {
		t.Fatalf("expected 2 spawns (start + reconcile), got %d", got.SpawnCount)
	}
	wantArgs := strings.Join([]string{
		"--mode", "rpc", "--session-id", got.ProviderThreadID, "--approve",
		"--append-system-prompt", "Be concise.",
		"--model", "gateway/qwen3.5", "--thinking", "medium", "--api-key", "secret-key",
	}, " ")
	if strings.Join(got.FirstArgs, " ") != wantArgs || strings.Join(got.SecondArgs, " ") != wantArgs {
		t.Fatalf("unexpected CLI args:\nfirst =%v\nsecond=%v\nwant  =%s", got.FirstArgs, got.SecondArgs, wantArgs)
	}
	if len(approvalRequests) != 1 || approvalRequests[0]["action"] != "mcp__test__get_value" {
		t.Fatalf("expected 1 approval request for confirm, got %+v", approvalRequests)
	}
	// Verify input UI request received immediate cancelled=true response without calling request_approval,
	// and turn-1 prompt included both the non-image attachment note and the image block.
	foundInputCancel := false
	foundAttachedNote := false
	for _, msg := range got.FirstSent {
		if msg["type"] == "extension_ui_response" && msg["id"] == "ui-2" && msg["cancelled"] == true {
			foundInputCancel = true
		}
		if msg["type"] == "prompt" {
			if m, _ := msg["message"].(string); strings.Contains(m, "Attached file: /tmp/ws/notes.txt") {
				if imgs, ok := msg["images"].([]any); ok && len(imgs) == 1 {
					foundAttachedNote = true
				}
			}
		}
	}
	if !foundInputCancel {
		t.Fatalf("expected immediate cancelled extension_ui_response for input dialog, sent=%+v", got.FirstSent)
	}
	if !foundAttachedNote {
		t.Fatalf("expected non-image attachment note and 1 image in turn-1 prompt, sent=%+v", got.FirstSent)
	}
	// Verify source audit sequence parity and cleared turn_id on every closed source.
	counts := map[string]int64{}
	closedSeq := map[string]int64{}
	for _, ev := range env.auditEvs {
		sid, _ := ev.Payload["source_id"].(string)
		switch ev.Name {
		case "harness.source.sent", "harness.source.received":
			counts[sid]++
		case "harness.source.closed":
			if tid, ok := ev.Context["turn_id"]; ok && tid != nil {
				t.Fatalf("harness.source.closed should clear turn_id, got %+v", ev.Context)
			}
			seq, _ := ev.Payload["sequence"].(int64)
			closedSeq[sid] = seq
		}
	}
	if len(counts) != 2 || len(closedSeq) != 2 {
		t.Fatalf("expected 2 closed sources, counts=%v closed=%v", counts, closedSeq)
	}
	for id, n := range counts {
		if closedSeq[id] != n {
			t.Fatalf("source %s closed at sequence %d, recorded %d", id, closedSeq[id], n)
		}
	}
	// Verify turn-1 and turn-2 completed with EOF, and turn-3 failed with attachment.read + EOF.
	completedTurns := map[string]bool{}
	failedAttachmentRead := false
	eofStreams := map[string]bool{}
	for _, msg := range env.sent {
		if msg.Topic != "turn_event" || len(msg.Args) < 2 {
			continue
		}
		streamID, _ := msg.Args[0].(string)
		if msg.Args[1] == nil {
			eofStreams[streamID] = true
			continue
		}
		ev, _ := msg.Args[1].(map[string]any)
		payload, _ := ev["payload"].(map[string]any)
		if payload != nil && payload["type"] == "completed" {
			tid, _ := ev["turn_id"].(string)
			completedTurns[tid] = true
		}
		if payload != nil && payload["type"] == "failed" && payload["event_name"] == "attachment.read" {
			tid, _ := ev["turn_id"].(string)
			failure, _ := payload["failure"].(map[string]any)
			if tid == "turn-3" && failure != nil && failure["reason"] == "execution" && failure["needs_reconciliation"] == false {
				failedAttachmentRead = true
			}
		}
	}
	if !completedTurns["turn-1"] || !completedTurns["turn-2"] || !failedAttachmentRead || !eofStreams["stream-1"] || !eofStreams["stream-2"] || !eofStreams["stream-3"] {
		t.Fatalf("unexpected turn outcomes: completed=%v failedAttachmentRead=%v eof=%v", completedTurns, failedAttachmentRead, eofStreams)
	}
}
