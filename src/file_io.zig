const std = @import("std");
const xev = @import("xev");

pub const OpenOptions = struct {
    read: bool = false,
    write: bool = false,
    create: bool = false,
    truncate: bool = false,
};

pub const Error = error{
    InvalidMode,
    InvalidLength,
    UnknownFile,
    ClosePending,
};

pub const Callbacks = struct {
    context: *anyopaque,
    onRead: *const fn (context: *anyopaque, op_id: u64, data: []const u8, eof: bool) void,
    onWrite: *const fn (context: *anyopaque, op_id: u64, written: usize) void,
    onClose: *const fn (context: *anyopaque, op_id: u64) void,
    onError: *const fn (context: *anyopaque, op_id: u64, message: []const u8) void,
};

pub const Manager = struct {
    allocator: std.mem.Allocator,
    loop: *xev.Loop,
    callbacks: Callbacks,
    next_file_id: u64 = 1,
    files: std.AutoHashMap(u64, *OpenFile),

    pub fn init(
        allocator: std.mem.Allocator,
        loop: *xev.Loop,
        callbacks: Callbacks,
    ) Manager {
        return .{
            .allocator = allocator,
            .loop = loop,
            .callbacks = callbacks,
            .files = std.AutoHashMap(u64, *OpenFile).init(allocator),
        };
    }

    pub fn deinit(self: *Manager) void {
        var iter = self.files.iterator();
        while (iter.next()) |entry| {
            const open_file = entry.value_ptr.*;
            open_file.watcher.deinit();
            open_file.file.close();
            self.allocator.destroy(open_file);
        }
        self.files.deinit();
    }

    pub fn open(self: *Manager, path: []const u8, options: OpenOptions) !u64 {
        if (!options.read and !options.write) {
            return error.InvalidMode;
        }

        var file = if (options.create)
            try std.fs.cwd().createFile(path, .{
                .read = options.read,
                .truncate = options.truncate,
            })
        else
            try std.fs.cwd().openFile(path, .{
                .mode = if (options.read and options.write)
                    .read_write
                else if (options.write)
                    .write_only
                else
                    .read_only,
            });
        errdefer file.close();

        if (!options.create and options.write and options.truncate) {
            try file.setEndPos(0);
        }

        const open_file = try self.allocator.create(OpenFile);
        errdefer self.allocator.destroy(open_file);

        open_file.* = .{
            .id = self.next_file_id,
            .file = file,
            .watcher = try xev.File.init(file),
        };
        errdefer open_file.watcher.deinit();

        try self.files.put(open_file.id, open_file);
        self.next_file_id += 1;
        return open_file.id;
    }

    pub fn pread(self: *Manager, file_id: u64, op_id: u64, max_bytes: usize, offset: u64) !void {
        if (max_bytes == 0) {
            return error.InvalidLength;
        }

        const open_file = self.files.get(file_id) orelse return error.UnknownFile;
        if (open_file.close_requested) |_| {
            return error.ClosePending;
        }

        const op = try self.allocator.create(ReadOp);
        errdefer self.allocator.destroy(op);

        const buffer = try self.allocator.alloc(u8, max_bytes);
        errdefer self.allocator.free(buffer);

        op.* = .{
            .manager = self,
            .file = open_file,
            .op_id = op_id,
            .buffer = buffer,
        };

        open_file.pending_ops += 1;
        open_file.watcher.pread(
            self.loop,
            &op.completion,
            .{ .slice = op.buffer },
            offset,
            ReadOp,
            op,
            onReadComplete,
        );
    }

    pub fn pwrite(self: *Manager, file_id: u64, op_id: u64, offset: u64, data: []const u8) !void {
        const open_file = self.files.get(file_id) orelse return error.UnknownFile;
        if (open_file.close_requested) |_| {
            return error.ClosePending;
        }

        const op = try self.allocator.create(WriteOp);
        errdefer self.allocator.destroy(op);

        const bytes = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(bytes);

        op.* = .{
            .manager = self,
            .file = open_file,
            .op_id = op_id,
            .buffer = bytes,
        };

        open_file.pending_ops += 1;
        open_file.watcher.pwrite(
            self.loop,
            &op.completion,
            .{ .slice = op.buffer },
            offset,
            WriteOp,
            op,
            onWriteComplete,
        );
    }

    pub fn close(self: *Manager, file_id: u64, op_id: u64) !void {
        const open_file = self.files.get(file_id) orelse return error.UnknownFile;
        if (open_file.close_requested) |_| {
            return error.ClosePending;
        }

        open_file.close_requested = op_id;
        if (open_file.pending_ops == 0) {
            try self.scheduleClose(open_file, op_id);
        }
    }

    fn scheduleClose(self: *Manager, open_file: *OpenFile, op_id: u64) !void {
        const op = try self.allocator.create(CloseOp);
        errdefer self.allocator.destroy(op);

        op.* = .{
            .manager = self,
            .file = open_file,
            .op_id = op_id,
        };

        open_file.watcher.close(
            self.loop,
            &op.completion,
            CloseOp,
            op,
            onCloseComplete,
        );
    }

    fn finishPendingOperation(self: *Manager, open_file: *OpenFile) void {
        open_file.pending_ops -= 1;
        if (open_file.pending_ops == 0) {
            if (open_file.close_requested) |op_id| {
                self.scheduleClose(open_file, op_id) catch |err| {
                    self.emitError(op_id, err);
                    open_file.close_requested = null;
                };
            }
        }
    }

    fn emitError(self: *Manager, op_id: u64, err: anyerror) void {
        var buf: [160]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "{s}", .{@errorName(err)}) catch "file operation failed";
        self.callbacks.onError(self.callbacks.context, op_id, message);
    }
};

