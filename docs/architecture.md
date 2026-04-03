# Envoy Core Architecture

## Overview

Envoy runs as a long-lived single-client daemon. The Zig layer acts as a minimal kernel providing transport, process management, and event loop integration. All control protocol dispatch and handler logic lives in Lua, loaded as an embedded bootstrap script at startup.

The implementation is split into:

- `src/daemon.zig`: UDS listener, single-client lifecycle, frame routing to Lua or process manager.
- `src/transport.zig`: length-prefixed `stream_id + payload` framing for byte-stream transports.
- `src/lua_runtime.zig`: embedded Lua VM, host function bindings, event dispatch to Lua, timer management.
- `src/lua_msgpack.zig`: generic bidirectional Lua value / MessagePack conversion.
- `src/bootstrap.lua`: control message handlers, handshake state machine, coroutine-based wait/wake, event callbacks.
- `src/process.zig`: process creation (PTY or pipe mode), child reaping, replay buffering, and logical stream attachment.
- `src/lua.zig`: thin Zig wrapper around the Lua C API.
- `src/msgpack.zig`: MessagePack encoder/decoder.
- `src/test_client.zig`: standalone protocol client for smoke tests and integration work.

## Architecture

```
Client -> Transport (Zig) -> decode msgpack -> Lua _on_control(msg)
                                                    |
                                              Lua handlers
                                                    |
                                          envoy.send/spawn/bind/...
                                                    |
                                            Zig host functions
                                                    |
                                      Transport / Process Manager (Zig)
```

Zig calls Lua event handlers as plain synchronous `pcall`s within xev event loop callbacks. There is no separate Lua event loop. Lua manages its own coroutines via `coroutine.create/resume/yield` for async flows like stream ACK patterns.

## Daemon Lifecycle

- The transport backend is a local Unix domain socket at `/tmp/envoy-<uid>/daemon.sock`.
- Envoy accepts at most one live client connection at a time.
- When a client connects, Lua's `_on_connect` is called.
- When a client disconnects, Lua's `_on_disconnect` is called, which unbinds all streams.
- Process state survives client disconnections.

## Wire Format

All traffic shares one byte-stream transport connection.

- Outer frame: `u32be frame_len` + `i32be stream_id` + opaque payload bytes.
- `frame_len` includes the `stream_id` field plus payload bytes.
- Logical stream `0` is reserved for control traffic (MessagePack-encoded arrays).
- Nonzero logical streams carry opaque payload bytes for process I/O.

## Control Protocol

Control payloads on stream `0` are MessagePack arrays where the first element is a string message type tag. The protocol is defined entirely in `bootstrap.lua`. Current message types:

**Client -> Server:**
- `["hello", client_name]` -- initiate handshake
- `["ping", request_id]` -- liveness check
- `["shutdown", request_id]` -- stop daemon
- `["load_chunk", request_id, name, source]` -- load Lua code
- `["lua_call", request_id, function_name, [args]]` -- call a Lua function
- `["list_processes", request_id]` -- list managed processes
- `["create_process", request_id, cwd, [argv], pty]` -- spawn process
- `["resize_process", request_id, process_id, rows, cols]` -- resize PTY
- `["open_stream", request_id, stream_id, kind, process_id, replay_bytes]` -- bind stream
- `["close_stream", request_id, stream_id]` -- unbind stream

**Server -> Client:**
- `["hello_ok", server_name, protocol_version]`
- `["pong", request_id]`
- `["ok", request_id, message]`
- `["error", request_id_or_nil, message]`
- `["lua_result", request_id, value]`
- `["processes", request_id, [summaries]]`
- `["process_created", request_id, process_id]`
- `["stream_opened", request_id, stream_id, kind, process_id]`
- `["stream_closed", stream_id, reason]`
- `["process_exited", process_id, exit_status]`

Adding new message types requires only editing `bootstrap.lua` -- no Zig recompilation needed.

## Zig Host Functions

The `envoy` global table exposes these primitives to Lua:

| Function | Purpose |
|---|---|
| `envoy.send(stream_id, value)` | Encode Lua value as msgpack, send as frame |
| `envoy.send_raw(stream_id, bytes)` | Send raw bytes as frame payload |
| `envoy.spawn({argv, cwd, pty})` | Fork/exec a process, return pid |
| `envoy.resize(pid, rows, cols)` | Resize a PTY |
| `envoy.bind(pid, stream_id, replay?)` | Attach a stream to a process |
| `envoy.unbind(stream_id)` | Detach a stream |
| `envoy.unbind_all()` | Detach all streams |
| `envoy.processes()` | List process summaries |
| `envoy.shutdown()` | Stop the daemon |
| `envoy.timer(ms)` | Schedule a timer, returns ID |
| `envoy.log(msg)` | Write to daemon log |

## Lua Callbacks (Zig -> Lua)

| Callback | When |
|---|---|
| `envoy._on_control(msg)` | Control message received on stream 0 |
| `envoy._on_stream(stream_id, data)` | Data on a non-control stream |
| `envoy._on_process_exit(pid, status)` | Process exited |
| `envoy._on_stream_close(stream_id, reason)` | Stream was detached |
| `envoy._on_connect()` | Client connected |
| `envoy._on_disconnect()` | Client disconnected |
| `envoy._on_timer(id)` | Timer fired |

## Lua Runtime

- Selected standard libraries are opened: `base`, `coroutine`, `string`, `table`, `math`, `utf8`.
- `load` is available for self-hosted code loading.
- Unsafe globals (`loadfile`, `dofile`, `package`, `require`, `os`, `io`, `debug`) are removed.
- The bootstrap script defines `envoy.wait(key)`, `envoy.wake(key)`, and `envoy.sleep(ms)` for coroutine-based async coordination.
- User code can override or extend handlers at runtime via `load_chunk`.

## Process Model

Processes are created with either `openpty` (PTY mode) or pipes (pipe mode):

- Stable numeric process IDs.
- PTY master or pipe endpoints owned by the daemon.
- Child process watched through xev process notifications.
- Bounded raw output replay buffer per process.
- Optional attachment of a nonzero logical stream for bidirectional process I/O.
- Process exit produces a `process_exited` event routed through Lua.

## Ownership Rules

- Daemon-owned state: Lua VM, processes, replay buffers, process metadata.
- Connection-scoped state: stream bindings (cleaned up on disconnect via Lua's `_on_disconnect`).
- Process lifetime is independent of client connections.
