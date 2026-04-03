const std = @import("std");
const host_api = @import("host_api.zig");
const lua = @import("lua.zig");
const protocol = @import("protocol.zig");
const xev = @import("xev");

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    host: *host_api.Context,
    state: *lua.State,
    tasks: std.AutoHashMap(u64, *Task),
    next_task_id: u64 = 1,
    current_task: ?*Task = null,

    pub fn init(allocator: std.mem.Allocator, host: *host_api.Context) (lua.LuaError || std.mem.Allocator.Error)!Runtime {
        var runtime: Runtime = .{
            .allocator = allocator,
            .host = host,
            .state = undefined,
            .tasks = std.AutoHashMap(u64, *Task).init(allocator),
        };

        runtime.state = try lua.newState(&host.allocator, 0);
        errdefer lua.close(runtime.state);

        lua.openSelectedLibs(runtime.state);
        return runtime;
    }

    pub fn bindHostApi(self: *Runtime) (lua.LuaError || std.mem.Allocator.Error)!void {
        try self.installEnvoyTable();
    }

    pub fn deinit(self: *Runtime) void {
        var iterator = self.tasks.iterator();
        while (iterator.next()) |entry| {
            const task = entry.value_ptr.*;
            task.deinit();
            self.allocator.destroy(task);
        }
        self.tasks.deinit();
        lua.close(self.state);
    }

    pub fn loadChunk(self: *Runtime, name: []const u8, source: []const u8) (lua.LuaError || std.mem.Allocator.Error)!void {
        const name_z = try self.allocator.dupeZ(u8, name);
        defer self.allocator.free(name_z);

        errdefer self.clearStack();
        try lua.loadBuffer(self.state, source, name_z.ptr, "t");
        try lua.pcall(self.state, 0, 0, 0);
        self.clearStack();
    }

    pub fn lastErrorMessage(self: *Runtime) []const u8 {
        return lua.toString(self.state, -1) orelse "unknown lua error";
    }

    pub fn clearStack(self: *Runtime) void {
        lua.setTop(self.state, 0);
    }

    pub fn invokeFunction(
        self: *Runtime,
        connection_id: u64,
        request_id: u64,
        function_name: []const u8,
        args: []const protocol.Scalar,
    ) std.mem.Allocator.Error!void {
        const task = try self.createTask(connection_id, request_id);
        errdefer self.destroyTask(task);

        const function_name_z = try self.allocator.dupeZ(u8, function_name);
        defer self.allocator.free(function_name_z);

        if (lua.getGlobal(task.thread, function_name_z.ptr) != .function) {
            lua.pop(task.thread, 1);
            self.failTask(task, "unknown Lua function");
            return;
        }

        for (args) |arg| {
            try pushScalar(task.thread, arg);
        }

        self.resumeTask(task, @intCast(args.len));
    }

    pub fn cancelConnectionTasks(self: *Runtime, connection_id: u64) void {
        var iterator = self.tasks.iterator();
        while (iterator.next()) |entry| {
            const task = entry.value_ptr.*;
            if (task.connection_id != connection_id) {
                continue;
            }

            task.cancelled = true;
        }
    }

    fn installEnvoyTable(self: *Runtime) (lua.LuaError || std.mem.Allocator.Error)!void {
        const state = self.state;
        lua.createTable(state, 0, 3);
        pushHostFunction(state, self, luaLog);
        lua.setField(state, -2, "log");
        pushHostFunction(state, self, luaSleep);
        lua.setField(state, -2, "sleep");
        pushHostFunction(state, self, luaListProcesses);
        lua.setField(state, -2, "list_processes");
        lua.setGlobal(state, "envoy");
    }

    fn createTask(self: *Runtime, connection_id: u64, request_id: u64) std.mem.Allocator.Error!*Task {
        const task = try self.allocator.create(Task);
        errdefer self.allocator.destroy(task);

        const thread = lua.newThread(self.state);
        const thread_ref = lua.ref(self.state);

        task.* = .{
            .runtime = self,
            .id = self.next_task_id,
            .connection_id = connection_id,
            .request_id = request_id,
            .thread = thread,
            .thread_ref = thread_ref,
        };
        self.next_task_id += 1;
        try self.tasks.put(task.id, task);
        return task;
    }

    fn destroyTask(self: *Runtime, task: *Task) void {
        _ = self.tasks.remove(task.id);
        task.deinit();
        self.allocator.destroy(task);
    }

    fn resumeTask(self: *Runtime, task: *Task, nargs: c_int) void {
        var nresults: c_int = 0;
        self.current_task = task;
        defer self.current_task = null;

        const status = lua.resumeThread(task.thread, null, nargs, &nresults) catch {
            const message = self.stackErrorMessage(task.thread, "lua coroutine failed");
            self.failTask(task, message);
            return;
        };

        switch (status) {
            .yield_ => {},
            .ok => self.finishTask(task, nresults),
        }
    }

    fn finishTask(self: *Runtime, task: *Task, nresults: c_int) void {
        if (task.cancelled) {
            self.destroyTask(task);
            return;
        }

        const value: protocol.Scalar = if (nresults == 0)
            .{ .nil = {} }
        else
            self.scalarFromLua(task.thread, -1) catch {
                self.failTask(task, "unsupported Lua return type");
                return;
            };

        self.host.sendControl(.{ .lua_result = .{
            .request_id = task.request_id,
            .value = value,
        } });
        self.destroyTask(task);
    }

    fn failTask(self: *Runtime, task: *Task, message: []const u8) void {
        defer self.destroyTask(task);

        if (task.cancelled) {
            return;
        }

        self.host.sendControl(.{ .failure = .{
            .request_id = task.request_id,
            .message = message,
        } });
    }

    fn stackErrorMessage(self: *Runtime, state: *lua.State, fallback: []const u8) []const u8 {
        _ = self;
        return lua.toString(state, -1) orelse fallback;
    }

    fn scalarFromLua(self: *Runtime, state: *lua.State, index: c_int) error{Unsupported}!protocol.Scalar {
        _ = self;
        return switch (lua.typeOf(state, index)) {
            .nil => .{ .nil = {} },
            .boolean => .{ .boolean = lua.toBoolean(state, index) },
            .string => .{ .string = lua.toString(state, index) orelse "" },
            .number => if (lua.isInteger(state, index))
                .{ .integer = lua.toInteger(state, index) }
            else
                error.Unsupported,
            else => error.Unsupported,
        };
    }
};

