const std = @import("std");
const builtin = @import("builtin");
const transport = @import("transport.zig");
const xev = @import("xev");

const c = @cImport({
    @cInclude("signal.h");
    @cInclude("sys/ioctl.h");
    @cInclude("unistd.h");
});

pub const IoMode = enum { pty, pipe };

pub const ProcessSummary = struct {
    id: u64,
    attached_stream: ?transport.StreamId,
    running: bool,
    exit_status: ?u32,
    has_pty: bool,
    tty_name: ?[]const u8,
    cwd: ?[]const u8,
    command: []const []const u8,
};

pub const Sink = struct {
    context: *anyopaque,
    onProcessExit: *const fn (context: *anyopaque, process_id: u64, exit_status: u32) void,
    onStreamClose: *const fn (context: *anyopaque, stream_id: transport.StreamId, reason: []const u8) void,
    sendStream: *const fn (context: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void,
};

pub const CreateOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    io_mode: IoMode = .pty,
};

pub const ProcessError = error{
    InvalidCommand,
    UnsupportedPlatform,
    OpenPtyFailed,
    PipeFailed,
    ForkFailed,
    UnknownProcess,
    UnknownStream,
    ProcessExited,
    StreamAlreadyBound,
    StreamAlreadyAttached,
    ResizeFailed,
    NotPtyProcess,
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
    next_process_id: u64 = 1,
    processes: std.AutoHashMap(u64, *Process),
    stream_bindings: std.AutoHashMap(transport.StreamId, *Process),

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
            .processes = std.AutoHashMap(u64, *Process).init(allocator),
            .stream_bindings = std.AutoHashMap(transport.StreamId, *Process).init(allocator),
        };
    }

    pub fn deinit(self: *Manager) void {
        var iterator = self.processes.iterator();
        while (iterator.next()) |entry| {
            const proc = entry.value_ptr.*;
            proc.deinit();
            self.allocator.destroy(proc);
        }

        self.stream_bindings.deinit();
        self.processes.deinit();
    }

    pub fn createProcess(self: *Manager, options: CreateOptions) !u64 {
        if (options.argv.len == 0) {
            return error.InvalidCommand;
        }
        switch (builtin.os.tag) {
            .linux, .macos => {},
            else => return error.UnsupportedPlatform,
        }

        const process_id = self.next_process_id;
        self.next_process_id += 1;

        const proc = try Process.create(self, process_id, options);
        try self.processes.put(process_id, proc);
        proc.armRead();
        proc.armWait();
        return process_id;
    }

    pub fn resizeProcess(self: *Manager, process_id: u64, rows: u16, cols: u16) ProcessError!void {
        const proc = self.processes.get(process_id) orelse return error.UnknownProcess;
        try proc.resize(rows, cols);
    }

    pub fn attachStream(
        self: *Manager,
        process_id: u64,
        stream_id: transport.StreamId,
        replay_bytes: usize,
    ) (ProcessError || std.mem.Allocator.Error)!void {
        if (stream_id == transport.control_stream_id) {
            return error.StreamAlreadyBound;
        }

        if (self.stream_bindings.get(stream_id)) |_| {
            return error.StreamAlreadyBound;
        }

        const proc = self.processes.get(process_id) orelse return error.UnknownProcess;
        if (proc.attachedStreamId()) |existing| {
            if (existing != stream_id) {
                return error.StreamAlreadyAttached;
            }
            return;
        }

        try self.stream_bindings.put(stream_id, proc);
        proc.attached_stream = try BoundStream.init(
            self.allocator,
            stream_id,
            &proc.replay,
            replay_bytes,
            proc.exit_status != null,
        );
    }

    pub fn ackStream(self: *Manager, stream_id: transport.StreamId) (ProcessError || std.mem.Allocator.Error)!void {
        const proc = self.stream_bindings.get(stream_id) orelse return error.UnknownStream;
        try proc.ackStream();
    }

    pub fn closeStreamBinding(self: *Manager, stream_id: transport.StreamId) void {
        self.detachStream(stream_id, null);
    }

    pub fn detachAllStreams(self: *Manager) void {
        var iterator = self.stream_bindings.iterator();
        while (iterator.next()) |entry| {
            entry.value_ptr.*.detachStream();
        }
        self.stream_bindings.clearRetainingCapacity();
    }

    pub fn handleInboundStreamData(
        self: *Manager,
        stream_id: transport.StreamId,
        payload: []const u8,
    ) (ProcessError || std.mem.Allocator.Error)!void {
        const proc = self.stream_bindings.get(stream_id) orelse return error.UnknownStream;
        if (payload.len == 0) {
            proc.requestInputClose();
            return;
        }
        if (proc.exit_status != null) {
            return error.ProcessExited;
        }
        try proc.queueInput(payload);
    }

    pub fn collectSummaries(self: *Manager, allocator: std.mem.Allocator) std.mem.Allocator.Error![]ProcessSummary {
        const summaries = try allocator.alloc(ProcessSummary, self.processes.count());
        var index: usize = 0;
        var iterator = self.processes.iterator();
        while (iterator.next()) |entry| : (index += 1) {
            const proc = entry.value_ptr.*;
            const command = try allocator.alloc([]const u8, proc.argv.len);
            for (command, proc.argv) |*out, arg| {
                out.* = arg;
            }

            summaries[index] = .{
                .id = proc.id,
                .attached_stream = proc.attachedStreamId(),
                .running = proc.exit_status == null,
                .exit_status = proc.exit_status,
                .has_pty = proc.io_mode == .pty,
                .tty_name = proc.tty_name,
                .cwd = proc.cwd,
                .command = command,
            };
        }
        return summaries;
    }

    fn detachStream(self: *Manager, stream_id: transport.StreamId, reason: ?[]const u8) void {
        const proc = self.stream_bindings.get(stream_id) orelse return;
        _ = self.stream_bindings.remove(stream_id);
        proc.detachStream();
        if (reason) |message| {
            self.sink.onStreamClose(self.sink.context, stream_id, message);
        }
    }
};

