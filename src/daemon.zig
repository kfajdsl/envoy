const std = @import("std");
const host_api = @import("host_api.zig");
const lua_runtime = @import("lua_runtime.zig");
const protocol = @import("protocol.zig");
const process = @import("process.zig");
const transport = @import("transport.zig");
const xev = @import("xev");

pub const Options = struct {
    socket_path: []const u8,
    replay_capacity: usize = 64 * 1024,
    max_frame_len: usize = transport.default_max_frame_len,
};

pub fn defaultSocketPath(allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(allocator, "/tmp/envoy-{d}/daemon.sock", .{std.posix.getuid()});
}

pub const Daemon = struct {
    allocator: std.mem.Allocator,
    options: Options,
    socket_path: []u8,
    loop: xev.Loop,
    listener_fd: std.posix.fd_t,
    listener_stream: xev.Stream,
    listener_completion: xev.Completion = undefined,
    processes: process.Manager,
    host: host_api.Context,
    lua_runtime: lua_runtime.Runtime,
    client: ?*ClientConnection = null,
    next_client_id: u64 = 1,

    pub fn create(allocator: std.mem.Allocator, options: Options) !*Daemon {
        const daemon = try allocator.create(Daemon);
        errdefer allocator.destroy(daemon);

        const socket_path = try allocator.dupe(u8, options.socket_path);
        errdefer allocator.free(socket_path);

        var loop = try xev.Loop.init(.{});
        errdefer loop.deinit();

        const listener_fd = try createListener(socket_path);
        errdefer {
            std.posix.close(listener_fd);
            std.fs.deleteFileAbsolute(socket_path) catch {};
        }

        daemon.* = .{
            .allocator = allocator,
            .options = options,
            .socket_path = socket_path,
            .loop = loop,
            .listener_fd = listener_fd,
            .listener_stream = xev.Stream.initFd(listener_fd),
            .processes = undefined,
            .host = undefined,
            .lua_runtime = undefined,
        };

        daemon.processes = process.Manager.init(
            allocator,
            &daemon.loop,
            .{
                .context = daemon,
                .sendControl = onProcessControl,
                .sendStream = onProcessStream,
            },
            options.replay_capacity,
        );
        errdefer daemon.processes.deinit();

        daemon.host = .{
            .allocator = allocator,
            .loop = &daemon.loop,
            .processes = &daemon.processes,
            .sink = daemon.processes.sink,
        };

        daemon.lua_runtime = try lua_runtime.Runtime.init(allocator, &daemon.host);
        try daemon.lua_runtime.bindHostApi();
        errdefer daemon.lua_runtime.deinit();

        return daemon;
    }

    pub fn destroy(self: *Daemon) void {
        if (self.client) |client| {
            client.forceDestroy();
        }

        self.lua_runtime.deinit();
        self.processes.deinit();
        self.listener_stream.deinit();
        std.posix.close(self.listener_fd);
        self.loop.deinit();
        std.fs.deleteFileAbsolute(self.socket_path) catch {};
        self.allocator.free(self.socket_path);
        self.allocator.destroy(self);
    }

    pub fn run(self: *Daemon) !void {
        self.listener_stream.poll(&self.loop, &self.listener_completion, .read, Daemon, self, onListenerReady);
        try self.loop.run(.until_done);
    }

    fn acceptClient(self: *Daemon, fd: std.posix.fd_t) std.mem.Allocator.Error!void {
        const client = try self.allocator.create(ClientConnection);
        errdefer self.allocator.destroy(client);

        client.* = .{
            .allocator = self.allocator,
            .daemon = self,
            .id = self.next_client_id,
            .fd = fd,
            .stream = xev.Stream.initFd(fd),
            .decoder = transport.Decoder.init(self.allocator, self.options.max_frame_len),
        };
        self.next_client_id += 1;
        self.client = client;

        client.stream.read(
            &self.loop,
            &client.read_completion,
            .{ .slice = &client.read_buffer },
            ClientConnection,
            client,
            onClientRead,
        );
    }

    fn onProcessControl(context: *anyopaque, message: protocol.ControlMessage) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        const client = self.client orelse return;
        if (!client.handshake_complete or client.close_requested) {
            return;
        }

        client.sendControl(message, .none);
    }

    fn onProcessStream(context: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        const client = self.client orelse return;
        if (!client.handshake_complete or client.close_requested) {
            return;
        }

        client.sendFrame(stream_id, payload, .none);
    }

    fn onListenerReady(
        daemon_opt: ?*Daemon,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        result: xev.PollError!xev.PollEvent,
    ) xev.CallbackAction {
        const self = daemon_opt.?;
        _ = result catch |err| {
            std.log.err("listener poll failed: {s}", .{@errorName(err)});
            return .disarm;
        };

        while (true) {
            const accepted_fd = std.posix.accept(
                self.listener_fd,
                null,
                null,
                std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK,
            ) catch |err| switch (err) {
                error.WouldBlock => break,
                else => {
                    std.log.warn("accept failed: {s}", .{@errorName(err)});
                    break;
                },
            };

            if (self.client != null) {
                std.posix.close(accepted_fd);
                continue;
            }

            self.acceptClient(accepted_fd) catch |err| {
                std.log.err("failed to initialize client: {s}", .{@errorName(err)});
                std.posix.close(accepted_fd);
            };
        }

        return .rearm;
    }

    fn onClientRead(
        client_opt: ?*ClientConnection,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        buffer: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const client = client_opt.?;
        const bytes_read = result catch |err| {
            std.log.info("client {} disconnected after read error: {s}", .{ client.id, @errorName(err) });
            client.requestClose(false);
            return .disarm;
        };

        if (bytes_read == 0) {
            client.requestClose(false);
            return .disarm;
        }

        const chunk = switch (buffer) {
            .slice => |slice| slice[0..bytes_read],
            .array => |array| array[0..bytes_read],
        };

        client.decoder.feed(chunk) catch |err| {
            client.sendControl(.{ .failure = .{
                .request_id = null,
                .message = @errorName(err),
            } }, .close_connection);
            return .disarm;
        };

        while (true) {
            var frame = client.decoder.next() catch |err| {
                client.sendControl(.{ .failure = .{
                    .request_id = null,
                    .message = @errorName(err),
                } }, .close_connection);
                return .disarm;
            };

            if (frame == null) break;
            defer frame.?.deinit(client.allocator);

            client.handleFrame(frame.?.stream_id, frame.?.payload);
            if (client.close_requested) {
                return .disarm;
            }
        }

        return .rearm;
    }
};

