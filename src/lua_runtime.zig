const std = @import("std");
const file_io = @import("file_io.zig");
const lua = @import("lua.zig");
const lua_msgpack = @import("lua_msgpack.zig");
const msgpack = @import("msgpack.zig");
const process = @import("process.zig");
const transport = @import("transport.zig");
const xev = @import("xev");

pub const Callbacks = struct {
    context: *anyopaque,
    sendFrame: *const fn (ctx: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void,
    requestShutdown: *const fn (ctx: *anyopaque) void,
};

pub const Runtime = struct {
    allocator_ptr: *std.mem.Allocator,
    allocator: std.mem.Allocator,
    state: *lua.State,
    processes: *process.Manager,
    files: file_io.Manager,
    loop: *xev.Loop,
    callbacks: Callbacks,
    timers: std.AutoHashMap(u64, *TimerEntry),
    next_timer_id: u64 = 1,

    pub fn init(
        allocator_ptr: *std.mem.Allocator,
        loop: *xev.Loop,
        processes: *process.Manager,
        callbacks: Callbacks,
    ) (lua.LuaError || std.mem.Allocator.Error)!Runtime {
        const allocator = allocator_ptr.*;
        var runtime: Runtime = .{
            .allocator_ptr = allocator_ptr,
            .allocator = allocator,
            .state = undefined,
            .processes = processes,
            .files = undefined,
            .loop = loop,
            .callbacks = callbacks,
            .timers = std.AutoHashMap(u64, *TimerEntry).init(allocator),
        };

        runtime.state = try lua.newState(allocator_ptr, 0);
        errdefer lua.close(runtime.state);

        runtime.files = file_io.Manager.init(
            allocator,
            loop,
            .{
                .context = @ptrCast(runtime.state),
                .onRead = onFileRead,
                .onWrite = onFileWrite,
                .onClose = onFileClose,
                .onError = onFileError,
            },
        );

        lua.openSelectedLibs(runtime.state);
        return runtime;
    }

    pub fn bind(self: *Runtime) (lua.LuaError || std.mem.Allocator.Error)!void {
        try self.installEnvoyTable();
        try self.loadBootstrap();
    }

    pub fn deinit(self: *Runtime) void {
        var timer_iter = self.timers.iterator();
        while (timer_iter.next()) |entry| {
            const timer_entry = entry.value_ptr.*;
            timer_entry.timer.deinit();
            self.allocator.destroy(timer_entry);
        }
        self.timers.deinit();
        self.files.deinit();
        lua.close(self.state);
    }

    pub fn dispatchControl(self: *Runtime, payload: []const u8) void {
        self.callLuaCallback("_on_control", .{ .msgpack = payload });
    }

    pub fn dispatchStreamData(self: *Runtime, stream_id: transport.StreamId, payload: []const u8) void {
        self.callLuaCallback("_on_stream", .{ .stream = .{ .id = stream_id, .data = payload } });
    }

    pub fn dispatchProcessExit(self: *Runtime, process_id: u64, exit_status: u32) void {
        self.callLuaCallback("_on_process_exit", .{ .process_exit = .{ .id = process_id, .status = exit_status } });
    }

    pub fn dispatchStreamClose(self: *Runtime, stream_id: transport.StreamId, reason: []const u8) void {
        self.callLuaCallback("_on_stream_close", .{ .stream_close = .{ .id = stream_id, .reason = reason } });
    }

    pub fn dispatchConnect(self: *Runtime) void {
        self.callLuaCallback("_on_connect", .{ .none = {} });
    }

    pub fn dispatchDisconnect(self: *Runtime) void {
        self.callLuaCallback("_on_disconnect", .{ .none = {} });
    }

    const CallbackArgs = union(enum) {
        none: void,
        msgpack: []const u8,
        stream: struct { id: transport.StreamId, data: []const u8 },
        process_exit: struct { id: u64, status: u32 },
        stream_close: struct { id: transport.StreamId, reason: []const u8 },
        timer: u64,
    };

    fn callLuaCallback(self: *Runtime, field_name: [*:0]const u8, args: CallbackArgs) void {
        const state = self.state;

        // Stack: []
        if (lua.getGlobal(state, "envoy") != .table) {
            lua.pop(state, 1);
            return;
        }
        // Stack: [envoy_table]

        if (lua.getField(state, -1, field_name) != .function) {
            lua.pop(state, 2);
            return;
        }
        // Stack: [envoy_table, function]

        const nargs: c_int = switch (args) {
            .none => 0,
            .msgpack => |payload| blk: {
                var decoder = msgpack.Decoder.init(payload);
                lua_msgpack.pushMsgpackValue(state, &decoder) catch {
                    std.log.warn("failed to decode msgpack for Lua callback", .{});
                    lua.pop(state, 2);
                    return;
                };
                break :blk 1;
            },
            .stream => |s| blk: {
                lua.pushInteger(state, s.id);
                lua.pushString(state, s.data);
                break :blk 2;
            },
            .process_exit => |p| blk: {
                lua.pushInteger(state, @intCast(p.id));
                lua.pushInteger(state, @intCast(p.status));
                break :blk 2;
            },
            .stream_close => |s| blk: {
                lua.pushInteger(state, s.id);
                lua.pushString(state, s.reason);
                break :blk 2;
            },
            .timer => |id| blk: {
                lua.pushInteger(state, @intCast(id));
                break :blk 1;
            },
        };
        // Stack: [envoy_table, function, arg1?, arg2?]

        lua.pcall(state, nargs, 0, 0) catch {
            const err_msg = lua.toString(state, -1) orelse "unknown error in Lua callback";
            std.log.warn("Lua callback {s} failed: {s}", .{ field_name, err_msg });
            lua.pop(state, 1);
        };
        // Stack: [envoy_table] (function and args consumed by pcall)
        lua.setTop(state, 0);
    }

    fn installEnvoyTable(self: *Runtime) (lua.LuaError || std.mem.Allocator.Error)!void {
        const state = self.state;
        lua.createTable(state, 0, 17);

        pushHostFunction(state, self, luaLog);
        lua.setField(state, -2, "log");

        pushHostFunction(state, self, luaSend);
        lua.setField(state, -2, "send");

        pushHostFunction(state, self, luaSendRaw);
        lua.setField(state, -2, "send_raw");

        pushHostFunction(state, self, luaSpawn);
        lua.setField(state, -2, "spawn");

        pushHostFunction(state, self, luaResize);
        lua.setField(state, -2, "resize");

        pushHostFunction(state, self, luaBind);
        lua.setField(state, -2, "bind");

        pushHostFunction(state, self, luaUnbind);
        lua.setField(state, -2, "unbind");

        pushHostFunction(state, self, luaUnbindAll);
        lua.setField(state, -2, "unbind_all");

        pushHostFunction(state, self, luaProcesses);
        lua.setField(state, -2, "processes");

        pushHostFunction(state, self, luaShutdown);
        lua.setField(state, -2, "shutdown");

        pushHostFunction(state, self, luaTimer);
        lua.setField(state, -2, "timer");

        pushHostFunction(state, self, luaAckStream);
        lua.setField(state, -2, "_ack_stream");

        pushHostFunction(state, self, luaFileOpen);
        lua.setField(state, -2, "_file_open");

        pushHostFunction(state, self, luaFilePRead);
        lua.setField(state, -2, "_file_pread");

        pushHostFunction(state, self, luaFilePWrite);
        lua.setField(state, -2, "_file_pwrite");

        pushHostFunction(state, self, luaFileClose);
        lua.setField(state, -2, "_file_close");

        lua.setGlobal(state, "envoy");
    }

    fn loadBootstrap(self: *Runtime) lua.LuaError!void {
        const source = @embedFile("bootstrap.lua");
        try lua.loadBuffer(self.state, source, "=bootstrap", "t");
        try lua.pcall(self.state, 0, 0, 0);
        lua.setTop(self.state, 0);
    }
};

const TimerEntry = struct {
    runtime: *Runtime,
    timer_id: u64,
    timer: xev.Timer,
    completion: xev.Completion = undefined,
};

fn pushHostFunction(state: *lua.State, runtime: *Runtime, function: lua.CFunction) void {
    lua.pushLightUserData(state, @ptrCast(runtime));
    lua.pushCClosure(state, function, 1);
}

fn runtimeFromUpvalue(state: *lua.State) *Runtime {
    const value = lua.toUserData(state, lua.upvalueIndex(1)) orelse unreachable;
    return @ptrCast(@alignCast(value));
}

fn luaLog(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const message = lua.toString(s, 1) orelse return lua.raiseError(s, "envoy.log expects a string");
    std.log.info("lua: {s}", .{message});
    return 0;
}

fn luaSend(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    if (!lua.isNumber(s, 1)) {
        return lua.raiseError(s, "envoy.send: first argument must be a stream_id (integer)");
    }
    const stream_id: transport.StreamId = @intCast(lua.toInteger(s, 1));

    var encoder = msgpack.Encoder.init(runtime.allocator);
    defer encoder.deinit();

    lua_msgpack.encodeLuaValue(s, 2, &encoder) catch {
        return lua.raiseError(s, "envoy.send: failed to encode value as msgpack");
    };

    const payload = encoder.toOwnedSlice() catch {
        return lua.raiseError(s, "envoy.send: out of memory");
    };
    defer runtime.allocator.free(payload);

    runtime.callbacks.sendFrame(runtime.callbacks.context, stream_id, payload);
    return 0;
}

fn luaSendRaw(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    if (!lua.isNumber(s, 1)) {
        return lua.raiseError(s, "envoy.send_raw: first argument must be a stream_id (integer)");
    }
    const stream_id: transport.StreamId = @intCast(lua.toInteger(s, 1));

    const data = lua.toString(s, 2) orelse return lua.raiseError(s, "envoy.send_raw: second argument must be a string");

    runtime.callbacks.sendFrame(runtime.callbacks.context, stream_id, data);
    return 0;
}

fn luaSpawn(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    if (!lua.isTable(s, 1)) {
        return lua.raiseError(s, "envoy.spawn: argument must be a table {argv=..., cwd=..., pty=...}");
    }

    var argv_buf: [256][]const u8 = undefined;
    var argc: usize = 0;

    _ = lua.getField(s, 1, "argv");
    if (!lua.isTable(s, -1)) {
        lua.pop(s, 1);
        return lua.raiseError(s, "envoy.spawn: argv must be a table");
    }
    const argv_len = lua.rawLen(s, -1);
    if (argv_len == 0 or argv_len > argv_buf.len) {
        lua.pop(s, 1);
        return lua.raiseError(s, "envoy.spawn: argv is empty or too large");
    }
    for (1..argv_len + 1) |i| {
        _ = lua.rawGetIndex(s, -1, @intCast(i));
        argv_buf[argc] = lua.toString(s, -1) orelse {
            lua.pop(s, 2);
            return lua.raiseError(s, "envoy.spawn: argv elements must be strings");
        };
        argc += 1;
        lua.pop(s, 1);
    }
    lua.pop(s, 1);

    _ = lua.getField(s, 1, "cwd");
    const cwd = if (lua.isNil(s, -1)) null else lua.toString(s, -1);
    lua.pop(s, 1);

    _ = lua.getField(s, 1, "pty");
    const use_pty = if (lua.isNil(s, -1)) true else lua.toBoolean(s, -1);
    lua.pop(s, 1);

    const pid = runtime.processes.createProcess(.{
        .argv = argv_buf[0..argc],
        .cwd = cwd,
        .io_mode = if (use_pty) .pty else .pipe,
    }) catch |err| {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy.spawn failed: {s}", .{@errorName(err)}) catch "envoy.spawn failed";
        return lua.raiseError(s, msg);
    };

    lua.pushInteger(s, @intCast(pid));
    return 1;
}

fn luaResize(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    const pid: u64 = @intCast(lua.toInteger(s, 1));
    const rows: u16 = @intCast(lua.toInteger(s, 2));
    const cols: u16 = @intCast(lua.toInteger(s, 3));

    runtime.processes.resizeProcess(pid, rows, cols) catch |err| {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy.resize failed: {s}", .{@errorName(err)}) catch "envoy.resize failed";
        return lua.raiseError(s, msg);
    };
    return 0;
}

fn luaBind(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    const pid: u64 = @intCast(lua.toInteger(s, 1));
    const stream_id: transport.StreamId = @intCast(lua.toInteger(s, 2));
    const replay_bytes: u32 = if (lua.isNumber(s, 3)) @intCast(lua.toInteger(s, 3)) else 0;

    runtime.processes.attachStream(pid, stream_id, replay_bytes) catch |err| {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy.bind failed: {s}", .{@errorName(err)}) catch "envoy.bind failed";
        return lua.raiseError(s, msg);
    };
    return 0;
}

fn luaUnbind(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);
    const stream_id: transport.StreamId = @intCast(lua.toInteger(s, 1));
    runtime.processes.closeStreamBinding(stream_id);
    return 0;
}

