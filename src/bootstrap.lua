local ctx = {
  handshake = false,
}

-- Coroutine-based wait/wake (no Zig primitives needed)

local waiters = {}

local function wait(key)
  local co = coroutine.running()
  if not co then
    error("wait() must be called from a coroutine")
  end
  waiters[key] = waiters[key] or {}
  table.insert(waiters[key], co)
  return coroutine.yield()
end

local function wake(key, ...)
  local list = waiters[key]
  if not list then return end
  waiters[key] = nil
  for _, co in ipairs(list) do
    coroutine.resume(co, ...)
  end
end

-- sleep implemented via timer + wait

local function sleep(ms)
  local id = envoy.timer(ms)
  wait("_timer:" .. id)
end

-- Timer callback from Zig

function envoy._on_timer(id)
  wake("_timer:" .. id)
end

-- Helper to send error responses

local function send_error(request_id, message)
  envoy.send(0, {"error", request_id, tostring(message)})
end

local function send_ok(request_id, message)
  envoy.send(0, {"ok", request_id, message})
end

-- Control message handlers

local handlers = {}

handlers.hello = function(msg)
  if ctx.handshake then
    return send_error(nil, "hello already completed")
  end
  ctx.handshake = true
  envoy.send(0, {"hello_ok", "envoy", 1})
end

handlers.ping = function(msg)
  envoy.send(0, {"pong", msg[2]})
end

handlers.shutdown = function(msg)
  envoy.send(0, {"ok", msg[2], "shutting down"})
  envoy.shutdown()
end

handlers.load_chunk = function(msg)
  local request_id, name, source = msg[2], msg[3], msg[4]
  local fn, err = load(source, name)
  if not fn then
    return send_error(request_id, err)
  end
  local ok, err2 = pcall(fn)
  if not ok then
    return send_error(request_id, tostring(err2))
  end
  send_ok(request_id, "chunk loaded")
end

handlers.lua_call = function(msg)
  local request_id, function_name = msg[2], msg[3]
  local args = msg[4] or {}

  local fn = _G[function_name]
  if type(fn) ~= "function" then
    return send_error(request_id, "unknown Lua function: " .. tostring(function_name))
  end

  local results = table.pack(pcall(fn, table.unpack(args)))
  if not results[1] then
    return send_error(request_id, tostring(results[2]))
  end

  local value = results[2]
  if value == nil then value = nil end
  envoy.send(0, {"lua_result", request_id, value})
end

handlers.list_processes = function(msg)
  local request_id = msg[2]
  local procs = envoy.processes()
  envoy.send(0, {"processes", request_id, procs})
end

handlers.create_process = function(msg)
  local request_id, cwd, argv, pty = msg[2], msg[3], msg[4], msg[5]
  local ok, pid = pcall(envoy.spawn, {
    argv = argv,
    cwd = cwd,
    pty = pty,
  })
  if not ok then
    return send_error(request_id, tostring(pid))
  end
  envoy.send(0, {"process_created", request_id, pid})
end

handlers.resize_process = function(msg)
  local request_id, process_id, rows, cols = msg[2], msg[3], msg[4], msg[5]
  local ok, err = pcall(envoy.resize, process_id, rows, cols)
  if not ok then
    return send_error(request_id, tostring(err))
  end
  send_ok(request_id, "process resized")
end

handlers.open_stream = function(msg)
  local request_id, stream_id, kind, process_id, replay_bytes = msg[2], msg[3], msg[4], msg[5], msg[6]
  local ok, err = pcall(envoy.bind, process_id, stream_id, replay_bytes)
  if not ok then
    return send_error(request_id, tostring(err))
  end
  envoy.send(0, {"stream_opened", request_id, stream_id, kind, process_id})
end

handlers.close_stream = function(msg)
  local request_id, stream_id = msg[2], msg[3]
  envoy.unbind(stream_id)
  send_ok(request_id, "stream closed")
end

-- Main dispatch

function envoy._on_control(msg)
  if type(msg) ~= "table" or #msg < 1 then
    return send_error(nil, "invalid message")
  end

  local msg_type = msg[1]

  if not ctx.handshake and msg_type ~= "hello" then
    return send_error(nil, "hello must be sent first")
  end

  local handler = handlers[msg_type]
  if not handler then
    return send_error(msg[2], "unexpected control message for daemon")
  end

  local ok, err = pcall(handler, msg)
  if not ok then
    send_error(msg[2], tostring(err))
  end
end

function envoy._on_stream(stream_id, data)
  -- Inbound stream data from client is routed directly to processes by Zig.
  -- This callback exists for future extensibility.
end

function envoy._on_process_exit(process_id, exit_status)
  if ctx.handshake then
    envoy.send(0, {"process_exited", process_id, exit_status})
  end
end

function envoy._on_stream_close(stream_id, reason)
  if ctx.handshake then
    envoy.send(0, {"stream_closed", stream_id, reason})
  end
end

function envoy._on_connect()
  -- Client connected; state is fresh.
end

function envoy._on_disconnect()
  ctx.handshake = false
  envoy.unbind_all()
end

-- Export utilities to the global envoy table for user code
envoy.wait = wait
envoy.wake = wake
envoy.sleep = sleep
