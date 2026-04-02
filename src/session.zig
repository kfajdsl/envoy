const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");
const xev = @import("xev");

const c = @cImport({
    @cInclude("signal.h");
    @cInclude("sys/ioctl.h");
    @cInclude("unistd.h");
});

pub const Sink = struct {
    context: *anyopaque,
    sendControl: *const fn (context: *anyopaque, message: protocol.ControlMessage) void,
    sendStream: *const fn (context: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void,
};

pub const CreateOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
};

pub const SessionError = error{
    InvalidCommand,
    UnsupportedPlatform,
    OpenPtyFailed,
    ForkFailed,
    UnknownSession,
    UnknownStream,
    SessionExited,
    StreamAlreadyBound,
    StreamAlreadyAttached,
    ResizeFailed,
};

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16,
    ws_ypixel: u16,
};

extern "c" fn openpty(
    parent: *std.posix.fd_t,
    child: *std.posix.fd_t,
    name: ?[*]u8,
    termios: ?*const anyopaque,
    winsize: ?*const Winsize,
) c_int;

extern "c" fn ttyname_r(fd: c_int, buf: [*]u8, buflen: usize) c_int;

pub const Manager = struct {
    allocator: std.mem.Allocator,
    loop: *xev.Loop,
    sink: Sink,
    replay_capacity: usize,
    next_session_id: u64 = 1,
    sessions: std.AutoHashMap(u64, *Session),
    stream_bindings: std.AutoHashMap(transport.StreamId, *Session),

    pub fn init(
        allocator: std.mem.Allocator,
        loop: *xev.Loop,
        sink: Sink,
        replay_capacity: usize,
    ) Manager {
        return .{
            .allocator = allocator,
            .loop = loop,
            .sink = sink,
            .replay_capacity = replay_capacity,
            .sessions = std.AutoHashMap(u64, *Session).init(allocator),
            .stream_bindings = std.AutoHashMap(transport.StreamId, *Session).init(allocator),
        };
    }

    pub fn deinit(self: *Manager) void {
        var iterator = self.sessions.iterator();
        while (iterator.next()) |entry| {
            const session = entry.value_ptr.*;
            session.deinit();
            self.allocator.destroy(session);
        }

        self.stream_bindings.deinit();
        self.sessions.deinit();
    }

    pub fn createSession(self: *Manager, options: CreateOptions) !u64 {
        if (options.argv.len == 0) {
            return error.InvalidCommand;
        }
        switch (builtin.os.tag) {
            .linux, .macos => {},
            else => return error.UnsupportedPlatform,
        }

        const session_id = self.next_session_id;
        self.next_session_id += 1;

        const session = try Session.create(self, session_id, options);
        try self.sessions.put(session_id, session);
        session.armRead();
        session.armWait();
        return session_id;
    }

    pub fn resizeSession(self: *Manager, session_id: u64, rows: u16, cols: u16) SessionError!void {
        const session = self.sessions.get(session_id) orelse return error.UnknownSession;
        try session.resize(rows, cols);
    }

    pub fn attachStream(
        self: *Manager,
        session_id: u64,
        stream_id: transport.StreamId,
        replay_bytes: usize,
    ) (SessionError || std.mem.Allocator.Error)!void {
        if (stream_id == transport.control_stream_id) {
            return error.StreamAlreadyBound;
        }

        if (self.stream_bindings.get(stream_id)) |_| {
            return error.StreamAlreadyBound;
        }

        const session = self.sessions.get(session_id) orelse return error.UnknownSession;
        if (session.attached_stream_id) |existing| {
            if (existing != stream_id) {
                return error.StreamAlreadyAttached;
            }
            return;
        }

        try self.stream_bindings.put(stream_id, session);
        session.attached_stream_id = stream_id;

        if (replay_bytes > 0) {
            const replay = try session.replay.copyTail(self.allocator, replay_bytes);
            defer self.allocator.free(replay);

            if (replay.len > 0) {
                self.sink.sendStream(self.sink.context, stream_id, replay);
            }
        }
    }

    pub fn closeStreamBinding(self: *Manager, stream_id: transport.StreamId) void {
        self.detachStream(stream_id, null);
    }

    pub fn detachAllStreams(self: *Manager) void {
        var iterator = self.stream_bindings.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.*.attached_stream_id = null;
        }
        self.stream_bindings.clearRetainingCapacity();
    }

    pub fn handleInboundStreamData(
        self: *Manager,
        stream_id: transport.StreamId,
        payload: []const u8,
    ) (SessionError || std.mem.Allocator.Error)!void {
        const session = self.stream_bindings.get(stream_id) orelse return error.UnknownStream;
        if (session.exit_status != null) {
            return error.SessionExited;
        }
        try session.queueInput(payload);
    }

    pub fn collectSummaries(self: *Manager, allocator: std.mem.Allocator) std.mem.Allocator.Error![]protocol.SessionSummary {
        const summaries = try allocator.alloc(protocol.SessionSummary, self.sessions.count());
        var index: usize = 0;
        var iterator = self.sessions.iterator();
        while (iterator.next()) |entry| : (index += 1) {
            const session = entry.value_ptr.*;
            const command = try allocator.alloc([]const u8, session.argv.len);
            for (command, session.argv) |*out, arg| {
                out.* = arg;
            }

            summaries[index] = .{
                .id = session.id,
                .attached_stream = session.attached_stream_id,
                .running = session.exit_status == null,
                .exit_status = session.exit_status,
                .tty_name = session.tty_name,
                .cwd = session.cwd,
                .command = command,
            };
        }
        return summaries;
    }

    fn detachStream(self: *Manager, stream_id: transport.StreamId, reason: ?[]const u8) void {
        const session = self.stream_bindings.get(stream_id) orelse return;
        _ = self.stream_bindings.remove(stream_id);
        session.attached_stream_id = null;
        if (reason) |message| {
            self.sink.sendControl(self.sink.context, .{ .stream_closed = .{
                .stream_id = stream_id,
                .reason = message,
            } });
        }
    }
};