fn luaUnbindAll(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);
    runtime.processes.detachAllStreams();
    return 0;
}

fn luaAckStream(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);
    const stream_id: transport.StreamId = @intCast(lua.toInteger(s, 1));
    runtime.processes.ackStream(stream_id) catch |err| {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy._ack_stream failed: {s}", .{@errorName(err)}) catch "envoy._ack_stream failed";
        return lua.raiseError(s, msg);
    };
    return 0;
}

fn luaProcesses(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();

    const summaries = runtime.processes.collectSummaries(arena.allocator()) catch |err| {
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy.processes failed: {s}", .{@errorName(err)}) catch "envoy.processes failed";
        return lua.raiseError(s, msg);
    };

    lua.createTable(s, @intCast(summaries.len), 0);
    for (summaries, 0..) |summary, index| {
        lua.createTable(s, 0, 7);
        lua.pushInteger(s, @intCast(summary.id));
        lua.setField(s, -2, "id");
        lua.pushBoolean(s, summary.running);
        lua.setField(s, -2, "running");
        if (summary.attached_stream) |sid| {
            lua.pushInteger(s, sid);
        } else {
            lua.pushNil(s);
        }
        lua.setField(s, -2, "attached_stream");
        if (summary.exit_status) |es| {
            lua.pushInteger(s, es);
        } else {
            lua.pushNil(s);
        }
        lua.setField(s, -2, "exit_status");
        if (summary.tty_name) |name| {
            lua.pushString(s, name);
        } else {
            lua.pushNil(s);
        }
        lua.setField(s, -2, "tty_name");
        if (summary.cwd) |cwd| {
            lua.pushString(s, cwd);
        } else {
            lua.pushNil(s);
        }
        lua.setField(s, -2, "cwd");

        lua.createTable(s, @intCast(summary.command.len), 0);
        for (summary.command, 0..) |arg, arg_index| {
            lua.pushString(s, arg);
            lua.rawSetIndex(s, -2, @intCast(arg_index + 1));
        }
        lua.setField(s, -2, "argv");
        lua.rawSetIndex(s, -2, @intCast(index + 1));
    }

    return 1;
}

