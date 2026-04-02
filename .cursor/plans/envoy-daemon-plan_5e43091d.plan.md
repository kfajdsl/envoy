---
name: envoy-daemon-plan
overview: Define the Envoy core as a long-lived single-client Zig daemon with libxev, a coroutine-aware embedded Lua runtime, PTY/session ownership, and a minimal Emacs bootstrap for deploy/start/connect/load-code. Use one bidirectional multiplexed transport connection with a minimal outer frame of `stream_id + payload`, MessagePack only on control stream `0`, and raw opaque payloads on other streams. Defer TRAMP handlers and higher-level workflows to client-provided Lua layered on top of that stream.
todos:
  - id: package-libxev
    content: "Make `libxev` and build wiring the first milestone: mirror the existing Lua dependency flow for libxev in `flake.nix`, `build.zig.zon`, and `build.zig`, simplify `flake.nix` by removing unnecessary `nixpkgs` cross-compilation scaffolding, and rely on Zig's native cross-compilation for target-aware release outputs."
    status: completed
  - id: refactor-runtime-layout
    content: Split the current executable into a server entrypoint, transport, async host API, and PTY/session modules; keep `src/lua.zig` as thin Lua C API wrappers and add `src/lua_runtime.zig` for the higher-level embedded runtime; add a short core architecture doc; and add a separate Zig test-client build target for protocol and integration testing.
    status: pending
  - id: implement-stream-protocol
    content: Build the single bidirectional multiplexed transport with a minimal outer frame of `stream_id + payload`, add a length prefix for byte-stream backends such as UDS or stdio, reserve stream `0` for MessagePack control messages, and keep nonzero streams as opaque payload channels without hard-coding an RPC model into Zig.
    status: pending
  - id: daemon-over-uds
    content: Implement the initial local UDS backend for the single transport connection, enforce the single-client invariant on the daemon, and add a separate Zig test client target instead of runtime helper CLIs such as `envoy attach`.
    status: pending
  - id: pty-session-core
    content: Add PTY allocation, child lifecycle management, stable session ids, bounded raw-output replay buffers, and opaque PTY/session references exposed to Lua.
    status: pending
  - id: lua-runtime-contract
    content: Embed Lua with coroutine-aware async host APIs, a restricted non-blocking stdlib surface, and safe module/code loading semantics.
    status: pending
  - id: emacs-bootstrap-core
    content: Build only the minimal Emacs-side core for deploy, start, connect, load Lua code, and speak the single multiplexed transport, including PTY/data substreams over the same connection.
    status: pending
  - id: tests-and-release-matrix
    content: Add protocol, PTY, Lua scheduler, hot-reload, stress, and cross-target release validation for Linux musl and aarch64-darwin.
    status: pending
isProject: false
---

# Envoy Core Plan

## Scope

- Use a long-lived daemon that survives disconnects and communicates over exactly one bidirectional client connection at a time.
- Treat the transport as one multiplexed stream connection with logical substreams inside it; do not special-case PTY attachment as a separate CLI or separate transport path.
- Use a local UDS backend first for development and testing, but keep the transport abstraction independent of that backend.
- Use a hybrid PTY persistence model: v1 stores raw PTY output plus session metadata, resize history, and attach state; the protocol/storage should leave room for future terminal-state checkpoints if exact reattach semantics become necessary.
- Keep the first implementation single-client only. Multiple Emacs clients connected to the same Envoy daemon concurrently are out of scope.
- Do not target TRAMP-RPC wire compatibility, method compatibility, or handler compatibility.
- Keep Zig responsible for transport, daemon lifecycle, Lua embedding, libxev integration, and PTY/session ownership.
- Treat all higher-level behavior as client-loaded Lua running on the server.
- Keep the Emacs side minimal for now: deploy the binary, ensure the daemon is running, open the single transport connection, send/receive frames, load Lua code, and use logical PTY/data substreams over that same connection.

## Explicit Non-Goals

