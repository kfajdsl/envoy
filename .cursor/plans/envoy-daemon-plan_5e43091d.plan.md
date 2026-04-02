---
name: envoy-daemon-plan
overview: Define the Envoy core as a long-lived per-user Zig daemon with libxev, a coroutine-aware embedded Lua runtime, PTY/session ownership, and a minimal Emacs bootstrap for deploy/start/connect/load-code. Defer TRAMP handlers and higher-level workflows to client-provided Lua layered on top of a generic bidirectional MessagePack stream.
todos:
  - id: refactor-runtime-layout
    content: Split the current executable into CLI, daemon, transport, async host API, and PTY/session modules; keep `src/lua.zig` as thin Lua C API wrappers and add `src/lua_runtime.zig` for the higher-level embedded runtime; add a short core architecture doc.
    status: in_progress
  - id: package-libxev
    content: Mirror the existing Lua dependency flow for libxev in `flake.nix`, `build.zig.zon`, and `build.zig`, including target-aware release outputs.
    status: completed
  - id: implement-stream-protocol
    content: Build a length-prefixed bidirectional MessagePack stream with typed envelopes, binary payload support, and version/capability negotiation, without hard-coding an RPC model into Zig.
    status: pending
  - id: daemon-over-uds
    content: Implement a per-user on-demand Unix-socket daemon plus `envoy attach` and basic control/load-code clients.
    status: pending
  - id: pty-session-core
    content: Add PTY allocation, child lifecycle management, stable session ids, bounded raw-output replay buffers, and opaque PTY/session references exposed to Lua.
    status: pending
  - id: lua-runtime-contract
    content: Embed Lua with coroutine-aware async host APIs, a restricted non-blocking stdlib surface, and safe module/code loading semantics.
    status: pending
  - id: emacs-bootstrap-core
    content: Build only the minimal Emacs-side core for deploy, start, connect, load Lua code, and attach to sessions.
    status: pending
  - id: tests-and-release-matrix
    content: Add protocol, PTY, Lua scheduler, hot-reload, stress, and cross-target release validation for Linux musl and aarch64-darwin.
    status: pending
isProject: false
---

# Envoy Core Plan

## Scope

- Use a per-user daemon reachable over a Unix socket, started on demand by Emacs or `envoy attach`, and kept alive independently of the SSH session.
- Use a hybrid PTY persistence model: v1 stores raw PTY output plus session metadata, resize history, and attach state; the protocol/storage should leave room for future terminal-state checkpoints if exact reattach semantics become necessary.
- Keep the first implementation single-host and single-user, with one active interactive attachment per PTY in v1.
- Do not target TRAMP-RPC wire compatibility, method compatibility, or handler compatibility.
- Keep Zig responsible for transport, daemon lifecycle, Lua embedding, libxev integration, and PTY/session ownership.
- Treat all higher-level behavior as client-loaded Lua running on the server.
- Keep the Emacs side minimal for now: deploy the binary, ensure the daemon is running, connect, send/receive frames, load Lua code, and attach to PTY-backed sessions.

## Explicit Non-Goals

- No built-in TRAMP handlers, `make-process` plumbing, Magit integration, filesystem watch layer, or fixed file API in the core plan.
- No Zig-owned batch or pipelining API as a first-class feature. If a client wants multi-step behavior, it should be able to express that in Lua.
- No requirement that Zig core expose a fixed RPC catalog beyond whatever minimal control is needed to bootstrap Lua code and sessions.

## Why This Fits The Current Repo

- [src/main.zig](src/main.zig) and [src/lua.zig](src/lua.zig) already prove the basic Zig-embeds-Lua direction. The plan should preserve [src/lua.zig](src/lua.zig) as the low-level wrapper layer over the Lua C API and build the actual embedded runtime separately in [src/lua_runtime.zig](src/lua_runtime.zig).
- [flake.nix](flake.nix) plus [build.zig.zon](build.zig.zon) already establish the packaging pattern you want to reuse for `libxev`: fetch with Nix, symlink in the shell hook, consume as a local Zig path dependency.
- The `tramp-rpc` docs in [scratch/emacs-tramp-rpc/README.org](scratch/emacs-tramp-rpc/README.org) and [scratch/emacs-tramp-rpc/doc/TECHNICAL_COMPARISON.org](scratch/emacs-tramp-rpc/doc/TECHNICAL_COMPARISON.org) remain useful only as reference for remote deployment and Emacs integration ideas, not as an API or protocol target.