fn luaShutdown(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);
    runtime.callbacks.requestShutdown(runtime.callbacks.context);
    return 0;
}

fn luaTimer(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    if (!lua.isNumber(s, 1)) {
        return lua.raiseError(s, "envoy.timer: first argument must be milliseconds (integer)");
    }
    const delay_ms = lua.toInteger(s, 1);
    if (delay_ms < 0) {
        return lua.raiseError(s, "envoy.timer: delay must be non-negative");
    }

    const timer_id = runtime.next_timer_id;
    runtime.next_timer_id += 1;

    const entry = runtime.allocator.create(TimerEntry) catch {
        return lua.raiseError(s, "envoy.timer: out of memory");
    };
    entry.* = .{
        .runtime = runtime,
        .timer_id = timer_id,
        .timer = xev.Timer.init() catch {
            runtime.allocator.destroy(entry);
            return lua.raiseError(s, "envoy.timer: failed to create timer");
        },
    };

    runtime.timers.put(timer_id, entry) catch {
        entry.timer.deinit();
        runtime.allocator.destroy(entry);
        return lua.raiseError(s, "envoy.timer: out of memory");
    };

    entry.timer.run(runtime.loop, &entry.completion, @intCast(delay_ms), TimerEntry, entry, onTimerFire);

    lua.pushInteger(s, @intCast(timer_id));
    return 1;
}

