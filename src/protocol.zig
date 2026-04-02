const std = @import("std");
const msgpack = @import("msgpack.zig");
const transport = @import("transport.zig");

pub const protocol_version: u64 = 1;
pub const server_name = "envoy";

pub const Scalar = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    string: []const u8,
};

pub const StreamKind = enum {
    session_io,

    pub fn fromString(value: []const u8) ?StreamKind {
        if (std.mem.eql(u8, value, "session_io")) {
            return .session_io;
        }
        return null;
    }

    pub fn asString(self: StreamKind) []const u8 {
        return switch (self) {
            .session_io => "session_io",
        };
    }
};

pub const SessionSummary = struct {
    id: u64,
    attached_stream: ?transport.StreamId,
    running: bool,
    exit_status: ?u32,
    tty_name: []const u8,
    cwd: ?[]const u8,
    command: []const []const u8,
};

pub const ControlMessage = union(enum) {
    hello: struct {
        client_name: []const u8,
    },
    hello_ok: struct {
        server_name: []const u8,
        protocol_version: u64,
    },
    ping: struct {
        request_id: u64,
    },
    pong: struct {
        request_id: u64,
    },
    shutdown: struct {
        request_id: u64,
    },
    ok: struct {
        request_id: u64,
        message: []const u8,
    },
    failure: struct {
        request_id: ?u64,
        message: []const u8,
    },
    load_chunk: struct {
        request_id: u64,
        name: []const u8,
        source: []const u8,
    },
    lua_call: struct {
        request_id: u64,
        function_name: []const u8,
        args: []const Scalar,
    },
    lua_result: struct {
        request_id: u64,
        value: Scalar,
    },
    list_sessions: struct {
        request_id: u64,
    },
    sessions: struct {
        request_id: u64,
        sessions: []const SessionSummary,
    },
    create_session: struct {
        request_id: u64,
        cwd: ?[]const u8,
        argv: []const []const u8,
    },
    session_created: struct {
        request_id: u64,
        session_id: u64,
    },
    resize_session: struct {
        request_id: u64,
        session_id: u64,
        rows: u16,
        cols: u16,
    },
    open_stream: struct {
        request_id: u64,
        stream_id: transport.StreamId,
        kind: StreamKind,
        session_id: u64,
        replay_bytes: u32,
    },
    stream_opened: struct {
        request_id: u64,
        stream_id: transport.StreamId,
        kind: StreamKind,
        session_id: u64,
    },
    close_stream: struct {
        request_id: u64,
        stream_id: transport.StreamId,
    },
    stream_closed: struct {
        stream_id: transport.StreamId,
        reason: []const u8,
    },
    session_exited: struct {
        session_id: u64,
        exit_status: u32,
    },
};

pub const DecodeError = msgpack.DecodeError || std.mem.Allocator.Error || error{
    InvalidMessage,
    UnknownMessageType,
    InvalidStreamId,
    UnsupportedStreamKind,
};