## Target Architecture

```mermaid
flowchart LR
  emacs[Emacs core] --> cli["envoy attach / control"]
  cli --> uds["User Unix socket"]
  daemon["envoy daemon"] --> uds
  daemon --> stream["Msgpack stream"]
  stream --> luaSched["Lua coroutine scheduler"]
  luaSched --> hostApi["Async host API"]
  hostApi --> xevLoop["libxev loop"]
  hostApi --> ptyMgr["PTY manager"]
  hostApi --> loader["Code/module loader"]
```

## Core Design Decisions

- Keep the wire layer generic: a bidirectional length-prefixed MessagePack stream with typed envelopes and binary payloads. If request/response semantics are useful, they can be implemented in Lua or on the client side rather than baked into Zig.
- Expose PTYs and sessions to Lua as opaque references managed by Zig, similar in spirit to how an editor runtime exposes host-owned objects to its extension language.
- Make hot-loading and replacing Lua code a first-class concern so daemon-owned PTYs and session state survive client disconnects and script reloads.
- Use libxev as the foundation for all non-blocking I/O and timer integration, but keep PTY/session semantics in Envoy's own Zig layer.

## Lua Execution Model

- Do not call `luaL_openlibs` and expose the whole standard library by default.
- Plan a whitelist-based Lua environment for v1: keep pure computation/runtime pieces such as `base`, `string`, `table`, `math`, `utf8`, and `coroutine`, and treat `package`, `os`, `io`, `debug`, `loadfile`, `dofile`, and native-module loading as restricted or replaced surfaces.
- Make Envoy-provided host APIs the only supported path for I/O. Those APIs should be asynchronous and coroutine-friendly.
- Have each async host call suspend the current Lua coroutine and resume it when the corresponding libxev completion fires.
- Keep blocking work out of Lua entirely. If something cannot be expressed as a non-blocking host API, it should stay in Zig until a safe async boundary exists.

## Core Subsystems

### 1. Transport And Envelope Layer

- Implement a length-prefixed MessagePack stream with explicit envelope typing, binary payload support, and protocol version negotiation.
- Support multiple logical message kinds from the start, such as control, data, event, error, and close, without assuming they are RPCs.
- Keep ordering, backpressure, and flow-control rules explicit so PTY output and control traffic can share the same connection safely.

### 2. Daemon Lifecycle And Socket Ownership

- Bind the daemon under `$XDG_RUNTIME_DIR` when available, with a user-private fallback path under state/cache storage.
- Provide a small control surface for ensuring the daemon is running, shutting it down, listing sessions, loading code, and attaching to an existing or new PTY session.
- Keep the security model local and conservative in v1: user-private socket, per-user daemon, no network listener.

### 3. Lua Runtime And Module Loading

- Keep [src/lua.zig](src/lua.zig) focused on thin Zig wrappers around the Lua C API, such as converting integer return codes into Zig errors and exposing small typed helpers.
- Build the actual embedded runtime in [src/lua_runtime.zig](src/lua_runtime.zig), using [src/lua.zig](src/lua.zig) as its low-level substrate.
- Replace the current one-shot demo in [src/main.zig](src/main.zig) with a real embedded runtime that can load named chunks or modules supplied by the client.
- Define a stable loader story so Emacs can push Lua code, update it, and replace it without restarting the daemon.
- Keep daemon-owned state and Lua-owned state clearly separated so reloading scripts does not orphan PTYs or corrupt scheduler state.

### 4. Coroutine-Aware Async Host API

- Build a Zig-to-Lua bridge that lets Lua register handlers for inbound envelopes or higher-level protocol conventions defined by the client.
- Expose only non-blocking primitives through that bridge.
- Resume suspended coroutines from libxev completions, timer events, socket readability or writability, and PTY activity.
- Keep the scheduler model simple in v1: one daemon event loop, one Lua state unless real constraints prove otherwise.

### 5. PTY And Session Core

- Build a POSIX PTY manager around `openpty` or equivalent primitives, with correct child process creation, session leadership, resize handling, signal forwarding, and child reaping.
- Persist per-session metadata: id, command, cwd, env, start time, tty name, resize history, attach state, exit state, and a bounded raw-byte log for replay on reattach.
- Start with the hybrid model you selected: raw PTY output plus session metadata now, while keeping the protocol and storage open to future terminal-state checkpoints.
- Expose PTY/session handles to Lua as opaque objects with minimal manipulation APIs where needed.