fn luaFileOpen(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    const path = lua.toString(s, 1) orelse return lua.raiseError(s, "envoy._file_open: first argument must be a path string");
    if (!lua.isTable(s, 2)) {
        return lua.raiseError(s, "envoy._file_open: second argument must be an options table");
    }

    const options = readFileOpenOptions(s, 2);
    const file_id = runtime.files.open(path, options) catch |err| {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy._file_open failed: {s}", .{@errorName(err)}) catch "envoy._file_open failed";
        return lua.raiseError(s, msg);
    };

    lua.pushInteger(s, @intCast(file_id));
    return 1;
}

fn luaFilePRead(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    const file_id: u64 = @intCast(lua.toInteger(s, 1));
    const op_id: u64 = @intCast(lua.toInteger(s, 2));
    const offset: u64 = @intCast(lua.toInteger(s, 3));
    const max_bytes: usize = @intCast(lua.toInteger(s, 4));

    runtime.files.pread(file_id, op_id, max_bytes, offset) catch |err| {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy._file_pread failed: {s}", .{@errorName(err)}) catch "envoy._file_pread failed";
        return lua.raiseError(s, msg);
    };
    return 0;
}

fn luaFilePWrite(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    const file_id: u64 = @intCast(lua.toInteger(s, 1));
    const op_id: u64 = @intCast(lua.toInteger(s, 2));
    const offset: u64 = @intCast(lua.toInteger(s, 3));
    const data = lua.toString(s, 4) orelse return lua.raiseError(s, "envoy._file_pwrite: fourth argument must be a string");

    runtime.files.pwrite(file_id, op_id, offset, data) catch |err| {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy._file_pwrite failed: {s}", .{@errorName(err)}) catch "envoy._file_pwrite failed";
        return lua.raiseError(s, msg);
    };
    return 0;
}

