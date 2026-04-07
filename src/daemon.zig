const std = @import("std");
const lua_runtime = @import("lua_runtime.zig");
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
    thread_pool: xev.ThreadPool,
    loop: xev.Loop,
    listener_fd: std.posix.fd_t,
    listener_stream: xev.Stream,
    listener_completion: xev.Completion = undefined,
    processes: process.Manager,
    lua: lua_runtime.Runtime,
    client: ?*ClientConnection = null,
    next_client_id: u64 = 1,

    pub fn create(allocator: std.mem.Allocator, options: Options) !*Daemon {
        const daemon = try allocator.create(Daemon);
        errdefer allocator.destroy(daemon);

        const socket_path = try allocator.dupe(u8, options.socket_path);
        errdefer allocator.free(socket_path);

        var thread_pool = xev.ThreadPool.init(.{});
        errdefer {
            thread_pool.shutdown();
            thread_pool.deinit();
        }

        var loop = try xev.Loop.init(.{ .thread_pool = &thread_pool });
        errdefer loop.deinit();

        const listener_fd = try createListener(socket_path);
        errdefer {
            std.posix.close(listener_fd);
            deleteSocketFile(socket_path) catch {};
        }

        daemon.* = .{
            .allocator = allocator,
            .options = options,
            .socket_path = socket_path,
            .thread_pool = thread_pool,
            .loop = loop,
            .listener_fd = listener_fd,
            .listener_stream = xev.Stream.initFd(listener_fd),
            .processes = undefined,
            .lua = undefined,
        };

        daemon.processes = process.Manager.init(
            allocator,
            &daemon.loop,
            .{
                .context = daemon,
                .onProcessExit = onProcessExit,
                .onStreamClose = onStreamClose,
                .sendStream = onProcessStream,
            },
            options.replay_capacity,
        );
        errdefer daemon.processes.deinit();

        daemon.lua = try lua_runtime.Runtime.init(
            &daemon.allocator,
            &daemon.loop,
            &daemon.processes,
            .{
                .context = daemon,
                .sendFrame = onLuaSendFrame,
                .requestShutdown = onLuaShutdown,
            },
        );
        errdefer daemon.lua.deinit();
        try daemon.lua.bind();

        return daemon;
    }

    pub fn destroy(self: *Daemon) void {
        if (self.client) |client| {
            client.forceDestroy();
        }

        self.lua.deinit();
        self.processes.deinit();
        self.listener_stream.deinit();
        std.posix.close(self.listener_fd);
        self.loop.deinit();
        self.thread_pool.shutdown();
        self.thread_pool.deinit();
        deleteSocketFile(self.socket_path) catch {};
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

        self.lua.dispatchConnect();

        client.stream.read(
            &self.loop,
            &client.read_completion,
            .{ .slice = &client.read_buffer },
            ClientConnection,
            client,
            onClientRead,
        );
    }

    fn onProcessExit(context: *anyopaque, process_id: u64, exit_status: u32) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        self.lua.dispatchProcessExit(process_id, exit_status);
    }

    fn onStreamClose(context: *anyopaque, stream_id: transport.StreamId, reason: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        self.lua.dispatchStreamClose(stream_id, reason);
    }

    fn onProcessStream(context: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        const client = self.client orelse return;
        if (client.close_requested) return;
        client.sendFrame(stream_id, payload, .none);
    }

    fn onLuaSendFrame(context: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        const client = self.client orelse return;
        if (client.close_requested) return;
        client.sendFrame(stream_id, payload, .none);
    }

    fn onLuaShutdown(context: *anyopaque) void {
        const self: *Daemon = @ptrCast(@alignCast(context));
        if (self.client) |client| {
            client.requestClose(true);
        } else {
            self.loop.stop();
        }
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

        client.decoder.feed(chunk) catch {
            client.requestClose(false);
            return .disarm;
        };

        while (true) {
            var frame = client.decoder.next() catch {
                client.requestClose(false);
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
    close_requested: bool = false,
    finalize_scheduled: bool = false,
    stop_daemon_after_close: bool = false,
    pending_writes: usize = 0,

    fn handleFrame(self: *ClientConnection, stream_id: transport.StreamId, payload: []const u8) void {
        if (stream_id == transport.control_stream_id) {
            self.daemon.lua.dispatchControl(payload);
            return;
        }

        self.daemon.processes.handleInboundStreamData(stream_id, payload) catch |err| {
            if (err == error.UnknownStream) {
                self.daemon.lua.dispatchStreamData(stream_id, payload);
                return;
            }
            std.log.warn("inbound stream {d} data error: {s}", .{ stream_id, @errorName(err) });
        };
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
        self.daemon.lua.dispatchDisconnect();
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
        _: *xev.Completion,
        _: xev.Stream,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const pending = pending_opt.?;
        const connection = pending.connection;
        const allocator = connection.allocator;
        const pending_bytes = pending.bytes;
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
    makeSocketParentDir(parent_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    deleteSocketFile(socket_path) catch |err| switch (err) {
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

fn makeSocketParentDir(parent_dir: []const u8) !void {
    if (std.fs.path.isAbsolute(parent_dir)) {
        try std.fs.makeDirAbsolute(parent_dir);
    } else {
        try std.fs.cwd().makePath(parent_dir);
    }
}

fn deleteSocketFile(socket_path: []const u8) !void {
    if (std.fs.path.isAbsolute(socket_path)) {
        try std.fs.deleteFileAbsolute(socket_path);
    } else {
        try std.fs.cwd().deleteFile(socket_path);
    }
}