- No built-in TRAMP handlers, `make-process` plumbing, Magit integration, filesystem watch layer, or fixed file API in the core plan.
- No Zig-owned batch or pipelining API as a first-class feature. If a client wants multi-step behavior, it should be able to express that in Lua.
- No requirement that Zig core expose a fixed RPC catalog beyond whatever minimal control is needed to bootstrap Lua code and sessions.
- No runtime helper CLI for normal protocol traffic. The shipped server binary is just the daemon; any Zig client executable exists only as a separate test/debug target.
- No first-milestone remote transport backend beyond the local UDS testing backend. The core should abstract over transport, but remote stream carriage can be added after the local protocol and runtime are solid.

## Why This Fits The Current Repo

- [src/main.zig](src/main.zig) and [src/lua.zig](src/lua.zig) already prove the basic Zig-embeds-Lua direction. The plan should preserve [src/lua.zig](src/lua.zig) as the low-level wrapper layer over the Lua C API and build the actual embedded runtime separately in [src/lua_runtime.zig](src/lua_runtime.zig).
- [flake.nix](flake.nix) plus [build.zig.zon](build.zig.zon) already establish most of the packaging pattern you want to reuse for `libxev`: fetch with Nix, symlink in the shell hook, consume as a local Zig path dependency. The remaining cleanup is to stop modeling cross-compilation through `nixpkgs`, since Zig can handle the target matrix directly.
- The `tramp-rpc` docs in [scratch/emacs-tramp-rpc/README.org](scratch/emacs-tramp-rpc/README.org) and [scratch/emacs-tramp-rpc/doc/TECHNICAL_COMPARISON.org](scratch/emacs-tramp-rpc/doc/TECHNICAL_COMPARISON.org) remain useful only as reference for remote deployment and Emacs integration ideas, not as an API or protocol target.

## Target Architecture

```mermaid
flowchart LR
  emacs[Emacs core] --> transport["Single bidirectional transport"]
  testClient["Zig test client"] --> transport
  transport --> daemon["envoy daemon"]
  daemon --> mux["Stream multiplexer"]
  mux --> control["Stream 0: control (MessagePack)"]
  mux --> data["Stream N: opaque payloads"]
  control --> luaSched["Lua coroutine scheduler"]
  data --> ptyMgr["PTY manager"]
  luaSched --> hostApi["Async host API"]
  hostApi --> xevLoop["libxev loop"]
  hostApi --> loader["Code/module loader"]
```

## Core Design Decisions

- Keep the outer transport frame as minimal as possible: `stream_id:int32` plus opaque payload bytes, with an added length prefix when the backend is a raw byte stream such as UDS or stdio.
- Reserve `stream_id = 0` for the control stream. Control stream payloads are MessagePack and can define message types, handshakes, stream-open semantics, and other control traffic. Nonzero streams are opaque payload channels whose meaning is established by the control stream.
- Represent PTY I/O as ordinary nonzero logical streams on the same connection rather than as a separate attach path or special external helper command.
- Keep the transport abstraction backend-agnostic. The first backend is local UDS for testing, but the protocol should not assume UDS or CLI helpers.
- Accept at most one live client transport connection at a time in v1.
- Expose PTYs and sessions to Lua as opaque references managed by Zig, similar in spirit to how an editor runtime exposes host-owned objects to its extension language.
- Make hot-loading and replacing Lua code a first-class concern so daemon-owned PTYs and session state survive client disconnects and script reloads.
- Use libxev as the foundation for all non-blocking I/O and timer integration, but keep PTY/session semantics in Envoy's own Zig layer.
- Make persistence boundaries explicit in v1: PTYs, session metadata, loaded Lua modules, and in-memory buffers survive client disconnects and Lua reloads, but not daemon restart unless persistence is added later.

## Lua Execution Model