fn luaFileClose(state: ?*lua.State) callconv(.c) c_int {
    const s = state.?;
    const runtime = runtimeFromUpvalue(s);

    const file_id: u64 = @intCast(lua.toInteger(s, 1));
    const op_id: u64 = @intCast(lua.toInteger(s, 2));

    runtime.files.close(file_id, op_id) catch |err| {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrintZ(&buf, "envoy._file_close failed: {s}", .{@errorName(err)}) catch "envoy._file_close failed";
        return lua.raiseError(s, msg);
    };
    return 0;
}

fn readFileOpenOptions(state: *lua.State, index: c_int) file_io.OpenOptions {
    const abs_idx = lua.absIndex(state, index);
    return .{
        .read = getBooleanField(state, abs_idx, "read"),
        .write = getBooleanField(state, abs_idx, "write"),
        .create = getBooleanField(state, abs_idx, "create"),
        .truncate = getBooleanField(state, abs_idx, "truncate"),
    };
}

fn getBooleanField(state: *lua.State, index: c_int, name: [:0]const u8) bool {
    _ = lua.getField(state, index, name.ptr);
    defer lua.pop(state, 1);
    return !lua.isNil(state, -1) and lua.toBoolean(state, -1);
}

fn onTimerFire(
    entry_opt: ?*TimerEntry,
    _: *xev.Loop,
    _: *xev.Completion,
    result: xev.Timer.RunError!void,
) xev.CallbackAction {
    const entry = entry_opt.?;
    _ = result catch {};

    const runtime = entry.runtime;
    const timer_id = entry.timer_id;

    _ = runtime.timers.remove(timer_id);
    entry.timer.deinit();
    runtime.allocator.destroy(entry);

    runtime.callLuaCallback("_on_timer", .{ .timer = timer_id });
    return .disarm;
}