const Session = struct {
    allocator: std.mem.Allocator,
    manager: *Manager,
    id: u64,
    argv: [][]u8,
    cwd: ?[]u8,
    tty_name: []u8,
    started_at_ns: i128,
    resize_history: std.ArrayList(Winsize),
    attached_stream_id: ?transport.StreamId = null,
    exit_status: ?u32 = null,
    master_fd: std.posix.fd_t,
    child_pid: std.posix.pid_t,
    pty_stream: xev.Stream,
    process: xev.Process,
    replay: ReplayBuffer,
    write_queue: xev.WriteQueue = .{},
    read_completion: xev.Completion = undefined,
    process_completion: xev.Completion = undefined,
    read_buffer: [4096]u8 = undefined,

    fn create(
        manager: *Manager,
        session_id: u64,
        options: CreateOptions,
    ) !*Session {
        const session = try manager.allocator.create(Session);
        errdefer manager.allocator.destroy(session);

        const argv = try dupeStringSlice(manager.allocator, options.argv);
        errdefer freeStringSlice(manager.allocator, argv);

        const cwd = if (options.cwd) |value| try manager.allocator.dupe(u8, value) else null;
        errdefer if (cwd) |value| manager.allocator.free(value);

        const spawned = try spawnPty(manager.allocator, argv, cwd);
        errdefer {
            std.posix.close(spawned.master_fd);
            manager.allocator.free(spawned.tty_name);
        }

        var resize_history: std.ArrayList(Winsize) = .empty;
        errdefer resize_history.deinit(manager.allocator);
        try resize_history.append(manager.allocator, spawned.initial_size);

        var process = try xev.Process.init(spawned.pid);
        errdefer process.deinit();

        session.* = .{
            .allocator = manager.allocator,
            .manager = manager,
            .id = session_id,
            .argv = argv,
            .cwd = cwd,
            .tty_name = spawned.tty_name,
            .started_at_ns = std.time.nanoTimestamp(),
            .resize_history = resize_history,
            .master_fd = spawned.master_fd,
            .child_pid = spawned.pid,
            .pty_stream = xev.Stream.initFd(spawned.master_fd),
            .process = process,
            .replay = ReplayBuffer.init(manager.allocator, manager.replay_capacity),
        };
        return session;
    }

    fn deinit(self: *Session) void {
        if (self.attached_stream_id) |stream_id| {
            self.manager.detachStream(stream_id, null);
        }

        if (self.exit_status == null) {
            _ = c.kill(self.child_pid, c.SIGTERM);
        }

        self.process.deinit();
        std.posix.close(self.master_fd);
        self.pty_stream.deinit();
        self.replay.deinit();
        self.resize_history.deinit(self.allocator);
        self.allocator.free(self.tty_name);
        if (self.cwd) |cwd| self.allocator.free(cwd);
        freeStringSlice(self.allocator, self.argv);
    }

    fn armRead(self: *Session) void {
        self.pty_stream.read(
            self.manager.loop,
            &self.read_completion,
            .{ .slice = &self.read_buffer },
            Session,
            self,
            onRead,
        );
    }

    fn armWait(self: *Session) void {
        self.process.wait(
            self.manager.loop,
            &self.process_completion,
            Session,
            self,
            onWait,
        );
    }

    fn resize(self: *Session, rows: u16, cols: u16) SessionError!void {
        var size = Winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = cols * 8,
            .ws_ypixel = rows * 16,
        };

        if (c.ioctl(self.master_fd, c.TIOCSWINSZ, &size) < 0) {
            return error.ResizeFailed;
        }

        self.resize_history.append(self.allocator, size) catch |err| {
            std.log.warn("failed to record resize history for session {}: {s}", .{ self.id, @errorName(err) });
        };
    }

    fn queueInput(self: *Session, payload: []const u8) std.mem.Allocator.Error!void {
        const pending = try self.allocator.create(PendingWrite);
        errdefer self.allocator.destroy(pending);

        const bytes = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(bytes);

        pending.* = .{
            .session = self,
            .bytes = bytes,
        };

        self.pty_stream.queueWrite(
            self.manager.loop,
            &self.write_queue,
            &pending.request,
            .{ .slice = pending.bytes },
            PendingWrite,
            pending,
            onWrite,
        );
    }

    fn onRead(
        session_opt: ?*Session,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        buffer: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const session = session_opt.?;
        const bytes_read = result catch |err| {
            if (err == error.EOF) {
                return .disarm;
            }
            std.log.warn("pty read failed for session {}: {s}", .{ session.id, @errorName(err) });
            return .disarm;
        };

        if (bytes_read == 0) {
            return .disarm;
        }

        const chunk = switch (buffer) {
            .slice => |slice| slice[0..bytes_read],
            .array => |array| array[0..bytes_read],
        };

        session.replay.append(chunk) catch |err| {
            std.log.warn("failed to append replay data for session {}: {s}", .{ session.id, @errorName(err) });
        };

        if (session.attached_stream_id) |stream_id| {
            session.manager.sink.sendStream(session.manager.sink.context, stream_id, chunk);
        }

        return .rearm;
    }

    fn onWait(
        session_opt: ?*Session,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Process.WaitError!u32,
    ) xev.CallbackAction {
        const session = session_opt.?;
        const exit_status = result catch |err| {
            std.log.warn("process wait failed for session {}: {s}", .{ session.id, @errorName(err) });
            return .disarm;
        };

        session.exit_status = exit_status;
        session.manager.sink.sendControl(session.manager.sink.context, .{ .session_exited = .{
            .session_id = session.id,
            .exit_status = exit_status,
        } });

        if (session.attached_stream_id) |stream_id| {
            session.manager.detachStream(stream_id, "session exited");
        }

        return .disarm;
    }

    fn onWrite(
        pending_opt: ?*PendingWrite,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const pending = pending_opt.?;
        defer {
            pending.session.allocator.free(pending.bytes);
            pending.session.allocator.destroy(pending);
        }

        _ = result catch |err| {
            std.log.warn("pty write failed for session {}: {s}", .{ pending.session.id, @errorName(err) });
            return .disarm;
        };

        return .disarm;
    }
};