- Do not call `luaL_openlibs` and expose the whole standard library by default.
- Plan a whitelist-based Lua environment for v1: keep pure computation/runtime pieces such as `base`, `string`, `table`, `math`, `utf8`, and `coroutine`, and treat `package`, `os`, `io`, `debug`, `loadfile`, `dofile`, and native-module loading as restricted or replaced surfaces.
- Make Envoy-provided host APIs the only supported path for I/O. Those APIs should be asynchronous and coroutine-friendly.
- Have each async host call suspend the current Lua coroutine and resume it when the corresponding libxev completion fires.
- Keep blocking work out of Lua entirely. If something cannot be expressed as a non-blocking host API, it should stay in Zig until a safe async boundary exists.
- Replace the default Lua module loading story with an Envoy-controlled loader so Emacs can push named chunks or modules, address them by name or digest, and reload them without exposing unrestricted filesystem-based `require`.

## Core Subsystems

### 1. Transport And Multiplexing Layer

- Implement the outer frame as `stream_id:int32 + payload:bytes`, with a length prefix for byte-stream backends that do not preserve message boundaries.
- Reserve `stream_id = 0` for MessagePack-encoded control traffic.
- Treat nonzero streams as opaque payload channels. If a stream is carrying PTY bytes, file bytes, or some other binary flow, that is a control-stream decision, not a transport-level type system.
- Use the same multiplexing layer for PTY I/O so interactive processes do not need a separate attach protocol.
- Keep ordering, backpressure, and flow-control rules explicit so control traffic and high-volume PTY/data traffic can share the same connection safely.

### 2. Daemon Lifecycle And Socket Ownership

- Implement the initial backend as a local UDS listener/connector in a user-private location for development and testing.
- Provide a small control surface on stream `0` for ensuring the daemon is running, shutting it down, listing sessions, loading code, and opening or closing logical streams.
- Keep the shipped runtime surface minimal: the main binary runs the daemon only.
- Add a separate Zig client target that can speak the protocol for local testing and integration tests, but do not make it part of the normal runtime design.
- Keep the security model local and conservative in v1: local-only testing backend, user-private socket, and a single allowed client connection at a time.

### 3. Lua Runtime And Module Loading

- Keep [src/lua.zig](src/lua.zig) focused on thin Zig wrappers around the Lua C API, such as converting integer return codes into Zig errors and exposing small typed helpers.
- Build the actual embedded runtime in [src/lua_runtime.zig](src/lua_runtime.zig), using [src/lua.zig](src/lua.zig) as its low-level substrate.
- Replace the current one-shot demo in [src/main.zig](src/main.zig) with a real embedded runtime that can load named chunks or modules supplied by the client.
- Define a stable loader story so Emacs can push Lua code, update it, and replace it without restarting the daemon.
- Keep daemon-owned state and Lua-owned state clearly separated so reloading scripts does not orphan PTYs or corrupt scheduler state.
- Treat hot reload as in-place code replacement within the same Lua state: future event dispatch uses whatever Lua functions/tables are currently installed, while already-suspended coroutines continue with whatever code and captured state they already hold.
- Do not attempt to migrate suspended coroutines to newly loaded code. In practice this is acceptable because handlers are expected to be fairly short-lived; new code applies to new events/work.
- Treat loaded code as daemon-memory state in v1 rather than durable storage. On daemon restart, the client is responsible for reconnecting and reloading the Lua modules it depends on.

### 4. Coroutine-Aware Async Host API

- Build a Zig-to-Lua bridge that lets Zig deliver inbound control-stream events and host completions into Lua, while Lua itself decides how to dispatch those events to whatever handler functions or tables are currently installed.
- Expose only non-blocking primitives through that bridge.
- Resume suspended coroutines from libxev completions, timer events, socket readability or writability, and PTY activity.
- Keep the scheduler model simple in v1: one daemon event loop, one Lua state unless real constraints prove otherwise.

### 5. Minimum Host API Surface

