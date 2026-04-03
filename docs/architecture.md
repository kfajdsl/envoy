# Envoy Core Architecture

## Overview

Envoy now runs as a long-lived single-client daemon. The shipped `envoy` binary starts the daemon only, and the separate `envoy-test-client` binary speaks the control protocol for local testing.

The current implementation is split into:

- `src/daemon.zig`: UDS listener, single-client lifecycle, control-message dispatch, and connection teardown.
- `src/transport.zig`: length-prefixed `stream_id + payload` framing for byte-stream transports.
- `src/protocol.zig`: MessagePack control-stream messages on logical stream `0`.
- `src/lua_runtime.zig`: restricted embedded Lua runtime with coroutine suspension and timer-based resume.
- `src/host_api.zig`: timer wakeups and process/control access exposed to the Lua runtime.
- `src/process.zig`: process creation (PTY or pipe mode), child reaping, replay buffering, and logical stream attachment.
- `src/test_client.zig`: standalone protocol client for smoke tests and integration work.

## Daemon Lifecycle

- The initial transport backend is a local Unix domain socket.
- The default socket path is `/tmp/envoy-<uid>/daemon.sock`.
- Envoy accepts at most one live client connection at a time.
- When a client disconnects, connection-scoped tasks and stream bindings are cleaned up, but daemon-owned process state remains alive.
- A shutdown request drains the final control reply, closes the client, and then stops the event loop.

## Wire Format

All traffic shares one byte-stream transport connection.

- Outer frame: `u32be frame_len` + `i32be stream_id` + opaque payload bytes.
- `frame_len` includes the `stream_id` field plus payload bytes.
- Logical stream `0` is reserved for control traffic.
- Nonzero logical streams carry opaque payload bytes and are currently used for process I/O.

## Control Stream

Control payloads on stream `0` are MessagePack arrays. The current message set covers:

- handshake: `hello`, `hello_ok`
- liveness: `ping`, `pong`, `shutdown`
- code loading: `load_chunk`, `lua_call`, `lua_result`
- process lifecycle: `list_processes`, `processes`, `create_process`, `process_created`, `resize_process`
- stream binding: `open_stream`, `stream_opened`, `close_stream`, `stream_closed`
- async events: `process_exited`
- generic status: `ok`, `error`

The daemon enforces a `hello` handshake before any non-handshake traffic is accepted.

## Lua Runtime Contract

The embedded Lua runtime keeps `src/lua.zig` as the thin C API layer and moves runtime behavior into `src/lua_runtime.zig`.

Current policy:

- Only selected standard libraries are opened: `base`, `coroutine`, `string`, `table`, `math`, and `utf8`.
- Unsafe globals such as `load`, `loadfile`, `dofile`, `package`, `require`, `os`, `io`, and `debug` are removed.
- Client-loaded chunks execute in the shared daemon Lua state and may define global functions.
- `lua_call` invokes a named global Lua function in a fresh coroutine.
- `envoy.sleep(ms)` suspends the current coroutine and resumes it from the `libxev` loop on timer completion.
- `envoy.list_processes()` returns the current in-memory process view.
- `envoy.log(message)` writes to the daemon log.

Hot reload is in-place: reloading a chunk updates future global lookups, while already-running coroutines keep the closures and captured state they already hold.

## Process Model

Processes are created with either `openpty` (PTY mode) or pipes (pipe mode), plus explicit child setup:

- stable numeric process ids
- PTY master or pipe endpoints owned by the daemon
- child process watched through `libxev` process notifications
- resize history stored in memory (PTY mode only)
- bounded raw output replay buffer per process
- optional attachment of a nonzero logical stream for bidirectional process I/O

When a process is attached:

- client frames on that logical stream are written to the process
- process output is forwarded back on the same logical stream
- the replay buffer can be replayed immediately on attach

When the client disconnects, the stream binding is removed but the process itself remains alive.

## Ownership Rules

- Daemon-owned state: loaded Lua code, processes, replay buffers, and process metadata.
- Connection-owned state: pending `lua_call` tasks and logical stream attachments.
- Lua wrapper lifetime does not own process lifetime.
- Process exit produces a `process_exited` control event and detaches any bound stream.

## Current Boundaries

- The daemon is local-only and single-client.
- Process and Lua state are in-memory only and do not survive daemon restart.
- The Emacs bootstrap layer is not implemented yet.
- The test client is intentionally a debug/integration helper, not part of the normal runtime surface.
