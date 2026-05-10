local ctx = {
  handshake = false,
  next_server_stream_id = -1,
  next_file_op_id = 1,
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

local function next_file_op_id()
  local id = ctx.next_file_op_id
  ctx.next_file_op_id = id + 1
  return id
end

local function await_file_op(start)
  local op_id = next_file_op_id()
  start(op_id)
  local ok, a, b = wait("_file:" .. op_id)
  if not ok then
    error(a)
  end
  return a, b
end

-- Timer callback from Zig

function envoy._on_timer(id)
  wake("_timer:" .. id)
end

function envoy._on_file_op(op_id, ok, a, b)
  wake("_file:" .. op_id, ok, a, b)
end

-- Helper to send error responses

local function send_error(request_id, message)
  envoy.send(0, {"error", request_id, tostring(message)})
end

local function send_ok(request_id, message)
  envoy.send(0, {"ok", request_id, message})
end

-- Control message handlers

local core_handlers = {}
local user_handlers = {}

envoy.handlers = setmetatable({}, {
  __index = user_handlers,
  __newindex = function(_, name, handler)
    if core_handlers[name] ~= nil then
      error("cannot override built-in control handler: " .. tostring(name), 2)
    end
    if handler ~= nil and type(handler) ~= "function" then
      error("control handler must be a function: " .. tostring(name), 2)
    end
    user_handlers[name] = handler
  end,
  __metatable = false,
})

local handlers = core_handlers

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
  local request_id, stream_id, process_id, replay_bytes = msg[2], msg[3], msg[4], msg[5]
  local ok, err = pcall(envoy.bind, process_id, stream_id, replay_bytes)
  if not ok then
    return send_error(request_id, tostring(err))
  end
  envoy.send(0, {"stream_opened", request_id, stream_id, process_id})
end

handlers.ack_stream = function(msg)
  local request_id, stream_id = msg[2], msg[3]
  local ok, err = pcall(envoy._ack_stream, stream_id)
  if not ok then
    return send_error(request_id, tostring(err))
  end
  send_ok(request_id, "stream acked")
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

  local handler = core_handlers[msg_type]
  if not handler then
    local handler_table = envoy.handlers
    if type(handler_table) ~= "table" then
      return send_error(msg[2], "control handler table unavailable")
    end

    handler = handler_table[msg_type]
    if type(handler) ~= "function" then
      return send_error(msg[2], "unexpected control message for daemon")
    end
  end

  local ok, err = pcall(handler, msg)
  if not ok then
    send_error(msg[2], tostring(err))
  end
end

function envoy._on_stream(stream_id, data)
  -- Process-bound stream data is consumed in Zig.
  -- Any other inbound stream is dispatched here for Lua-defined handlers.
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
  ctx.next_server_stream_id = -1
  ctx.next_file_op_id = 1
  envoy.unbind_all()
end

-- Export utilities to the global envoy table for user code
envoy.wait = wait
envoy.wake = wake
envoy.sleep = sleep

function envoy.alloc_server_stream_id()
  local stream_id = ctx.next_server_stream_id
  ctx.next_server_stream_id = stream_id - 1
  return stream_id
end

function envoy.file_open(path, opts)
  return envoy._file_open(path, opts or {})
end

function envoy.file_pread(file_id, offset, max_bytes)
  return await_file_op(function(op_id)
    envoy._file_pread(file_id, op_id, offset, max_bytes)
  end)
end

function envoy.file_pwrite(file_id, offset, data)
  return await_file_op(function(op_id)
    envoy._file_pwrite(file_id, op_id, offset, data)
  end)
end

function envoy.file_close(file_id)
  return await_file_op(function(op_id)
    envoy._file_close(file_id, op_id)
  end)
end