const Process = struct {
    allocator: std.mem.Allocator,
    manager: *Manager,
    id: u64,
    argv: [][]u8,
    cwd: ?[]u8,
    io_mode: IoMode,
    tty_name: ?[]u8,
    started_at_ns: i128,
    resize_history: std.ArrayList(Winsize),
    attached_stream: ?BoundStream = null,
    exit_status: ?u32 = null,
    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,
    child_pid: std.posix.pid_t,
    read_stream: xev.Stream,
    write_stream: xev.Stream,
    xev_process: xev.Process,
    replay: ReplayBuffer,
    write_queue: xev.WriteQueue = .{},
    pending_input_writes: usize = 0,
    input_close_requested: bool = false,
    input_closed: bool = false,
    read_completion: xev.Completion = undefined,
    process_completion: xev.Completion = undefined,
    read_buffer: [4096]u8 = undefined,

    fn create(
        manager: *Manager,
        process_id: u64,
        options: CreateOptions,
    ) !*Process {
        const proc = try manager.allocator.create(Process);
        errdefer manager.allocator.destroy(proc);

        const argv = try dupeStringSlice(manager.allocator, options.argv);
        errdefer freeStringSlice(manager.allocator, argv);

        const cwd = if (options.cwd) |value| try manager.allocator.dupe(u8, value) else null;
        errdefer if (cwd) |value| manager.allocator.free(value);

        const spawned = switch (options.io_mode) {
            .pty => try spawnPty(manager.allocator, argv, cwd),
            .pipe => try spawnPipe(manager.allocator, argv, cwd),
        };
        errdefer {
            std.posix.close(spawned.read_fd);
            if (spawned.write_fd != spawned.read_fd) {
                std.posix.close(spawned.write_fd);
            }
            if (spawned.tty_name) |name| manager.allocator.free(name);
        }

        var resize_history: std.ArrayList(Winsize) = .empty;
        errdefer resize_history.deinit(manager.allocator);
        if (spawned.initial_size) |size| {
            try resize_history.append(manager.allocator, size);
        }

        var xev_process = try xev.Process.init(spawned.pid);
        errdefer xev_process.deinit();

        proc.* = .{
            .allocator = manager.allocator,
            .manager = manager,
            .id = process_id,
            .argv = argv,
            .cwd = cwd,
            .io_mode = options.io_mode,
            .tty_name = spawned.tty_name,
            .started_at_ns = std.time.nanoTimestamp(),
            .resize_history = resize_history,
            .read_fd = spawned.read_fd,
            .write_fd = spawned.write_fd,
            .child_pid = spawned.pid,
            .read_stream = xev.Stream.initFd(spawned.read_fd),
            .write_stream = xev.Stream.initFd(spawned.write_fd),
            .xev_process = xev_process,
            .replay = ReplayBuffer.init(manager.allocator, manager.replay_capacity),
        };
        return proc;
    }

    fn deinit(self: *Process) void {
        if (self.attachedStreamId()) |stream_id| {
            self.manager.detachStream(stream_id, null);
        }

        if (self.exit_status == null) {
            _ = c.kill(self.child_pid, c.SIGTERM);
        }

        self.xev_process.deinit();
        self.read_stream.deinit();
        std.posix.close(self.read_fd);
        if (self.write_fd != self.read_fd and !self.input_closed) {
            self.write_stream.deinit();
            std.posix.close(self.write_fd);
        }
        self.replay.deinit();
        self.resize_history.deinit(self.allocator);
        if (self.tty_name) |name| self.allocator.free(name);
        if (self.cwd) |value| self.allocator.free(value);
        freeStringSlice(self.allocator, self.argv);
    }

    fn armRead(self: *Process) void {
        self.read_stream.read(
            self.manager.loop,
            &self.read_completion,
            .{ .slice = &self.read_buffer },
            Process,
            self,
            onRead,
        );
    }

    fn armWait(self: *Process) void {
        self.xev_process.wait(
            self.manager.loop,
            &self.process_completion,
            Process,
            self,
            onWait,
        );
    }

    fn resize(self: *Process, rows: u16, cols: u16) ProcessError!void {
        if (self.io_mode != .pty) {
            return error.NotPtyProcess;
        }

        var size = Winsize{
            .ws_row = rows,
            .ws_col = cols,
            .ws_xpixel = cols * 8,
            .ws_ypixel = rows * 16,
        };

        if (c.ioctl(self.read_fd, c.TIOCSWINSZ, &size) < 0) {
            return error.ResizeFailed;
        }

        self.resize_history.append(self.allocator, size) catch |err| {
            std.log.warn("failed to record resize history for process {}: {s}", .{ self.id, @errorName(err) });
        };
    }

    fn queueInput(self: *Process, payload: []const u8) std.mem.Allocator.Error!void {
        if (self.input_closed) return;
        const pending = try self.allocator.create(PendingWrite);
        errdefer self.allocator.destroy(pending);

        const bytes = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(bytes);

        pending.* = .{
            .proc = self,
            .bytes = bytes,
        };

        self.pending_input_writes += 1;
        self.write_stream.queueWrite(
            self.manager.loop,
            &self.write_queue,
            &pending.request,
            .{ .slice = pending.bytes },
            PendingWrite,
            pending,
            onWrite,
        );
    }

    fn attachedStreamId(self: *const Process) ?transport.StreamId {
        if (self.attached_stream) |stream| {
            return stream.id;
        }
        return null;
    }

    fn ackStream(self: *Process) std.mem.Allocator.Error!void {
        var stream = &(self.attached_stream orelse return);
        if (stream.acked) return;

        stream.acked = true;
        try stream.flush(self.manager);

        if (stream.pending_eof) {
            self.manager.sink.sendStream(self.manager.sink.context, stream.id, "");
            self.manager.detachStream(stream.id, "process exited");
        }
    }

    fn detachStream(self: *Process) void {
        if (self.attached_stream) |*stream| {
            stream.deinit(self.allocator);
        }
        self.attached_stream = null;
    }

    fn requestInputClose(self: *Process) void {
        if (self.input_closed or self.io_mode == .pty) return;
        self.input_close_requested = true;
        if (self.pending_input_writes == 0) {
            self.closeInputNow();
        }
    }

    fn closeInputNow(self: *Process) void {
        if (self.input_closed or self.io_mode == .pty) return;
        self.input_closed = true;
        self.input_close_requested = false;
        self.write_stream.deinit();
        if (self.write_fd != self.read_fd) {
            std.posix.close(self.write_fd);
        }
    }

    fn onRead(
        proc_opt: ?*Process,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Stream,
        buffer: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const proc = proc_opt.?;
        const bytes_read = result catch |err| {
            if (err == error.EOF) {
                return .disarm;
            }
            std.log.warn("read failed for process {}: {s}", .{ proc.id, @errorName(err) });
            return .disarm;
        };

        if (bytes_read == 0) {
            return .disarm;
        }

        const chunk = switch (buffer) {
            .slice => |slice| slice[0..bytes_read],
            .array => |array| array[0..bytes_read],
        };

        proc.replay.append(chunk) catch |err| {
            std.log.warn("failed to append replay data for process {}: {s}", .{ proc.id, @errorName(err) });
        };

        if (proc.attached_stream) |*stream| {
            if (stream.acked) {
                proc.manager.sink.sendStream(proc.manager.sink.context, stream.id, chunk);
            } else {
                stream.appendPending(proc.allocator, chunk) catch |err| {
                    std.log.warn("failed to buffer pre-ack stream data for process {}: {s}", .{ proc.id, @errorName(err) });
                };
            }
        }

        return .rearm;
    }

    fn onWait(
        proc_opt: ?*Process,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Process.WaitError!u32,
    ) xev.CallbackAction {
        const proc = proc_opt.?;
        const exit_status = result catch |err| {
            std.log.warn("process wait failed for process {}: {s}", .{ proc.id, @errorName(err) });
            return .disarm;
        };

        proc.exit_status = exit_status;
        proc.manager.sink.onProcessExit(proc.manager.sink.context, proc.id, exit_status);

        if (proc.attached_stream) |*stream| {
            if (stream.acked) {
                proc.manager.sink.sendStream(proc.manager.sink.context, stream.id, "");
                proc.manager.detachStream(stream.id, "process exited");
            } else {
                stream.pending_eof = true;
            }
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
            pending.proc.allocator.free(pending.bytes);
            pending.proc.allocator.destroy(pending);
        }

        pending.proc.pending_input_writes -= 1;
        _ = result catch |err| {
            std.log.warn("write failed for process {}: {s}", .{ pending.proc.id, @errorName(err) });
            if (pending.proc.input_close_requested and pending.proc.pending_input_writes == 0) {
                pending.proc.closeInputNow();
            }
            return .disarm;
        };

        if (pending.proc.input_close_requested and pending.proc.pending_input_writes == 0) {
            pending.proc.closeInputNow();
        }

        return .disarm;
    }
};