- Even though Envoy will not hard-code a wire-level file or process RPC API, the Zig host layer exposed to Lua should still cover the minimum primitives needed to build those behaviors on top: timers, control-stream send/response helpers, logical stream open/write/close operations, filesystem metadata and read or write operations, PTY or session creation and control, and daemon or session introspection.
- Keep these host APIs handle-based and non-blocking so Lua scripts compose them into higher-level client-defined protocols rather than bypassing the scheduler with synchronous calls.

### 6. PTY And Session Core

- Build a POSIX PTY manager around `openpty` or equivalent primitives, with correct child process creation, session leadership, resize handling, signal forwarding, and child reaping.
- Persist per-session metadata: id, command, cwd, env, start time, tty name, resize history, attach state, exit state, and a bounded raw-byte log for replay on reattach.
- Start with the hybrid model you selected: raw PTY output plus session metadata now, while keeping the protocol and storage open to future terminal-state checkpoints.
- Expose PTY/session handles to Lua as opaque objects with minimal manipulation APIs where needed.
- Lua-visible handle objects should be wrappers around Zig-owned resources. Garbage-collecting or losing references to a Lua wrapper must not implicitly destroy the underlying PTY/session; explicit close/kill semantics remain a host-side operation.
- Bind PTY input/output to ordinary nonzero logical streams on demand rather than inventing a separate attach transport.
- Keep raw PTY replay storage in memory in v1, with an explicit bounded ring-buffer policy and truncation semantics rather than implicit unbounded growth or disk persistence.

### 7. Minimal Emacs Bootstrap

- Implement only the small Emacs-side core needed to deploy the server binary, start or connect to the daemon, open the currently available transport backend, speak the control stream protocol, push Lua code, and open or consume nonzero logical streams such as PTY streams.
- Keep all higher-level Emacs features out of the core plan. TRAMP handlers, process abstractions, VC helpers, and other user-facing workflows can be built later on top of this substrate.

## Ownership And Cancellation Rules

- Track long-lived resources by owner: connection-scoped coroutines, logical streams, and pending requests should be cleaned up when the single client transport connection disappears, while daemon-scoped state such as loaded modules and detached PTY sessions should remain alive.
- Make PTY stream bindings explicitly attachable and detachable. Losing the client transport should not imply killing the PTY session unless the caller asked for that lifecycle.
- Reload affects future dispatch only. Suspended coroutines and other long-lived Lua execution contexts keep running with the code/state they already captured.
- Lua wrapper objects do not own PTY/session lifetime. Losing references to a wrapper only affects Lua reachability/GC, not the underlying Zig resource.
- Define cleanup behavior for suspended Lua coroutines waiting on host operations when the client disconnects or the daemon shuts down, but do not introduce extra runtime introspection/cancellation machinery just for reload.

## Implementation Phases

### 1. Package `libxev` And Simplify The Build First

- Do this before further component work so the project can compile and be tested incrementally as the runtime, transport, and PTY layers are introduced.
- Extend [flake.nix](flake.nix) to fetch a pinned `libxev` source tree, symlink it in the shell hook, and make that path available locally.
- Extend [build.zig.zon](build.zig.zon) with a local-path dependency for `libxev`, mirroring the existing `lua` pattern.
- Update [build.zig](build.zig) to wire Lua and `libxev`, and define explicit release outputs for `x86_64-linux-musl`, `aarch64-linux-musl`, and `aarch64-darwin`.
- Simplify [flake.nix](flake.nix) by removing the unnecessary `nixpkgs` cross-compilation scaffolding and relying on Zig's native cross-compilation support instead.

### 2. Document The Core Contract

- Add a short architecture document such as [docs/architecture.md](docs/architecture.md) that records daemon lifecycle, initial transport backend, outer frame layout, `stream_id = 0` control semantics, logical stream lifecycle, Lua scheduling rules, ownership and cancellation rules, persistence boundaries, and session invariants.

### 3. Reshape The Zig Project