fn onFileRead(context: *anyopaque, op_id: u64, data: []const u8, eof: bool) void {
    const state: *lua.State = @ptrCast(@alignCast(context));
    if (!beginEnvoyCallback(state, "_on_file_op")) return;
    lua.pushInteger(state, @intCast(op_id));
    lua.pushBoolean(state, true);
    lua.pushString(state, data);
    lua.pushBoolean(state, eof);
    finishEnvoyCallback(state, 4, "_on_file_op");
}

fn onFileWrite(context: *anyopaque, op_id: u64, written: usize) void {
    const state: *lua.State = @ptrCast(@alignCast(context));
    if (!beginEnvoyCallback(state, "_on_file_op")) return;
    lua.pushInteger(state, @intCast(op_id));
    lua.pushBoolean(state, true);
    lua.pushInteger(state, @intCast(written));
    finishEnvoyCallback(state, 3, "_on_file_op");
}

fn onFileClose(context: *anyopaque, op_id: u64) void {
    const state: *lua.State = @ptrCast(@alignCast(context));
    if (!beginEnvoyCallback(state, "_on_file_op")) return;
    lua.pushInteger(state, @intCast(op_id));
    lua.pushBoolean(state, true);
    finishEnvoyCallback(state, 2, "_on_file_op");
}

fn onFileError(context: *anyopaque, op_id: u64, message: []const u8) void {
    const state: *lua.State = @ptrCast(@alignCast(context));
    if (!beginEnvoyCallback(state, "_on_file_op")) return;
    lua.pushInteger(state, @intCast(op_id));
    lua.pushBoolean(state, false);
    lua.pushString(state, message);
    finishEnvoyCallback(state, 3, "_on_file_op");
}

fn beginEnvoyCallback(state: *lua.State, field_name: [*:0]const u8) bool {
    if (lua.getGlobal(state, "envoy") != .table) {
        lua.pop(state, 1);
        return false;
    }

    if (lua.getField(state, -1, field_name) != .function) {
        lua.pop(state, 2);
        return false;
    }
    return true;
}

fn finishEnvoyCallback(state: *lua.State, nargs: c_int, callback_name: [*:0]const u8) void {
    lua.pcall(state, nargs, 0, 0) catch {
        const err_msg = lua.toString(state, -1) orelse "unknown error in Lua callback";
        std.log.warn("Lua callback {s} failed: {s}", .{ callback_name, err_msg });
        lua.pop(state, 1);
    };
    lua.setTop(state, 0);
}