const BoundStream = struct {
    id: transport.StreamId,
    acked: bool = false,
    initial_replay: []u8,
    pending_chunks: std.ArrayList([]u8) = .empty,
    pending_eof: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        stream_id: transport.StreamId,
        replay: *ReplayBuffer,
        replay_bytes: usize,
        process_exited: bool,
    ) std.mem.Allocator.Error!BoundStream {
        return .{
            .id = stream_id,
            .initial_replay = try replay.copyTail(allocator, replay_bytes),
            .pending_eof = process_exited,
        };
    }

    fn deinit(self: *BoundStream, allocator: std.mem.Allocator) void {
        allocator.free(self.initial_replay);
        for (self.pending_chunks.items) |chunk| {
            allocator.free(chunk);
        }
        self.pending_chunks.deinit(allocator);
    }

    fn appendPending(self: *BoundStream, allocator: std.mem.Allocator, chunk: []const u8) std.mem.Allocator.Error!void {
        try self.pending_chunks.append(allocator, try allocator.dupe(u8, chunk));
    }

    fn flush(self: *BoundStream, manager: *Manager) std.mem.Allocator.Error!void {
        if (self.initial_replay.len > 0) {
            manager.sink.sendStream(manager.sink.context, self.id, self.initial_replay);
            manager.allocator.free(self.initial_replay);
            self.initial_replay = &.{};
        }

        for (self.pending_chunks.items) |chunk| {
            manager.sink.sendStream(manager.sink.context, self.id, chunk);
            manager.allocator.free(chunk);
        }
        self.pending_chunks.clearRetainingCapacity();
    }
};

