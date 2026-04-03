const std = @import("std");
const protocol = @import("protocol.zig");
const process = @import("process.zig");
const transport = @import("transport.zig");
const xev = @import("xev");

pub const WakeTarget = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque) void,
};

pub const WakeRequest = struct {
    timer_initialized: bool = false,
    timer: xev.Timer = undefined,
    completion: xev.Completion = undefined,
    target: ?WakeTarget = null,

    pub fn deinit(self: *WakeRequest) void {
        if (self.timer_initialized) {
            self.timer.deinit();
            self.timer_initialized = false;
        }
        self.target = null;
    }
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    loop: *xev.Loop,
    processes: *process.Manager,
    sink: process.Sink,

    pub fn scheduleWake(
        self: *Context,
        request: *WakeRequest,
        delay_ms: usize,
        target: WakeTarget,
    ) !void {
        if (!request.timer_initialized) {
            request.timer = try xev.Timer.init();
            request.timer_initialized = true;
        }

        request.target = target;
        request.timer.run(self.loop, &request.completion, delay_ms, WakeRequest, request, onWake);
    }

    pub fn collectSummaries(self: *Context, allocator: std.mem.Allocator) std.mem.Allocator.Error![]protocol.ProcessSummary {
        return self.processes.collectSummaries(allocator);
    }

    pub fn sendControl(self: *Context, message: protocol.ControlMessage) void {
        self.sink.sendControl(self.sink.context, message);
    }

    pub fn sendStream(self: *Context, stream_id: transport.StreamId, payload: []const u8) void {
        self.sink.sendStream(self.sink.context, stream_id, payload);
    }

    fn onWake(
        request_opt: ?*WakeRequest,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const request = request_opt.?;
        _ = result catch |err| {
            std.log.warn("host wakeup failed: {s}", .{@errorName(err)});
            return .disarm;
        };

        if (request.target) |target| {
            target.callback(target.context);
        }
        return .disarm;
    }
};