const PendingWrite = struct {
    session: *Session,
    request: xev.WriteRequest = undefined,
    bytes: []u8,
};

const ReplayBuffer = struct {
    allocator: std.mem.Allocator,
    max_bytes: usize,
    bytes: std.ArrayList(u8),

    fn init(allocator: std.mem.Allocator, max_bytes: usize) ReplayBuffer {
        return .{
            .allocator = allocator,
            .max_bytes = max_bytes,
            .bytes = .empty,
        };
    }

    fn deinit(self: *ReplayBuffer) void {
        self.bytes.deinit(self.allocator);
    }

    fn append(self: *ReplayBuffer, chunk: []const u8) std.mem.Allocator.Error!void {
        if (self.max_bytes == 0 or chunk.len == 0) {
            return;
        }

        if (chunk.len >= self.max_bytes) {
            self.bytes.clearRetainingCapacity();
            try self.bytes.appendSlice(self.allocator, chunk[chunk.len - self.max_bytes ..]);
            return;
        }

        const overflow = if (self.bytes.items.len + chunk.len > self.max_bytes)
            self.bytes.items.len + chunk.len - self.max_bytes
        else
            0;
        if (overflow > 0) {
            const remaining = self.bytes.items.len - overflow;
            std.mem.copyForwards(u8, self.bytes.items[0..remaining], self.bytes.items[overflow..]);
            self.bytes.shrinkRetainingCapacity(remaining);
        }

        try self.bytes.appendSlice(self.allocator, chunk);
    }

    fn copyTail(self: *ReplayBuffer, allocator: std.mem.Allocator, max_bytes: usize) std.mem.Allocator.Error![]u8 {
        const keep = @min(max_bytes, self.bytes.items.len);
        return allocator.dupe(u8, self.bytes.items[self.bytes.items.len - keep ..]);
    }
};