const PendingWrite = struct {
    proc: *Process,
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

const SpawnResult = struct {
    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,
    pid: std.posix.pid_t,
    tty_name: ?[]u8,
    initial_size: ?Winsize,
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
) (ProcessError || std.mem.Allocator.Error)!SpawnResult {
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
        childExecPty(master_fd, slave_fd, exec_args, cwd_z);
    }

    std.posix.close(slave_fd);
    return .{
        .read_fd = master_fd,
        .write_fd = master_fd,
        .pid = fork_result,
        .tty_name = tty_name,
        .initial_size = size,
    };
}

fn spawnPipe(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    cwd: ?[]const u8,
) (ProcessError || std.mem.Allocator.Error)!SpawnResult {
    var stdin_fds: [2]c_int = undefined;
    var stdout_fds: [2]c_int = undefined;

    if (c.pipe(@ptrCast(&stdin_fds)) < 0) return error.PipeFailed;
    errdefer {
        _ = c.close(stdin_fds[0]);
        _ = c.close(stdin_fds[1]);
    }

    if (c.pipe(@ptrCast(&stdout_fds)) < 0) return error.PipeFailed;
    errdefer {
        _ = c.close(stdout_fds[0]);
        _ = c.close(stdout_fds[1]);
    }

    const exec_args = try buildExecArgs(allocator, argv);
    defer exec_args.deinit(allocator);

    const cwd_z = if (cwd) |value| try allocator.dupeZ(u8, value) else null;
    defer if (cwd_z) |value| allocator.free(value);

    const fork_result = std.posix.fork() catch return error.ForkFailed;
    if (fork_result == 0) {
        childExecPipe(stdin_fds, stdout_fds, exec_args, cwd_z);
    }

    _ = c.close(stdin_fds[0]);
    _ = c.close(stdout_fds[1]);

    return .{
        .read_fd = stdout_fds[0],
        .write_fd = stdin_fds[1],
        .pid = fork_result,
        .tty_name = null,
        .initial_size = null,
    };
}