### 6. Minimal Emacs Bootstrap

- Implement only the small Emacs-side core needed to deploy the server binary, start or connect to the daemon, transport MessagePack frames, push Lua code, and open PTY attachments.
- Keep all higher-level Emacs features out of the core plan. TRAMP handlers, process abstractions, VC helpers, and other user-facing workflows can be built later on top of this substrate.

## Implementation Phases

### 1. Document The Core Contract

- Add a short architecture document such as [docs/architecture.md](docs/architecture.md) that records daemon lifecycle, socket location, envelope format, Lua scheduling rules, and session invariants.

### 2. Reshape The Zig Project

- Split [src/main.zig](src/main.zig) into a CLI entrypoint and internal modules such as [src/cli.zig](src/cli.zig), [src/daemon.zig](src/daemon.zig), [src/transport.zig](src/transport.zig), [src/lua_runtime.zig](src/lua_runtime.zig), [src/host_api.zig](src/host_api.zig), and [src/session.zig](src/session.zig), while keeping [src/lua.zig](src/lua.zig) as the low-level Lua C API wrapper layer rather than folding runtime logic into it.

### 3. Package `libxev` The Same Way As Lua

- Extend [flake.nix](flake.nix) to fetch a pinned `libxev` source tree, symlink it in the shell hook, and make that path available locally.
- Extend [build.zig.zon](build.zig.zon) with a local-path dependency for `libxev`, mirroring the existing `lua` pattern.
- Update [build.zig](build.zig) to wire Lua and `libxev`, and define explicit release outputs for `x86_64-linux-musl`, `aarch64-linux-musl`, and `aarch64-darwin`.

### 4. Build The Stream Layer First

- Implement the framed MessagePack transport and typed envelopes before deciding on any higher-level protocol conventions.
- Add a small handshake for version and capability negotiation.
- Prove that control traffic and binary data can coexist on the same stream.

### 5. Stand Up The On-Demand Daemon

- Implement the per-user Unix-socket daemon and the thin client commands needed to ensure it is running and to connect to it.
- Add only the minimal control messages needed for lifecycle, code loading, and session attachment.

### 6. Build The Lua Runtime Properly

- Replace blanket stdlib exposure with an explicit whitelist.
- Add code loading, module naming, handler registration, coroutine suspension or resume, and safe error propagation.
- Keep the initial host API narrow and intentionally async-first.

### 7. Add PTY Ownership And Reattach

- Implement PTY-backed session creation, attach by stable session id, detach, reconnect, resize, and replay from bounded raw output history.
- Expose PTY/session handles to Lua only after the Zig lifetime rules are clear.

### 8. Add The Minimal Emacs Core

- Implement binary deployment, daemon startup, socket connection, framed communication, Lua code loading, and session attachment from Emacs.
- Stop there for the first milestone.

## Testing And Release Requirements

- Add codec tests for partial reads, oversized frames, invalid MessagePack, and mixed control/data traffic.
- Add Lua runtime tests for restricted-stdlib policy, coroutine suspension or resume, handler registration, hot reload, and error propagation.
- Add PTY integration tests that exercise create, attach, resize, disconnect, reconnect, replay, and child exit on Linux and macOS.
- Add stress tests for high-volume PTY output and slow clients so backpressure behavior is known early.
- Add flake outputs and CI coverage for the three intended release targets, with static musl binaries for Linux and the mostly-static Darwin build you described.

## Key Risks To Design Around

- Because Lua should run within the daemon's evented runtime, blocking stdlib features and synchronous host APIs are architectural hazards and should be omitted rather than exposed.
- Hot-reloading Lua while preserving daemon-owned PTYs and sessions requires explicit lifetime boundaries between Zig objects and Lua objects.
- PTY/session semantics differ subtly across Linux and Darwin, especially around child reaping and terminal lifecycle.
- A long-lived daemon with PTY ownership needs a conservative local-only security posture by default.
- A generic stream protocol is more flexible, but it requires discipline around flow control and envelope design so later Lua-layer conventions do not paint the core into a corner.

## Recommended Delivery Order

1. Architecture doc and module refactor.
2. `libxev` packaging and target-aware build wiring.
3. Generic framed MessagePack stream and daemon handshake.
4. On-demand Unix-socket daemon and control or load-code client path.
5. Restricted Lua runtime plus coroutine-aware async host API.
6. PTY/session core with detach, reattach, and replay.
7. Minimal Emacs bootstrap for deploy, start, connect, load-code, and attach.