const SpawnedSession = struct {
    master_fd: std.posix.fd_t,
    pid: std.posix.pid_t,
    tty_name: []u8,
    initial_size: Winsize,
};

const ExecArgs = struct {
    storage: []const [:0]u8,
    argv: []const ?[*:0]const u8,

    fn deinit(self: ExecArgs, allocator: std.mem.Allocator) void {
        for (self.storage) |arg| allocator.free(arg);
        allocator.free(self.storage);
        allocator.free(self.argv);
    }
};

fn spawnPty(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
) (SessionError || std.mem.Allocator.Error)!SpawnedSession {
    var size = Winsize{
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 640,
        .ws_ypixel = 384,
    };

    var master_fd: std.posix.fd_t = undefined;
    var slave_fd: std.posix.fd_t = undefined;
    if (openpty(&master_fd, &slave_fd, null, null, &size) < 0) {
        return error.OpenPtyFailed;
    }
    errdefer {
        std.posix.close(master_fd);
        std.posix.close(slave_fd);
    }

    var tty_name_buf: [128]u8 = undefined;
    const tty_name = if (ttyname_r(slave_fd, @ptrCast(&tty_name_buf), tty_name_buf.len) == 0)
        try allocator.dupe(u8, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&tty_name_buf)), 0))
    else
        try std.fmt.allocPrint(allocator, "pty-{d}", .{master_fd});
    errdefer allocator.free(tty_name);

    const exec_args = try buildExecArgs(allocator, argv);
    defer exec_args.deinit(allocator);

    const cwd_z = if (cwd) |value| try allocator.dupeZ(u8, value) else null;
    defer if (cwd_z) |value| allocator.free(value);

    const fork_result = std.posix.fork() catch return error.ForkFailed;
    if (fork_result == 0) {
        childExec(master_fd, slave_fd, exec_args, cwd_z);
    }

    std.posix.close(slave_fd);
    return .{
        .master_fd = master_fd,
        .pid = fork_result,
        .tty_name = tty_name,
        .initial_size = size,
    };
}

fn childExec(
    master_fd: std.posix.fd_t,
    slave_fd: std.posix.fd_t,
    exec_args: ExecArgs,
    cwd: ?[:0]u8,
) noreturn {
    _ = c.close(master_fd);
    _ = c.setsid();
    _ = c.ioctl(slave_fd, c.TIOCSCTTY, @as(c_int, 0));
    _ = c.dup2(slave_fd, c.STDIN_FILENO);
    _ = c.dup2(slave_fd, c.STDOUT_FILENO);
    _ = c.dup2(slave_fd, c.STDERR_FILENO);
    if (slave_fd > c.STDERR_FILENO) {
        _ = c.close(slave_fd);
    }

    if (cwd) |path| {
        if (c.chdir(path.ptr) < 0) {
            c._exit(127);
        }
    }

    const file = exec_args.argv[0] orelse c._exit(127);
    _ = c.execvp(file, @ptrCast(exec_args.argv.ptr));
    c._exit(127);
}

fn buildExecArgs(allocator: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error!ExecArgs {
    const storage = try allocator.alloc([:0]u8, argv.len);
    errdefer allocator.free(storage);

    var filled: usize = 0;
    errdefer {
        for (storage[0..filled]) |arg| allocator.free(arg);
    }

    for (argv, 0..) |arg, index| {
        storage[index] = try allocator.dupeZ(u8, arg);
        filled += 1;
    }

    const argv_ptrs = try allocator.alloc(?[*:0]const u8, argv.len + 1);
    errdefer allocator.free(argv_ptrs);

    for (storage, 0..) |arg, index| {
        argv_ptrs[index] = arg.ptr;
    }
    argv_ptrs[argv.len] = null;

    return .{
        .storage = storage,
        .argv = argv_ptrs,
    };
}

fn dupeStringSlice(allocator: std.mem.Allocator, values: []const []const u8) std.mem.Allocator.Error![][]u8 {
    const out = try allocator.alloc([]u8, values.len);
    errdefer allocator.free(out);

    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |value| allocator.free(value);
    }

    for (values, 0..) |value, index| {
        out[index] = try allocator.dupe(u8, value);
        filled += 1;
    }

    return out;
}