fn childExecPty(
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

fn childExecPipe(
    stdin_fds: [2]c_int,
    stdout_fds: [2]c_int,
    exec_args: ExecArgs,
    cwd: ?[:0]u8,
) noreturn {
    _ = c.close(stdin_fds[1]);
    _ = c.close(stdout_fds[0]);
    _ = c.dup2(stdin_fds[0], c.STDIN_FILENO);
    _ = c.dup2(stdout_fds[1], c.STDOUT_FILENO);
    _ = c.dup2(stdout_fds[1], c.STDERR_FILENO);
    if (stdin_fds[0] > c.STDERR_FILENO) _ = c.close(stdin_fds[0]);
    if (stdout_fds[1] > c.STDERR_FILENO) _ = c.close(stdout_fds[1]);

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

test "manager replays buffered process output on attach" {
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
            .onProcessExit = testOnProcessExit,
            .onStreamClose = testOnStreamClose,
            .sendStream = testSendStream,
        },
        1024,
    );
    defer manager.deinit();

    const argv = [_][]const u8{ "/bin/sh", "-lc", "printf replay-data" };
    const process_id = try manager.createProcess(.{ .argv = &argv });

    try loop.run(.until_done);
    try manager.attachStream(process_id, 17, 1024);
    try manager.ackStream(17);

    const replay = try collectStreamPayload(std.testing.allocator, &sink, 17);
    defer std.testing.allocator.free(replay);

    try std.testing.expectEqualStrings("replay-data", replay);
    try std.testing.expectEqual(@as(usize, 1), sink.process_exits.items.len);
    try std.testing.expectEqual(process_id, sink.process_exits.items[0].process_id);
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
            .onProcessExit = testOnProcessExit,
            .onStreamClose = testOnStreamClose,
            .sendStream = testSendStream,
        },
        1024,
    );
    defer manager.deinit();

    const argv = [_][]const u8{ "/bin/sh", "-lc", "stty -echo; read line; printf %s \"$line\"" };
    const process_id = try manager.createProcess(.{ .argv = &argv });
    try manager.attachStream(process_id, 23, 0);
    try manager.ackStream(23);
    try manager.handleInboundStreamData(23, "stream-check\n");
    try loop.run(.until_done);

    const output = try collectStreamPayload(std.testing.allocator, &sink, 23);
    defer std.testing.allocator.free(output);

    try std.testing.expect(std.mem.indexOf(u8, output, "stream-check") != null);
    try std.testing.expectEqual(@as(usize, 1), sink.process_exits.items.len);
    try std.testing.expectEqual(process_id, sink.process_exits.items[0].process_id);
}

