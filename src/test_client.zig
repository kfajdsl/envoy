const std = @import("std");
const daemon = @import("daemon.zig");
const msgpack = @import("msgpack.zig");
const transport = @import("transport.zig");

const stdout_file = std.fs.File.stdout();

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

    {
        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(2);
        try enc.writeString("hello");
        try enc.writeString("envoy-test-client");
        try sendControlBytes(fd, allocator, &enc);
    }
    try printNextControl(fd, allocator, &decoder);

    const command = args[index];
    index += 1;

    if (std.mem.eql(u8, command, "ping")) {
        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(2);
        try enc.writeString("ping");
        try enc.writeUInt(1);
        try sendControlBytes(fd, allocator, &enc);
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "list-processes")) {
        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(2);
        try enc.writeString("list_processes");
        try enc.writeUInt(1);
        try sendControlBytes(fd, allocator, &enc);
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "shutdown")) {
        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(2);
        try enc.writeString("shutdown");
        try enc.writeUInt(1);
        try sendControlBytes(fd, allocator, &enc);
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "load")) {
        if (index + 1 >= args.len) return error.InvalidArguments;
        const chunk_name = args[index];
        const file_path = args[index + 1];
        const source = try std.fs.cwd().readFileAlloc(allocator, file_path, 1024 * 1024);
        defer allocator.free(source);

        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(4);
        try enc.writeString("load_chunk");
        try enc.writeUInt(1);
        try enc.writeString(chunk_name);
        try enc.writeString(source);
        try sendControlBytes(fd, allocator, &enc);
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "call")) {
        if (index >= args.len) return error.InvalidArguments;
        const function_name = args[index];
        index += 1;

        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(4);
        try enc.writeString("lua_call");
        try enc.writeUInt(1);
        try enc.writeString(function_name);
        try enc.writeArrayLen(args.len - index);
        for (args[index..]) |arg| {
            try enc.writeString(arg);
        }
        try sendControlBytes(fd, allocator, &enc);
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "create-process")) {
        if (index >= args.len) return error.InvalidArguments;

        var use_pty = true;
        if (std.mem.eql(u8, args[index], "--pipe")) {
            use_pty = false;
            index += 1;
            if (index >= args.len) return error.InvalidArguments;
        }

        const cwd = try std.process.getCwdAlloc(allocator);
        defer allocator.free(cwd);

        var enc = msgpack.Encoder.init(allocator);
        defer enc.deinit();
        try enc.writeArrayLen(5);
        try enc.writeString("create_process");
        try enc.writeUInt(1);
        try enc.writeString(cwd);
        try enc.writeArrayLen(args.len - index);
        for (args[index..]) |arg| {
            try enc.writeString(arg);
        }
        try enc.writeBool(use_pty);
        try sendControlBytes(fd, allocator, &enc);
        try printNextControl(fd, allocator, &decoder);
        return;
    }

    if (std.mem.eql(u8, command, "attach")) {
        if (index >= args.len) return error.InvalidArguments;
        const process_id = try std.fmt.parseInt(u64, args[index], 10);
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

        {
            var enc = msgpack.Encoder.init(allocator);
            defer enc.deinit();
            try enc.writeArrayLen(6);
            try enc.writeString("open_stream");
            try enc.writeUInt(1);
            try enc.writeInt(stream_id);
            try enc.writeString("process_io");
            try enc.writeUInt(process_id);
            try enc.writeUInt(replay_bytes);
            try sendControlBytes(fd, allocator, &enc);
        }
        try printNextControl(fd, allocator, &decoder);

        while (true) {
            var frame = readFrame(fd, &decoder) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            defer frame.deinit(allocator);

            if (frame.stream_id == transport.control_stream_id) {
                try printMsgpackMessage(frame.payload);
            } else if (frame.stream_id == stream_id) {
                try stdout_file.writeAll(frame.payload);
            }
        }
        return;
    }

    try printUsage();
}