pub fn encode(allocator: std.mem.Allocator, message: ControlMessage) std.mem.Allocator.Error![]u8 {
    var encoder = msgpack.Encoder.init(allocator);
    errdefer encoder.deinit();

    switch (message) {
        .hello => |payload| {
            try encoder.writeArrayLen(2);
            try encoder.writeString("hello");
            try encoder.writeString(payload.client_name);
        },
        .hello_ok => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("hello_ok");
            try encoder.writeString(payload.server_name);
            try encoder.writeUInt(payload.protocol_version);
        },
        .ping => |payload| {
            try encoder.writeArrayLen(2);
            try encoder.writeString("ping");
            try encoder.writeUInt(payload.request_id);
        },
        .pong => |payload| {
            try encoder.writeArrayLen(2);
            try encoder.writeString("pong");
            try encoder.writeUInt(payload.request_id);
        },
        .shutdown => |payload| {
            try encoder.writeArrayLen(2);
            try encoder.writeString("shutdown");
            try encoder.writeUInt(payload.request_id);
        },
        .ok => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("ok");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeString(payload.message);
        },
        .failure => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("error");
            if (payload.request_id) |request_id| {
                try encoder.writeUInt(request_id);
            } else {
                try encoder.writeNil();
            }
            try encoder.writeString(payload.message);
        },
        .load_chunk => |payload| {
            try encoder.writeArrayLen(4);
            try encoder.writeString("load_chunk");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeString(payload.name);
            try encoder.writeString(payload.source);
        },
        .lua_call => |payload| {
            try encoder.writeArrayLen(4);
            try encoder.writeString("lua_call");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeString(payload.function_name);
            try encodeScalarArray(&encoder, payload.args);
        },
        .lua_result => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("lua_result");
            try encoder.writeUInt(payload.request_id);
            try encodeScalar(&encoder, payload.value);
        },
        .list_sessions => |payload| {
            try encoder.writeArrayLen(2);
            try encoder.writeString("list_sessions");
            try encoder.writeUInt(payload.request_id);
        },
        .sessions => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("sessions");
            try encoder.writeUInt(payload.request_id);
            try encodeSessionArray(&encoder, payload.sessions);
        },
        .create_session => |payload| {
            try encoder.writeArrayLen(4);
            try encoder.writeString("create_session");
            try encoder.writeUInt(payload.request_id);
            if (payload.cwd) |cwd| {
                try encoder.writeString(cwd);
            } else {
                try encoder.writeNil();
            }
            try encodeStringArray(&encoder, payload.argv);
        },
        .session_created => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("session_created");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeUInt(payload.session_id);
        },
        .resize_session => |payload| {
            try encoder.writeArrayLen(5);
            try encoder.writeString("resize_session");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeUInt(payload.session_id);
            try encoder.writeUInt(payload.rows);
            try encoder.writeUInt(payload.cols);
        },
        .open_stream => |payload| {
            try encoder.writeArrayLen(6);
            try encoder.writeString("open_stream");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeInt(payload.stream_id);
            try encoder.writeString(payload.kind.asString());
            try encoder.writeUInt(payload.session_id);
            try encoder.writeUInt(payload.replay_bytes);
        },
        .stream_opened => |payload| {
            try encoder.writeArrayLen(5);
            try encoder.writeString("stream_opened");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeInt(payload.stream_id);
            try encoder.writeString(payload.kind.asString());
            try encoder.writeUInt(payload.session_id);
        },
        .close_stream => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("close_stream");
            try encoder.writeUInt(payload.request_id);
            try encoder.writeInt(payload.stream_id);
        },
        .stream_closed => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("stream_closed");
            try encoder.writeInt(payload.stream_id);
            try encoder.writeString(payload.reason);
        },
        .session_exited => |payload| {
            try encoder.writeArrayLen(3);
            try encoder.writeString("session_exited");
            try encoder.writeUInt(payload.session_id);
            try encoder.writeUInt(payload.exit_status);
        },
    }

    return encoder.toOwnedSlice();
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!ControlMessage {
    var decoder = msgpack.Decoder.init(bytes);
    const array_len = try decoder.readArrayLen();
    const message_type = try decoder.readString();

    const message: ControlMessage = if (std.mem.eql(u8, message_type, "hello")) blk: {
        try expectArrayLen(array_len, 2);
        break :blk .{ .hello = .{
            .client_name = try decoder.readString(),
        } };
    } else if (std.mem.eql(u8, message_type, "hello_ok")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .hello_ok = .{
            .server_name = try decoder.readString(),
            .protocol_version = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "ping")) blk: {
        try expectArrayLen(array_len, 2);
        break :blk .{ .ping = .{
            .request_id = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "pong")) blk: {
        try expectArrayLen(array_len, 2);
        break :blk .{ .pong = .{
            .request_id = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "shutdown")) blk: {
        try expectArrayLen(array_len, 2);
        break :blk .{ .shutdown = .{
            .request_id = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "ok")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .ok = .{
            .request_id = try decoder.readUInt(),
            .message = try decoder.readString(),
        } };
    } else if (std.mem.eql(u8, message_type, "error")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .failure = .{
            .request_id = try decodeOptionalUInt(&decoder),
            .message = try decoder.readString(),
        } };
    } else if (std.mem.eql(u8, message_type, "load_chunk")) blk: {
        try expectArrayLen(array_len, 4);
        break :blk .{ .load_chunk = .{
            .request_id = try decoder.readUInt(),
            .name = try decoder.readString(),
            .source = try decoder.readString(),
        } };
    } else if (std.mem.eql(u8, message_type, "lua_call")) blk: {
        try expectArrayLen(array_len, 4);
        break :blk .{ .lua_call = .{
            .request_id = try decoder.readUInt(),
            .function_name = try decoder.readString(),
            .args = try decodeScalarArray(allocator, &decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "lua_result")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .lua_result = .{
            .request_id = try decoder.readUInt(),
            .value = try decodeScalar(&decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "list_sessions")) blk: {
        try expectArrayLen(array_len, 2);
        break :blk .{ .list_sessions = .{
            .request_id = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "sessions")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .sessions = .{
            .request_id = try decoder.readUInt(),
            .sessions = try decodeSessionArray(allocator, &decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "create_session")) blk: {
        try expectArrayLen(array_len, 4);
        break :blk .{ .create_session = .{
            .request_id = try decoder.readUInt(),
            .cwd = try decodeOptionalString(&decoder),
            .argv = try decodeStringArray(allocator, &decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "session_created")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .session_created = .{
            .request_id = try decoder.readUInt(),
            .session_id = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "resize_session")) blk: {
        try expectArrayLen(array_len, 5);
        break :blk .{ .resize_session = .{
            .request_id = try decoder.readUInt(),
            .session_id = try decoder.readUInt(),
            .rows = try decodeU16(&decoder),
            .cols = try decodeU16(&decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "open_stream")) blk: {
        try expectArrayLen(array_len, 6);
        break :blk .{ .open_stream = .{
            .request_id = try decoder.readUInt(),
            .stream_id = try decodeStreamId(&decoder),
            .kind = try decodeStreamKind(&decoder),
            .session_id = try decoder.readUInt(),
            .replay_bytes = try decodeU32(&decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "stream_opened")) blk: {
        try expectArrayLen(array_len, 5);
        break :blk .{ .stream_opened = .{
            .request_id = try decoder.readUInt(),
            .stream_id = try decodeStreamId(&decoder),
            .kind = try decodeStreamKind(&decoder),
            .session_id = try decoder.readUInt(),
        } };
    } else if (std.mem.eql(u8, message_type, "close_stream")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .close_stream = .{
            .request_id = try decoder.readUInt(),
            .stream_id = try decodeStreamId(&decoder),
        } };
    } else if (std.mem.eql(u8, message_type, "stream_closed")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .stream_closed = .{
            .stream_id = try decodeStreamId(&decoder),
            .reason = try decoder.readString(),
        } };
    } else if (std.mem.eql(u8, message_type, "session_exited")) blk: {
        try expectArrayLen(array_len, 3);
        break :blk .{ .session_exited = .{
            .session_id = try decoder.readUInt(),
            .exit_status = try decodeU32(&decoder),
        } };
    } else {
        return error.UnknownMessageType;
    };

    try decoder.ensureDone();
    return message;
}

fn expectArrayLen(got: usize, want: usize) DecodeError!void {
    if (got != want) {
        return error.InvalidMessage;
    }
}

fn encodeScalar(encoder: *msgpack.Encoder, value: Scalar) std.mem.Allocator.Error!void {
    switch (value) {
        .nil => try encoder.writeNil(),
        .boolean => |flag| try encoder.writeBool(flag),
        .integer => |number| try encoder.writeInt(number),
        .string => |text| try encoder.writeString(text),
    }
}

fn decodeScalar(decoder: *msgpack.Decoder) DecodeError!Scalar {
    const marker = try decoder.peekByte();
    if (marker == 0xc0) {
        try decoder.readNil();
        return .{ .nil = {} };
    }
    if (marker == 0xc2 or marker == 0xc3) {
        return .{ .boolean = try decoder.readBool() };
    }
    if ((marker & 0xe0) == 0xa0 or marker == 0xd9 or marker == 0xda or marker == 0xdb) {
        return .{ .string = try decoder.readString() };
    }

    return .{ .integer = try decoder.readInt() };
}

fn encodeScalarArray(encoder: *msgpack.Encoder, values: []const Scalar) std.mem.Allocator.Error!void {
    try encoder.writeArrayLen(values.len);
    for (values) |value| {
        try encodeScalar(encoder, value);
    }
}

fn decodeScalarArray(allocator: std.mem.Allocator, decoder: *msgpack.Decoder) (DecodeError || std.mem.Allocator.Error)![]Scalar {
    const len = try decoder.readArrayLen();
    const values = try allocator.alloc(Scalar, len);
    for (values) |*value| {
        value.* = try decodeScalar(decoder);
    }
    return values;
}

fn encodeStringArray(encoder: *msgpack.Encoder, values: []const []const u8) std.mem.Allocator.Error!void {
    try encoder.writeArrayLen(values.len);
    for (values) |value| {
        try encoder.writeString(value);
    }
}

fn decodeStringArray(allocator: std.mem.Allocator, decoder: *msgpack.Decoder) (DecodeError || std.mem.Allocator.Error)![]const []const u8 {
    const len = try decoder.readArrayLen();
    const values = try allocator.alloc([]const u8, len);
    for (values) |*value| {
        value.* = try decoder.readString();
    }
    return values;
}

fn encodeSessionArray(encoder: *msgpack.Encoder, sessions: []const SessionSummary) std.mem.Allocator.Error!void {
    try encoder.writeArrayLen(sessions.len);
    for (sessions) |session| {
        try encoder.writeArrayLen(7);
        try encoder.writeUInt(session.id);
        if (session.attached_stream) |stream_id| {
            try encoder.writeInt(stream_id);
        } else {
            try encoder.writeNil();
        }
        try encoder.writeBool(session.running);
        if (session.exit_status) |exit_status| {
            try encoder.writeUInt(exit_status);
        } else {
            try encoder.writeNil();
        }
        try encoder.writeString(session.tty_name);
        if (session.cwd) |cwd| {
            try encoder.writeString(cwd);
        } else {
            try encoder.writeNil();
        }
        try encodeStringArray(encoder, session.command);
    }
}

fn decodeSessionArray(allocator: std.mem.Allocator, decoder: *msgpack.Decoder) (DecodeError || std.mem.Allocator.Error)![]SessionSummary {
    const len = try decoder.readArrayLen();
    const sessions = try allocator.alloc(SessionSummary, len);
    for (sessions) |*session| {
        try expectArrayLen(try decoder.readArrayLen(), 7);
        session.* = .{
            .id = try decoder.readUInt(),
            .attached_stream = try decodeOptionalStreamId(decoder),
            .running = try decoder.readBool(),
            .exit_status = try decodeOptionalU32(decoder),
            .tty_name = try decoder.readString(),
            .cwd = try decodeOptionalString(decoder),
            .command = try decodeStringArray(allocator, decoder),
        };
    }
    return sessions;
}

fn decodeOptionalUInt(decoder: *msgpack.Decoder) DecodeError!?u64 {
    const marker = try decoder.peekByte();
    if (marker == 0xc0) {
        try decoder.readNil();
        return null;
    }
    return try decoder.readUInt();
}

fn decodeOptionalU32(decoder: *msgpack.Decoder) DecodeError!?u32 {
    const value = try decodeOptionalUInt(decoder);
    return if (value) |actual|
        std.math.cast(u32, actual) orelse error.InvalidMessage
    else
        null;
}

fn decodeOptionalString(decoder: *msgpack.Decoder) DecodeError!?[]const u8 {
    const marker = try decoder.peekByte();
    if (marker == 0xc0) {
        try decoder.readNil();
        return null;
    }
    return try decoder.readString();
}

fn decodeStreamId(decoder: *msgpack.Decoder) DecodeError!transport.StreamId {
    const value = try decoder.readInt();
    return std.math.cast(transport.StreamId, value) orelse error.InvalidStreamId;
}

fn decodeOptionalStreamId(decoder: *msgpack.Decoder) DecodeError!?transport.StreamId {
    const marker = try decoder.peekByte();
    if (marker == 0xc0) {
        try decoder.readNil();
        return null;
    }
    return try decodeStreamId(decoder);
}

fn decodeStreamKind(decoder: *msgpack.Decoder) DecodeError!StreamKind {
    const kind = try decoder.readString();
    return StreamKind.fromString(kind) orelse error.UnsupportedStreamKind;
}

fn decodeU16(decoder: *msgpack.Decoder) DecodeError!u16 {
    const value = try decoder.readUInt();
    return std.math.cast(u16, value) orelse error.InvalidMessage;
}

fn decodeU32(decoder: *msgpack.Decoder) DecodeError!u32 {
    const value = try decoder.readUInt();
    return std.math.cast(u32, value) orelse error.InvalidMessage;
}

test "control messages roundtrip" {
    const allocator = std.testing.allocator;
    const args = [_]Scalar{
        .{ .string = "hello" },
        .{ .integer = 42 },
        .{ .boolean = true },
    };

    const encoded = try encode(allocator, .{ .lua_call = .{
        .request_id = 9,
        .function_name = "handler",
        .args = &args,
    } });
    defer allocator.free(encoded);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const decoded = try decode(arena.allocator(), encoded);

    switch (decoded) {
        .lua_call => |payload| {
            try std.testing.expectEqual(@as(u64, 9), payload.request_id);
            try std.testing.expectEqualStrings("handler", payload.function_name);
            try std.testing.expectEqual(@as(usize, 3), payload.args.len);
        },
        else => return error.UnexpectedResult,
    }
}

test "invalid control payload is rejected" {
    const allocator = std.testing.allocator;
    var encoder = msgpack.Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.writeArrayLen(1);
    try encoder.writeString("hello");
    const encoded = try encoder.toOwnedSlice();
    defer allocator.free(encoded);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidMessage, decode(arena.allocator(), encoded));
}