test "pipe mode captures output without PTY" {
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
            .onProcessExit = testOnProcessExit,
            .onStreamClose = testOnStreamClose,
            .sendStream = testSendStream,
        },
        1024,
    );
    defer manager.deinit();

    const argv = [_][]const u8{ "/bin/sh", "-c", "printf pipe-output" };
    const process_id = try manager.createProcess(.{ .argv = &argv, .io_mode = .pipe });

    try loop.run(.until_done);
    try manager.attachStream(process_id, 42, 1024);
    try manager.ackStream(42);

    const replay = try collectStreamPayload(std.testing.allocator, &sink, 42);
    defer std.testing.allocator.free(replay);

    try std.testing.expectEqualStrings("pipe-output", replay);
    try std.testing.expectEqual(@as(usize, 1), sink.process_exits.items.len);
}

const TestSink = struct {
    allocator: std.mem.Allocator,
    stream_events: std.ArrayList(StreamEvent) = .empty,
    process_exits: std.ArrayList(ProcessExitEvent) = .empty,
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
        self.process_exits.deinit(self.allocator);
    }
};

const StreamEvent = struct {
    stream_id: transport.StreamId,
    payload: []u8,
};

const ProcessExitEvent = struct {
    process_id: u64,
    exit_status: u32,
};

const StreamCloseEvent = struct {
    stream_id: transport.StreamId,
    reason: []u8,
};

fn testOnProcessExit(context: *anyopaque, process_id: u64, exit_status: u32) void {
    const sink: *TestSink = @ptrCast(@alignCast(context));
    sink.process_exits.append(sink.allocator, .{
        .process_id = process_id,
        .exit_status = exit_status,
    }) catch unreachable;
}

fn testOnStreamClose(context: *anyopaque, stream_id: transport.StreamId, reason: []const u8) void {
    const sink: *TestSink = @ptrCast(@alignCast(context));
    sink.stream_closes.append(sink.allocator, .{
        .stream_id = stream_id,
        .reason = sink.allocator.dupe(u8, reason) catch unreachable,
    }) catch unreachable;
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