const WriteAction = enum {
    none,
    close_connection,
    stop_daemon,
};

const PendingWrite = struct {
    connection: *ClientConnection,
    request: xev.WriteRequest = undefined,
    bytes: []u8,
    action: WriteAction = .none,
};

const ClientConnection = struct {
    allocator: std.mem.Allocator,
    daemon: *Daemon,
    id: u64,
    fd: std.posix.fd_t,
    stream: xev.Stream,
    decoder: transport.Decoder,
    write_queue: xev.WriteQueue = .{},
    read_completion: xev.Completion = undefined,
    finalize_completion: xev.Completion = .{},
    finalize_timer_initialized: bool = false,
    finalize_timer: xev.Timer = undefined,
    read_buffer: [8192]u8 = undefined,
    handshake_complete: bool = false,
    close_requested: bool = false,
    finalize_scheduled: bool = false,
    stop_daemon_after_close: bool = false,
    pending_writes: usize = 0,

    fn handleFrame(self: *ClientConnection, stream_id: transport.StreamId, payload: []const u8) void {
        if (stream_id == transport.control_stream_id) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();

            const message = protocol.decode(arena.allocator(), payload) catch |err| {
                self.sendControl(.{ .failure = .{
                    .request_id = null,
                    .message = @errorName(err),
                } }, .close_connection);
                return;
            };
            self.handleControlMessage(message, arena.allocator());
            return;
        }

        if (!self.handshake_complete) {
            self.sendControl(.{ .failure = .{
                .request_id = null,
                .message = "hello must be sent first",
            } }, .close_connection);
            return;
        }

        self.daemon.processes.handleInboundStreamData(stream_id, payload) catch |err| {
            self.sendControl(.{ .failure = .{
                .request_id = null,
                .message = @errorName(err),
            } }, .none);
        };
    }

    fn handleControlMessage(self: *ClientConnection, message: protocol.ControlMessage, arena_allocator: std.mem.Allocator) void {
        _ = arena_allocator;

        if (!self.handshake_complete and std.meta.activeTag(message) != .hello) {
            self.sendControl(.{ .failure = .{
                .request_id = null,
                .message = "hello must be sent first",
            } }, .close_connection);
            return;
        }

        switch (message) {
            .hello => |payload| {
                if (self.handshake_complete) {
                    self.sendControl(.{ .failure = .{
                        .request_id = null,
                        .message = "hello already completed",
                    } }, .none);
                    return;
                }

                _ = payload;
                self.handshake_complete = true;
                self.sendControl(.{ .hello_ok = .{
                    .server_name = protocol.server_name,
                    .protocol_version = protocol.protocol_version,
                } }, .none);
            },
            .ping => |payload| self.sendControl(.{ .pong = .{ .request_id = payload.request_id } }, .none),
            .shutdown => |payload| self.sendControl(.{ .ok = .{
                .request_id = payload.request_id,
                .message = "shutting down",
            } }, .stop_daemon),
            .load_chunk => |payload| {
                self.daemon.lua_runtime.loadChunk(payload.name, payload.source) catch {
                    const message_text = self.daemon.lua_runtime.lastErrorMessage();
                    self.sendControl(.{ .failure = .{
                        .request_id = payload.request_id,
                        .message = message_text,
                    } }, .none);
                    self.daemon.lua_runtime.clearStack();
                    return;
                };
                self.sendControl(.{ .ok = .{
                    .request_id = payload.request_id,
                    .message = "chunk loaded",
                } }, .none);
            },
            .lua_call => |payload| {
                self.daemon.lua_runtime.invokeFunction(self.id, payload.request_id, payload.function_name, payload.args) catch |err| {
                    self.sendControl(.{ .failure = .{
                        .request_id = payload.request_id,
                        .message = @errorName(err),
                    } }, .none);
                };
            },
            .list_processes => |payload| {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();

                const summaries = self.daemon.host.collectSummaries(arena.allocator()) catch |err| {
                    self.sendControl(.{ .failure = .{
                        .request_id = payload.request_id,
                        .message = @errorName(err),
                    } }, .none);
                    return;
                };
                self.sendControl(.{ .processes = .{
                    .request_id = payload.request_id,
                    .processes = summaries,
                } }, .none);
            },
            .create_process => |payload| {
                const process_id = self.daemon.processes.createProcess(.{
                    .argv = payload.argv,
                    .cwd = payload.cwd,
                    .io_mode = if (payload.pty) .pty else .pipe,
                }) catch |err| {
                    self.sendControl(.{ .failure = .{
                        .request_id = payload.request_id,
                        .message = @errorName(err),
                    } }, .none);
                    return;
                };
                self.sendControl(.{ .process_created = .{
                    .request_id = payload.request_id,
                    .process_id = process_id,
                } }, .none);
            },
            .resize_process => |payload| {
                self.daemon.processes.resizeProcess(payload.process_id, payload.rows, payload.cols) catch |err| {
                    self.sendControl(.{ .failure = .{
                        .request_id = payload.request_id,
                        .message = @errorName(err),
                    } }, .none);
                    return;
                };
                self.sendControl(.{ .ok = .{
                    .request_id = payload.request_id,
                    .message = "process resized",
                } }, .none);
            },
            .open_stream => |payload| {
                self.daemon.processes.attachStream(payload.process_id, payload.stream_id) catch |err| {
                    self.sendControl(.{ .failure = .{
                        .request_id = payload.request_id,
                        .message = @errorName(err),
                    } }, .none);
                    return;
                };
                self.sendControl(.{ .stream_opened = .{
                    .request_id = payload.request_id,
                    .stream_id = payload.stream_id,
                    .kind = payload.kind,
                    .process_id = payload.process_id,
                } }, .none);
                self.daemon.processes.replayStream(payload.process_id, payload.stream_id, payload.replay_bytes) catch {};
            },
            .close_stream => |payload| {
                self.daemon.processes.closeStreamBinding(payload.stream_id);
                self.sendControl(.{ .ok = .{
                    .request_id = payload.request_id,
                    .message = "stream closed",
                } }, .none);
            },
            .hello_ok,
            .pong,
            .ok,
            .failure,
            .lua_result,
            .processes,
            .process_created,
            .stream_opened,
            .stream_closed,
            .process_exited,
            => self.sendControl(.{ .failure = .{
                .request_id = null,
                .message = "unexpected control message for daemon",
            } }, .none),
        }
    }

    fn sendControl(self: *ClientConnection, message: protocol.ControlMessage, action: WriteAction) void {
        if (self.close_requested) {
            return;
        }

        const payload = protocol.encode(self.allocator, message) catch |err| {
            std.log.err("failed to encode control message: {s}", .{@errorName(err)});
            self.requestClose(false);
            return;
        };
        defer self.allocator.free(payload);

        self.sendFrame(transport.control_stream_id, payload, action);
    }

    fn sendFrame(self: *ClientConnection, stream_id: transport.StreamId, payload: []const u8, action: WriteAction) void {
        if (self.close_requested) {
            return;
        }

        const frame_bytes = transport.encodeFrame(self.allocator, .{
            .stream_id = stream_id,
            .payload = payload,
        }) catch |err| {
            std.log.err("failed to encode outbound frame: {s}", .{@errorName(err)});
            self.requestClose(false);
            return;
        };

        const pending = self.allocator.create(PendingWrite) catch |err| {
            self.allocator.free(frame_bytes);
            std.log.err("failed to allocate write request: {s}", .{@errorName(err)});
            self.requestClose(false);
            return;
        };

        pending.* = .{
            .connection = self,
            .bytes = frame_bytes,
            .action = action,
        };

        self.pending_writes += 1;
        self.stream.queueWrite(
            &self.daemon.loop,
            &self.write_queue,
            &pending.request,
            .{ .slice = pending.bytes },
            PendingWrite,
            pending,
            onWriteComplete,
        );
    }

    fn requestClose(self: *ClientConnection, stop_daemon_after_close: bool) void {
        if (stop_daemon_after_close) {
            self.stop_daemon_after_close = true;
        }
        if (self.close_requested) {
            return;
        }

        self.close_requested = true;
        self.daemon.processes.detachAllStreams();
        self.daemon.lua_runtime.cancelConnectionTasks(self.id);
        if (self.pending_writes == 0) {
            self.scheduleFinalize();
        }
    }

    fn forceDestroy(self: *ClientConnection) void {
        self.close_requested = true;
        self.finalizeClose();
    }

    fn scheduleFinalize(self: *ClientConnection) void {
        if (self.finalize_scheduled) {
            return;
        }

        if (!self.finalize_timer_initialized) {
            self.finalize_timer = xev.Timer.init() catch unreachable;
            self.finalize_timer_initialized = true;
        }
        self.finalize_scheduled = true;
        self.finalize_timer.run(&self.daemon.loop, &self.finalize_completion, 0, ClientConnection, self, onFinalizeClose);
    }

    fn finalizeClose(self: *ClientConnection) void {
        self.decoder.deinit();
        if (self.finalize_timer_initialized) {
            self.finalize_timer.deinit();
            self.finalize_timer_initialized = false;
        }
        self.stream.deinit();
        std.posix.close(self.fd);
        if (self.daemon.client == self) {
            self.daemon.client = null;
        }
        if (self.stop_daemon_after_close) {
            self.daemon.loop.stop();
        }
        self.allocator.destroy(self);
    }

    fn onWriteComplete(
        pending_opt: ?*PendingWrite,
        _: *xev.Loop,
        c: *xev.Completion,
        stream: xev.Stream,
        buffer: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const pending = pending_opt.?;
        const connection = pending.connection;
        const allocator = connection.allocator;
        const pending_bytes = pending.bytes;
        _ = c;
        _ = stream;
        _ = buffer;
        defer {
            allocator.free(pending_bytes);
            allocator.destroy(pending);
        }

        _ = result catch |err| {
            std.log.info("client {} write failed: {s}", .{ connection.id, @errorName(err) });
            connection.pending_writes -= 1;
            connection.requestClose(false);
            return .disarm;
        };

        connection.pending_writes -= 1;
        switch (pending.action) {
            .none => {
                if (connection.close_requested and connection.pending_writes == 0) {
                    connection.scheduleFinalize();
                }
            },
            .close_connection => {
                connection.requestClose(false);
                return .disarm;
            },
            .stop_daemon => {
                connection.requestClose(true);
                return .disarm;
            },
        }
        return .disarm;
    }

    fn onFinalizeClose(
        connection_opt: ?*ClientConnection,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const connection = connection_opt.?;
        _ = result catch {};
        connection.finalize_scheduled = false;
        connection.finalizeClose();
        return .disarm;
    }
};

fn createListener(socket_path: []const u8) !std.posix.fd_t {
    const parent_dir = std.fs.path.dirname(socket_path) orelse return error.InvalidPath;
    std.fs.makeDirAbsolute(parent_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    std.fs.deleteFileAbsolute(socket_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    const address = try std.net.Address.initUnix(socket_path);
    const fd = try std.posix.socket(
        address.any.family,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK,
        0,
    );
    errdefer std.posix.close(fd);

    try std.posix.bind(fd, &address.any, address.getOsSockLen());
    try std.posix.listen(fd, 1);
    return fd;
}