const OpenFile = struct {
    id: u64,
    file: std.fs.File,
    watcher: xev.File,
    pending_ops: usize = 0,
    close_requested: ?u64 = null,
};

const ReadOp = struct {
    manager: *Manager,
    file: *OpenFile,
    op_id: u64,
    completion: xev.Completion = undefined,
    buffer: []u8,
};

const WriteOp = struct {
    manager: *Manager,
    file: *OpenFile,
    op_id: u64,
    completion: xev.Completion = undefined,
    buffer: []u8,
};

const CloseOp = struct {
    manager: *Manager,
    file: *OpenFile,
    op_id: u64,
    completion: xev.Completion = undefined,
};

fn onReadComplete(
    op_opt: ?*ReadOp,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    _: xev.ReadBuffer,
    result: xev.ReadError!usize,
) xev.CallbackAction {
    const op = op_opt.?;
    defer {
        op.manager.finishPendingOperation(op.file);
        op.manager.allocator.free(op.buffer);
        op.manager.allocator.destroy(op);
    }

    const n = result catch |err| {
        op.manager.emitError(op.op_id, err);
        return .disarm;
    };

    op.manager.callbacks.onRead(op.manager.callbacks.context, op.op_id, op.buffer[0..n], n == 0);
    return .disarm;
}

fn onWriteComplete(
    op_opt: ?*WriteOp,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    _: xev.WriteBuffer,
    result: xev.WriteError!usize,
) xev.CallbackAction {
    const op = op_opt.?;
    defer {
        op.manager.finishPendingOperation(op.file);
        op.manager.allocator.free(op.buffer);
        op.manager.allocator.destroy(op);
    }

    const n = result catch |err| {
        op.manager.emitError(op.op_id, err);
        return .disarm;
    };

    op.manager.callbacks.onWrite(op.manager.callbacks.context, op.op_id, n);
    return .disarm;
}

fn onCloseComplete(
    op_opt: ?*CloseOp,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.File,
    result: xev.CloseError!void,
) xev.CallbackAction {
    const op = op_opt.?;
    defer op.manager.allocator.destroy(op);

    _ = result catch |err| {
        op.file.close_requested = null;
        op.manager.emitError(op.op_id, err);
        return .disarm;
    };

    op.file.watcher.deinit();
    _ = op.manager.files.remove(op.file.id);
    op.manager.allocator.destroy(op.file);
    op.manager.callbacks.onClose(op.manager.callbacks.context, op.op_id);
    return .disarm;
}

test "file manager open write read close roundtrip" {
    var tpool = xev.ThreadPool.init(.{});
    defer tpool.deinit();
    defer tpool.shutdown();

    var loop = try xev.Loop.init(.{ .thread_pool = &tpool });
    defer loop.deinit();

    const path = "test-file-io-roundtrip";
    defer std.fs.cwd().deleteFile(path) catch {};

    var results = TestResults{};
    defer if (results.last_read) |bytes| results.allocator.free(bytes);
    var manager = Manager.init(
        std.testing.allocator,
        &loop,
        .{
            .context = &results,
            .onRead = testOnRead,
            .onWrite = testOnWrite,
            .onClose = testOnClose,
            .onError = testOnError,
        },
    );
    defer manager.deinit();

    const file_id = try manager.open(path, .{
        .read = true,
        .write = true,
        .create = true,
        .truncate = true,
    });

    try manager.pwrite(file_id, 1, 0, "hello");
    try loop.run(.until_done);
    try std.testing.expectEqual(@as(usize, 5), results.last_written.?);

    try manager.pread(file_id, 2, 5, 0);
    try loop.run(.until_done);
    try std.testing.expectEqualStrings("hello", results.last_read.?);
    try std.testing.expectEqual(false, results.last_read_eof.?);

    try manager.close(file_id, 3);
    try loop.run(.until_done);
    try std.testing.expect(results.closed);
}

const TestResults = struct {
    allocator: std.mem.Allocator = std.testing.allocator,
    last_read: ?[]u8 = null,
    last_read_eof: ?bool = null,
    last_written: ?usize = null,
    closed: bool = false,
    had_error: bool = false,
};

fn testOnRead(context: *anyopaque, _: u64, data: []const u8, eof: bool) void {
    const results: *TestResults = @ptrCast(@alignCast(context));
    if (results.last_read) |bytes| {
        results.allocator.free(bytes);
    }
    results.last_read = results.allocator.dupe(u8, data) catch unreachable;
    results.last_read_eof = eof;
}

fn testOnWrite(context: *anyopaque, _: u64, written: usize) void {
    const results: *TestResults = @ptrCast(@alignCast(context));
    results.last_written = written;
}

fn testOnClose(context: *anyopaque, _: u64) void {
    const results: *TestResults = @ptrCast(@alignCast(context));
    results.closed = true;
}

fn testOnError(context: *anyopaque, _: u64, _: []const u8) void {
    const results: *TestResults = @ptrCast(@alignCast(context));
    results.had_error = true;
}