fn printUsage() !void {
    try stdout_file.writeAll(
        \\usage: envoy-test-client [--socket PATH] <command>
        \\  ping
        \\  list-processes
        \\  load <chunk-name> <file>
        \\  call <function> [args...]
        \\  create-process [--pipe] <command> [args...]
        \\  attach <process-id> [stream-id] [replay-bytes]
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

fn sendControlBytes(fd: std.posix.fd_t, allocator: std.mem.Allocator, enc: *msgpack.Encoder) !void {
    const payload = try enc.toOwnedSlice();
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
    try printMsgpackMessage(frame.payload);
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

fn printMsgpackMessage(payload: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = stdout_file.writer(&buf);
    const out = &w.interface;

    var dec = msgpack.Decoder.init(payload);
    const arr_len = dec.readArrayLen() catch {
        try out.print("(invalid message)\n", .{});
        try out.flush();
        return;
    };
    if (arr_len < 1) {
        try out.print("(empty message)\n", .{});
        try out.flush();
        return;
    }

    const msg_type = dec.readString() catch {
        try out.print("(invalid message type)\n", .{});
        try out.flush();
        return;
    };

    if (std.mem.eql(u8, msg_type, "hello_ok")) {
        const server_name = dec.readString() catch "?";
        const proto_ver = dec.readUInt() catch 0;
        try out.print("hello_ok server={s} protocol={d}\n", .{ server_name, proto_ver });
    } else if (std.mem.eql(u8, msg_type, "pong")) {
        const rid = dec.readUInt() catch 0;
        try out.print("pong request_id={d}\n", .{rid});
    } else if (std.mem.eql(u8, msg_type, "ok")) {
        const rid = dec.readUInt() catch 0;
        const message = dec.readString() catch "?";
        try out.print("ok request_id={d} message={s}\n", .{ rid, message });
    } else if (std.mem.eql(u8, msg_type, "error")) {
        const rid_marker = dec.peekByte() catch 0;
        var rid_str: [32]u8 = undefined;
        const rid_display = if (rid_marker == 0xc0) blk: {
            dec.readNil() catch {};
            break :blk "null";
        } else blk: {
            const rid = dec.readUInt() catch 0;
            break :blk std.fmt.bufPrint(&rid_str, "{d}", .{rid}) catch "?";
        };
        const message = dec.readString() catch "?";
        try out.print("error request_id={s} message={s}\n", .{ rid_display, message });
    } else if (std.mem.eql(u8, msg_type, "process_created")) {
        const rid = dec.readUInt() catch 0;
        const pid = dec.readUInt() catch 0;
        try out.print("process_created request_id={d} process_id={d}\n", .{ rid, pid });
    } else if (std.mem.eql(u8, msg_type, "lua_result")) {
        const rid = dec.readUInt() catch 0;
        const value_marker = dec.peekByte() catch 0;
        if (value_marker == 0xc0) {
            dec.readNil() catch {};
            try out.print("lua_result request_id={d} value=nil\n", .{rid});
        } else if (value_marker == 0xc2 or value_marker == 0xc3) {
            const flag = dec.readBool() catch false;
            try out.print("lua_result request_id={d} value={}\n", .{ rid, flag });
        } else if ((value_marker & 0xe0) == 0xa0 or value_marker == 0xd9 or value_marker == 0xda or value_marker == 0xdb) {
            const text = dec.readString() catch "?";
            try out.print("lua_result request_id={d} value={s}\n", .{ rid, text });
        } else {
            const number = dec.readInt() catch 0;
            try out.print("lua_result request_id={d} value={d}\n", .{ rid, number });
        }
    } else if (std.mem.eql(u8, msg_type, "processes")) {
        const rid = dec.readUInt() catch 0;
        const count = dec.readArrayLen() catch 0;
        try out.print("processes request_id={d} count={d}\n", .{ rid, count });
        for (0..count) |_| {
            dec.skip() catch break;
        }
    } else if (std.mem.eql(u8, msg_type, "stream_opened")) {
        const rid = dec.readUInt() catch 0;
        const sid = dec.readInt() catch 0;
        _ = dec.readString() catch "?";
        const pid = dec.readUInt() catch 0;
        try out.print("stream_opened request_id={d} stream_id={d} process_id={d}\n", .{ rid, sid, pid });
    } else if (std.mem.eql(u8, msg_type, "stream_closed")) {
        const sid = dec.readInt() catch 0;
        const reason = dec.readString() catch "?";
        try out.print("stream_closed stream_id={d} reason={s}\n", .{ sid, reason });
    } else if (std.mem.eql(u8, msg_type, "process_exited")) {
        const pid = dec.readUInt() catch 0;
        const exit_status = dec.readUInt() catch 0;
        try out.print("process_exited process_id={d} exit_status={d}\n", .{ pid, exit_status });
    } else {
        try out.print("{s}\n", .{msg_type});
    }

    try out.flush();
}