- Split [src/main.zig](src/main.zig) into a server entrypoint and internal modules such as [src/daemon.zig](src/daemon.zig), [src/transport.zig](src/transport.zig), [src/lua_runtime.zig](src/lua_runtime.zig), [src/host_api.zig](src/host_api.zig), and [src/session.zig](src/session.zig), while keeping [src/lua.zig](src/lua.zig) as the low-level Lua C API wrapper layer rather than folding runtime logic into it.
- Add a separate Zig client executable target for protocol testing and integration tests.

### 4. Build The Stream Layer First

- Implement the outer framing and multiplexing layer before deciding on higher-level control-stream conventions.
- Start with `stream_id:int32 + payload:bytes` plus a length prefix for the initial byte-stream backend.
- Define the control-stream MessagePack format on `stream_id = 0`, including handshake, stream-open, stream-close, and other control messages.
- Prove that control traffic and high-volume PTY/data traffic can coexist on the same single connection.

### 5. Stand Up The On-Demand Daemon

- Implement the daemon against the initial local UDS backend and enforce the single-client invariant.
- Add only the minimal control-stream messages needed for lifecycle, code loading, session creation, and logical stream binding.

### 6. Build The Lua Runtime Properly

- Replace blanket stdlib exposure with an explicit whitelist.
- Add code loading, module naming, Lua-side event dispatch, coroutine suspension or resume, safe error propagation, and Envoy-controlled module resolution.
- Keep the initial host API narrow and intentionally async-first.

### 7. Add PTY Ownership And Reattach

- Implement PTY-backed session creation, stream binding by stable session id, detach, reconnect, resize, and replay from bounded raw output history.
- Expose PTY/session handles to Lua only after the Zig lifetime rules are clear.

### 8. Add The Minimal Emacs Core

- Implement binary deployment, daemon startup, control-stream communication, Lua code loading, and logical stream handling from Emacs against the initial transport backend that exists at that point.
- Stop there for the first milestone.

## Testing And Release Requirements

- Add codec tests for partial reads, oversized frames, invalid control-stream MessagePack, and mixed control/data traffic.
- Add Lua runtime tests for restricted-stdlib policy, coroutine suspension or resume, handler registration, hot reload, and error propagation.
- Add a standalone Zig test client target so server functionality can be exercised without Emacs.
- Add PTY integration tests that exercise create, logical stream binding, resize, disconnect, reconnect, replay, and child exit on Linux and macOS.
- Add stress tests for high-volume PTY output and slow clients so backpressure behavior is known early.
- Add flake outputs and CI coverage for the three intended release targets, with static musl binaries for Linux and the mostly-static Darwin build you described, but use Zig target selection rather than `nixpkgs` cross toolchain matrices.

## Key Risks To Design Around

- Because Lua should run within the daemon's evented runtime, blocking stdlib features and synchronous host APIs are architectural hazards and should be omitted rather than exposed.
- Hot-reloading Lua itself should be straightforward if Zig only feeds events into the Lua runtime and Lua owns dispatch; the real care is simply that already-suspended coroutines keep their captured code/state while new events use the new code.
- PTY/session semantics differ subtly across Linux and Darwin, especially around child reaping and terminal lifecycle.
- A long-lived daemon with PTY ownership needs a conservative local-only posture for the initial UDS backend and a clear single-client policy.
- A very minimal outer framing format is desirable, but it requires discipline around control-stream conventions so later Lua-layer protocols do not accidentally depend on transport details.

## Recommended Delivery Order

1. `libxev` packaging, `flake.nix` simplification, and target-aware build wiring.
2. Architecture doc and module refactor.
3. Minimal outer framing, multiplexing, and control-stream handshake.
4. Local UDS backend, single-client daemon, and standalone Zig test client.
5. Restricted Lua runtime plus coroutine-aware async host API.
6. PTY/session core with stream binding, detach, reconnect, and replay.
7. Minimal Emacs bootstrap for deploy, start, connect, load-code, and logical stream handling.