const Task = struct {
    runtime: *Runtime,
    id: u64,
    connection_id: u64,
    request_id: u64,
    thread: *lua.State,
    thread_ref: c_int,
    wake: host_api.WakeRequest = .{},
    wake_active: bool = false,
    cancelled: bool = false,

    fn deinit(self: *Task) void {
        self.wake.deinit();
        lua.unref(self.runtime.state, self.thread_ref);
        lua.setTop(self.thread, 0);
    }
};

fn pushHostFunction(state: *lua.State, runtime: *Runtime, function: lua.CFunction) void {
    lua.pushLightUserData(state, @ptrCast(runtime));
    lua.pushCClosure(state, function, 1);
}

fn runtimeFromUpvalue(state: *lua.State) *Runtime {
    const value = lua.toUserData(state, lua.upvalueIndex(1)) orelse unreachable;
    return @ptrCast(@alignCast(value));
}

fn pushScalar(state: *lua.State, value: protocol.Scalar) std.mem.Allocator.Error!void {
    switch (value) {
        .nil => lua.pushNil(state),
        .boolean => |flag| lua.pushBoolean(state, flag),
        .integer => |number| lua.pushInteger(state, number),
        .string => |text| lua.pushString(state, text),
    }
}

fn taskWake(context: *anyopaque) void {
    const task: *Task = @ptrCast(@alignCast(context));
    task.wake_active = false;

    if (task.cancelled) {
        task.runtime.destroyTask(task);
        return;
    }

    task.runtime.resumeTask(task, 0);
}

fn luaLog(state: ?*lua.State) callconv(.c) c_int {
    const actual_state = state.?;
    const message = lua.toString(actual_state, 1) orelse return lua.raiseError(actual_state, "envoy.log expects a string");
    std.log.info("lua: {s}", .{message});
    return 0;
}

fn luaSleep(state: ?*lua.State) callconv(.c) c_int {
    const actual_state = state.?;
    const runtime = runtimeFromUpvalue(actual_state);
    const task = runtime.current_task orelse return lua.raiseError(actual_state, "envoy.sleep must run inside an envoy task");
    if (!lua.isInteger(actual_state, 1)) {
        return lua.raiseError(actual_state, "envoy.sleep expects an integer delay");
    }

    const delay_ms = lua.toInteger(actual_state, 1);
    if (delay_ms < 0) {
        return lua.raiseError(actual_state, "envoy.sleep delay must be non-negative");
    }

    task.wake_active = true;
    runtime.host.scheduleWake(&task.wake, @intCast(delay_ms), .{
        .context = task,
        .callback = taskWake,
    }) catch |err| {
        var buf: [128]u8 = undefined;
        const message = std.fmt.bufPrintZ(&buf, "envoy.sleep failed: {s}", .{@errorName(err)}) catch "envoy.sleep failed";
        return lua.raiseError(actual_state, message);
    };

    return lua.yieldK(actual_state, 0, 0, null);
}

