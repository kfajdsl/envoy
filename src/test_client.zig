const std = @import("std");
const daemon = @import("daemon.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

const stdout = std.io.getStdOut().writer();

pub fn main() !void {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer {
        const status = debug_allocator.deinit();
        if (status == .leak) {
            std.log.debug("memory leak detected", .{});
        } else {
            std.log.debug("no memory leaks", .{});
        }
    }
    const allocator = debug_allocator.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var socket_path = try daemon.defaultSocketPath(allocator);
    defer allocator.free(socket_path);

    var index: usize = 1;
    while (index < args.len and std.mem.eql(u8, args[index], "--socket")) {
        index += 1;
        if (index >= args.len) return error.InvalidArguments;
        allocator.free(socket_path);
        socket_path = try allocator.dupe(u8, args[index]);
        index += 1;
    }

    if (index >= args.len) {
        try printUsage();
        return;
    }

    const fd = try connectUnix(socket_path);
    defer std.posix.close(fd);

    var decoder = transport.Decoder.init(allocator, transport.default_max_frame_len);
    defer decoder.deinit();

    try sendControl(fd, allocator, .{ .hello = .{ .client_name = "envoy-test-client" } });
    try printNextControl(fd, allocator, &decoder);

    const command = args[index];
    index += 1;

    if (std.mem.eql(u8, command, "ping")) {
        try sendControl(fd, allocator, .{ .ping = .{ .request_id = 1 } });
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "list-sessions")) {
        try sendControl(fd, allocator, .{ .list_sessions = .{ .request_id = 1 } });
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "shutdown")) {
        try sendControl(fd, allocator, .{ .shutdown = .{ .request_id = 1 } });
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "load")) {
        if (index + 1 >= args.len) return error.InvalidArguments;
        const chunk_name = args[index];
        const file_path = args[index + 1];
        const source = try std.fs.cwd().readFileAlloc(allocator, file_path, 1024 * 1024);
        defer allocator.free(source);

        try sendControl(fd, allocator, .{ .load_chunk = .{
            .request_id = 1,
            .name = chunk_name,
            .source = source,
        } });
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "call")) {
        if (index >= args.len) return error.InvalidArguments;
        const function_name = args[index];
        index += 1;

        const call_args = try allocator.alloc(protocol.Scalar, args.len - index);
        defer allocator.free(call_args);
        for (args[index..], 0..) |arg, arg_index| {
            call_args[arg_index] = .{ .string = arg };
        }

        try sendControl(fd, allocator, .{ .lua_call = .{
            .request_id = 1,
            .function_name = function_name,
            .args = call_args,
        } });
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "create-session")) {
        if (index >= args.len) return error.InvalidArguments;
        const cwd = try std.process.getCwdAlloc(allocator);
        defer allocator.free(cwd);

        try sendControl(fd, allocator, .{ .create_session = .{
            .request_id = 1,
            .cwd = cwd,
            .argv = args[index..],
        } });
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "attach")) {
        if (index >= args.len) return error.InvalidArguments;
        const session_id = try std.fmt.parseInt(u64, args[index], 10);
        index += 1;

        const stream_id: transport.StreamId = if (index < args.len)
            try std.fmt.parseInt(transport.StreamId, args[index], 10)
        else
            1;
        if (index < args.len) index += 1;

        const replay_bytes: u32 = if (index < args.len)
            try std.fmt.parseInt(u32, args[index], 10)
        else
            4096;

        try sendControl(fd, allocator, .{ .open_stream = .{
            .request_id = 1,
            .stream_id = stream_id,
            .kind = .session_io,
            .session_id = session_id,
            .replay_bytes = replay_bytes,
        } });
        try printNextControl(fd, allocator, &decoder);

        while (true) {
            var frame = readFrame(fd, &decoder) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            defer frame.deinit(allocator);

            if (frame.stream_id == transport.control_stream_id) {
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                try printMessage(try protocol.decode(arena.allocator(), frame.payload));
            } else if (frame.stream_id == stream_id) {
                try stdout.writeAll(frame.payload);
            }
        }
        return;
    }

    try printUsage();
}