test "runtime loads bootstrap and has envoy table" {
    var test_alloc = std.testing.allocator;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var manager = process.Manager.init(
        test_alloc,
        &loop,
        .{
            .context = undefined,
            .onProcessExit = noOpProcessExit,
            .onStreamClose = noOpStreamClose,
            .sendStream = noOpStream,
        },
        1024,
    );
    defer manager.deinit();

    var sent_frames: std.ArrayList(SentFrame) = .empty;
    defer {
        for (sent_frames.items) |f| test_alloc.free(f.payload);
        sent_frames.deinit(test_alloc);
    }
    var test_ctx = TestContext{ .frames = &sent_frames };
    manager.sink.context = &test_ctx;

    var runtime = try Runtime.init(
        &test_alloc,
        &loop,
        &manager,
        .{
            .context = &test_ctx,
            .sendFrame = testSendFrame,
            .requestShutdown = testShutdown,
        },
    );
    defer runtime.deinit();
    try runtime.bind();

    try std.testing.expect(lua.getGlobal(runtime.state, "envoy") == .table);
    try std.testing.expect(lua.getField(runtime.state, -1, "_on_control") == .function);
    lua.pop(runtime.state, 1);
    try std.testing.expect(lua.getField(runtime.state, -1, "handlers") == .table);
    lua.setTop(runtime.state, 0);
}

test "runtime dispatches control message to Lua" {
    var test_alloc = std.testing.allocator;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var manager = process.Manager.init(
        test_alloc,
        &loop,
        .{
            .context = undefined,
            .onProcessExit = noOpProcessExit,
            .onStreamClose = noOpStreamClose,
            .sendStream = noOpStream,
        },
        1024,
    );
    defer manager.deinit();

    var sent_frames: std.ArrayList(SentFrame) = .empty;
    defer {
        for (sent_frames.items) |f| test_alloc.free(f.payload);
        sent_frames.deinit(test_alloc);
    }
    var test_ctx = TestContext{ .frames = &sent_frames };
    manager.sink.context = &test_ctx;

    var runtime = try Runtime.init(
        &test_alloc,
        &loop,
        &manager,
        .{
            .context = &test_ctx,
            .sendFrame = testSendFrame,
            .requestShutdown = testShutdown,
        },
    );
    defer runtime.deinit();
    try runtime.bind();

    var encoder = msgpack.Encoder.init(std.testing.allocator);
    defer encoder.deinit();
    try encoder.writeArrayLen(2);
    try encoder.writeString("hello");
    try encoder.writeString("test-client");
    const hello_bytes = try encoder.toOwnedSlice();
    defer std.testing.allocator.free(hello_bytes);

    runtime.dispatchControl(hello_bytes);

    try std.testing.expect(sent_frames.items.len > 0);
    const response = sent_frames.items[0];
    try std.testing.expectEqual(@as(transport.StreamId, 0), response.stream_id);

    var decoder = msgpack.Decoder.init(response.payload);
    const arr_len = try decoder.readArrayLen();
    try std.testing.expect(arr_len >= 1);
    const msg_type = try decoder.readString();
    try std.testing.expectEqualStrings("hello_ok", msg_type);
}

const SentFrame = struct {
    stream_id: transport.StreamId,
    payload: []u8,
};

const TestContext = struct {
    frames: *std.ArrayList(SentFrame),
    shutdown_requested: bool = false,
};

fn testSendFrame(ctx: *anyopaque, stream_id: transport.StreamId, payload: []const u8) void {
    const test_ctx: *TestContext = @ptrCast(@alignCast(ctx));
    const allocator = std.testing.allocator;
    const dupe = allocator.dupe(u8, payload) catch return;
    test_ctx.frames.append(allocator, .{ .stream_id = stream_id, .payload = dupe }) catch {
        allocator.free(dupe);
    };
}

fn testShutdown(ctx: *anyopaque) void {
    const test_ctx: *TestContext = @ptrCast(@alignCast(ctx));
    test_ctx.shutdown_requested = true;
}

fn noOpProcessExit(_: *anyopaque, _: u64, _: u32) void {}
fn noOpStreamClose(_: *anyopaque, _: transport.StreamId, _: []const u8) void {}
fn noOpStream(_: *anyopaque, _: transport.StreamId, _: []const u8) void {}