fn luaListProcesses(state: ?*lua.State) callconv(.c) c_int {
    const actual_state = state.?;
    const runtime = runtimeFromUpvalue(actual_state);

    var arena = std.heap.ArenaAllocator.init(runtime.allocator);
    defer arena.deinit();

    const summaries = runtime.host.collectSummaries(arena.allocator()) catch |err| {
        var buf: [128]u8 = undefined;
        const message = std.fmt.bufPrintZ(&buf, "envoy.list_processes failed: {s}", .{@errorName(err)}) catch "envoy.list_processes failed";
        return lua.raiseError(actual_state, message);
    };

    lua.createTable(actual_state, @intCast(summaries.len), 0);
    for (summaries, 0..) |summary, index| {
        lua.createTable(actual_state, 0, 7);
        lua.pushInteger(actual_state, @intCast(summary.id));
        lua.setField(actual_state, -2, "id");
        lua.pushBoolean(actual_state, summary.running);
        lua.setField(actual_state, -2, "running");
        if (summary.attached_stream) |stream_id| {
            lua.pushInteger(actual_state, stream_id);
        } else {
            lua.pushNil(actual_state);
        }
        lua.setField(actual_state, -2, "attached_stream");
        if (summary.exit_status) |exit_status| {
            lua.pushInteger(actual_state, exit_status);
        } else {
            lua.pushNil(actual_state);
        }
        lua.setField(actual_state, -2, "exit_status");
        if (summary.tty_name) |name| {
            lua.pushString(actual_state, name);
        } else {
            lua.pushNil(actual_state);
        }
        lua.setField(actual_state, -2, "tty_name");
        if (summary.cwd) |cwd| {
            lua.pushString(actual_state, cwd);
        } else {
            lua.pushNil(actual_state);
        }
        lua.setField(actual_state, -2, "cwd");

        lua.createTable(actual_state, @intCast(summary.command.len), 0);
        for (summary.command, 0..) |arg, arg_index| {
            lua.pushString(actual_state, arg);
            lua.rawSetIndex(actual_state, -2, @intCast(arg_index + 1));
        }
        lua.setField(actual_state, -2, "argv");
        lua.rawSetIndex(actual_state, -2, @intCast(index + 1));
    }

    return 1;
}

test "runtime keeps restricted globals unavailable" {
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var manager = @import("process.zig").Manager.init(
        std.testing.allocator,
        &loop,
        .{
            .context = undefined,
            .sendControl = noOpControl,
            .sendStream = noOpStream,
        },
        1024,
    );
    defer manager.deinit();

    var sink = TestSink.init(std.testing.allocator);
    defer sink.deinit();
    manager.sink.context = &sink;

    var host = host_api.Context{
        .allocator = std.testing.allocator,
        .loop = &loop,
        .processes = &manager,
        .sink = manager.sink,
    };
    var runtime = try Runtime.init(std.testing.allocator, &host);
    defer runtime.deinit();
    try runtime.bindHostApi();

    try runtime.loadChunk("restricted", "function has_os() return os == nil end");
    try runtime.invokeFunction(1, 1, "has_os", &.{});
    try loop.run(.until_done);

    try std.testing.expectEqual(@as(usize, 1), sink.messages.items.len);
    switch (sink.messages.items[0]) {
        .lua_result => |payload| switch (payload.value) {
            .boolean => |value| try std.testing.expect(value),
            else => return error.UnexpectedResult,
        },
        else => return error.UnexpectedResult,
    }
}

test "runtime resumes coroutine after sleep" {
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();

    var manager = @import("process.zig").Manager.init(
        std.testing.allocator,
        &loop,
        .{
            .context = undefined,
            .sendControl = noOpControl,
            .sendStream = noOpStream,
        },
        1024,
    );
    defer manager.deinit();

    var sink = TestSink.init(std.testing.allocator);
    defer sink.deinit();
    manager.sink.context = &sink;

    var host = host_api.Context{
        .allocator = std.testing.allocator,
        .loop = &loop,
        .processes = &manager,
        .sink = manager.sink,
    };
    var runtime = try Runtime.init(std.testing.allocator, &host);
    defer runtime.deinit();
    try runtime.bindHostApi();

    try runtime.loadChunk("nap", "function nap() envoy.sleep(1); return 'awake' end");
    try runtime.invokeFunction(1, 5, "nap", &.{});
    try loop.run(.until_done);

    try std.testing.expectEqual(@as(usize, 1), sink.messages.items.len);
    switch (sink.messages.items[0]) {
        .lua_result => |payload| switch (payload.value) {
            .string => |value| try std.testing.expectEqualStrings("awake", value),
            else => return error.UnexpectedResult,
        },
        else => return error.UnexpectedResult,
    }
}

const TestSink = struct {
    allocator: std.mem.Allocator,
    messages: std.ArrayList(protocol.ControlMessage) = .empty,

    fn init(allocator: std.mem.Allocator) TestSink {
        return .{
            .allocator = allocator,
            .messages = .empty,
        };
    }

    fn deinit(self: *TestSink) void {
        self.messages.deinit(self.allocator);
    }
};

fn noOpControl(context: *anyopaque, message: protocol.ControlMessage) void {
    const sink: *TestSink = @ptrCast(@alignCast(context));
    sink.messages.append(sink.allocator, message) catch {};
}

fn noOpStream(_: *anyopaque, _: i32, _: []const u8) void {}