fn freeStringSlice(allocator: std.mem.Allocator, values: [][]u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

test "replay buffer truncates to configured size" {
    var replay = ReplayBuffer.init(std.testing.allocator, 5);
    defer replay.deinit();

    try replay.append("hello");
    try replay.append(" world");

    try std.testing.expectEqualStrings("world", replay.bytes.items);
}

test "manager replays buffered session output on attach" {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var sink = TestSink.init(std.testing.allocator);
    defer sink.deinit();

    var manager = Manager.init(
        std.testing.allocator,
        &loop,
        .{
            .context = &sink,
            .sendControl = testSendControl,
            .sendStream = testSendStream,
        },
        1024,
    );
    defer manager.deinit();

    const argv = [_][]const u8{ "/bin/sh", "-lc", "printf replay-data" };
    const session_id = try manager.createSession(.{ .argv = &argv });

    try loop.run(.until_done);
    try manager.attachStream(session_id, 17, 1024);

    const replay = try collectStreamPayload(std.testing.allocator, &sink, 17);
    defer std.testing.allocator.free(replay);

    try std.testing.expectEqualStrings("replay-data", replay);
    try std.testing.expectEqual(@as(usize, 1), sink.session_exits.items.len);
    try std.testing.expectEqual(session_id, sink.session_exits.items[0].session_id);
}

test "manager routes attached PTY stream input and output" {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }

    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var sink = TestSink.init(std.testing.allocator);
    defer sink.deinit();

    var manager = Manager.init(
        std.testing.allocator,
        &loop,
        .{
            .context = &sink,
            .sendControl = testSendControl,
            .sendStream = testSendStream,
        },
        1024,
    );
    defer manager.deinit();

    const argv = [_][]const u8{ "/bin/sh", "-lc", "stty -echo; read line; printf %s \"$line\"" };
    const session_id = try manager.createSession(.{ .argv = &argv });
    try manager.attachStream(session_id, 23, 0);
    try manager.handleInboundStreamData(23, "stream-check\n");
    try loop.run(.until_done);

    const output = try collectStreamPayload(std.testing.allocator, &sink, 23);
    defer std.testing.allocator.free(output);

    try std.testing.expect(std.mem.indexOf(u8, output, "stream-check") != null);
    try std.testing.expectEqual(@as(usize, 1), sink.session_exits.items.len);
    try std.testing.expectEqual(session_id, sink.session_exits.items[0].session_id);
}

const TestSink = struct {
    allocator: std.mem.Allocator,
    stream_events: std.ArrayList(StreamEvent) = .empty,
    session_exits: std.ArrayList(SessionExitEvent) = .empty,
    stream_closes: std.ArrayList(StreamCloseEvent) = .empty,

    fn init(allocator: std.mem.Allocator) TestSink {
        return .{
            .allocator = allocator,
        };
    }

    fn deinit(self: *TestSink) void {
        for (self.stream_events.items) |event| {
            self.allocator.free(event.payload);
        }
        self.stream_events.deinit(self.allocator);

        for (self.stream_closes.items) |event| {
            self.allocator.free(event.reason);
        }
        self.stream_closes.deinit(self.allocator);
        self.session_exits.deinit(self.allocator);
    }
};

const StreamEvent = struct {
    stream_id: transport.StreamId,
    payload: []u8,
};

const SessionExitEvent = struct {
    session_id: u64,
    exit_status: u32,
};

const StreamCloseEvent = struct {
    stream_id: transport.StreamId,
    reason: []u8,
};

fn testSendControl(context: *anyopaque, message: protocol.ControlMessage) void {
    const sink: *TestSink = @ptrCast(@alignCast(context));
    switch (message) {
        .session_exited => |payload| sink.session_exits.append(sink.allocator, .{
            .session_id = payload.session_id,
            .exit_status = payload.exit_status,
        }) catch unreachable,
        .stream_closed => |payload| sink.stream_closes.append(sink.allocator, .{
            .stream_id = payload.stream_id,
            .reason = sink.allocator.dupe(u8, payload.reason) catch unreachable,
        }) catch unreachable,
        else => {},
    }
}

fn testSendStream(context: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void {
    const sink: *TestSink = @ptrCast(@alignCast(context));
    sink.stream_events.append(sink.allocator, .{
        .stream_id = stream_id,
        .payload = sink.allocator.dupe(u8, payload) catch unreachable,
    }) catch unreachable;
}

fn collectStreamPayload(
    allocator: std.mem.Allocator,
    sink: *const TestSink,
    stream_id: transport.StreamId,
) std.mem.Allocator.Error![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);

    for (sink.stream_events.items) |event| {
        if (event.stream_id != stream_id) continue;
        try buffer.appendSlice(allocator, event.payload);
    }

    return buffer.toOwnedSlice(allocator);
}