fn printUsage() !void {
    try std.io.getStdErr().writer().writeAll(
        \\usage: envoy-test-client [--socket PATH] <command>
        \\  ping
        \\  list-sessions
        \\  load <chunk-name> <file>
        \\  call <function> [args...]
        \\  create-session <command> [args...]
        \\  attach <session-id> [stream-id] [replay-bytes]
        \\  shutdown
        \\
    );
}

fn connectUnix(socket_path: []const u8) !std.posix.fd_t {
    const address = try std.net.Address.initUnix(socket_path);
    const fd = try std.posix.socket(address.any.family, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    errdefer std.posix.close(fd);
    try std.posix.connect(fd, &address.any, address.getOsSockLen());
    return fd;
}

fn sendControl(fd: std.posix.fd_t, allocator: std.mem.Allocator, message: protocol.ControlMessage) !void {
    const payload = try protocol.encode(allocator, message);
    defer allocator.free(payload);

    const bytes = try transport.encodeFrame(allocator, .{
        .stream_id = transport.control_stream_id,
        .payload = payload,
    });
    defer allocator.free(bytes);

    try writeAll(fd, bytes);
}

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        offset += try std.posix.write(fd, bytes[offset..]);
    }
}

fn readControl(fd: std.posix.fd_t, allocator: std.mem.Allocator, decoder: *transport.Decoder) !transport.OwnedFrame {
    while (true) {
        var frame = try readFrame(fd, decoder);
        if (frame.stream_id != transport.control_stream_id) {
            frame.deinit(allocator);
            continue;
        }

        return frame;
    }
}

fn printNextControl(fd: std.posix.fd_t, allocator: std.mem.Allocator, decoder: *transport.Decoder) !void {
    var frame = try readControl(fd, allocator, decoder);
    defer frame.deinit(allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try printMessage(try protocol.decode(arena.allocator(), frame.payload));
}

fn readFrame(
    fd: std.posix.fd_t,
    decoder: *transport.Decoder,
) !transport.OwnedFrame {
    while (true) {
        if (try decoder.next()) |frame| {
            return frame;
        }

        var buffer: [4096]u8 = undefined;
        const amount = try std.posix.read(fd, &buffer);
        if (amount == 0) return error.EndOfStream;
        try decoder.feed(buffer[0..amount]);
    }
}

fn printMessage(message: protocol.ControlMessage) !void {
    switch (message) {
        .hello_ok => |payload| try stdout.print("hello_ok server={s} protocol={d}\n", .{ payload.server_name, payload.protocol_version }),
        .pong => |payload| try stdout.print("pong request_id={d}\n", .{payload.request_id}),
        .ok => |payload| try stdout.print("ok request_id={d} message={s}\n", .{ payload.request_id, payload.message }),
        .failure => |payload| try stdout.print("error request_id={any} message={s}\n", .{ payload.request_id, payload.message }),
        .session_created => |payload| try stdout.print("session_created request_id={d} session_id={d}\n", .{ payload.request_id, payload.session_id }),
        .sessions => |payload| {
            try stdout.print("sessions request_id={d} count={d}\n", .{ payload.request_id, payload.sessions.len });
            for (payload.sessions) |summary| {
                try stdout.print("  session {d} running={} attached={any} tty={s}\n", .{
                    summary.id,
                    summary.running,
                    summary.attached_stream,
                    summary.tty_name,
                });
            }
        },
        .lua_result => |payload| {
            switch (payload.value) {
                .nil => try stdout.print("lua_result request_id={d} value=nil\n", .{payload.request_id}),
                .boolean => |flag| try stdout.print("lua_result request_id={d} value={}\n", .{ payload.request_id, flag }),
                .integer => |number| try stdout.print("lua_result request_id={d} value={d}\n", .{ payload.request_id, number }),
                .string => |text| try stdout.print("lua_result request_id={d} value={s}\n", .{ payload.request_id, text }),
            }
        },
        .stream_opened => |payload| try stdout.print("stream_opened request_id={d} stream_id={d} session_id={d}\n", .{
            payload.request_id,
            payload.stream_id,
            payload.session_id,
        }),
        .stream_closed => |payload| try stdout.print("stream_closed stream_id={d} reason={s}\n", .{ payload.stream_id, payload.reason }),
        .session_exited => |payload| try stdout.print("session_exited session_id={d} exit_status={d}\n", .{ payload.session_id, payload.exit_status }),
        else => try stdout.print("{s}\n", .{@tagName(message)}),
    }
}
