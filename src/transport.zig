const std = @import("std");

pub const StreamId = i32;
pub const control_stream_id: StreamId = 0;
pub const default_max_frame_len: usize = 1024 * 1024;

pub const Frame = struct {
    stream_id: StreamId,
    payload: []const u8,
};

pub const OwnedFrame = struct {
    stream_id: StreamId,
    payload: []u8,

    pub fn deinit(self: *OwnedFrame, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
        self.* = undefined;
    }
};

pub const EncodeError = error{
    FrameTooLarge,
};

pub const DecodeError = error{
    InvalidFrameLength,
    FrameTooLarge,
};

pub fn encodeFrame(allocator: std.mem.Allocator, frame: Frame) (EncodeError || std.mem.Allocator.Error)![]u8 {
    if (frame.payload.len > std.math.maxInt(u32) - @sizeOf(StreamId)) {
        return error.FrameTooLarge;
    }

    const frame_len = @sizeOf(StreamId) + frame.payload.len;
    const total_len = @sizeOf(u32) + frame_len;
    const bytes = try allocator.alloc(u8, total_len);

    std.mem.writeInt(u32, @ptrCast(bytes[0..4].ptr), @intCast(frame_len), .big);
    std.mem.writeInt(StreamId, @ptrCast(bytes[4..8].ptr), frame.stream_id, .big);
    @memcpy(bytes[8..], frame.payload);
    return bytes;
}

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),
    max_frame_len: usize,

    pub fn init(allocator: std.mem.Allocator, max_frame_len: usize) Decoder {
        return .{
            .allocator = allocator,
            .buffer = .empty,
            .max_frame_len = max_frame_len,
        };
    }

    pub fn deinit(self: *Decoder) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn feed(self: *Decoder, chunk: []const u8) std.mem.Allocator.Error!void {
        try self.buffer.appendSlice(self.allocator, chunk);
    }

    pub fn next(self: *Decoder) (DecodeError || std.mem.Allocator.Error)!?OwnedFrame {
        if (self.buffer.items.len < 4) {
            return null;
        }

        const frame_len = std.mem.readInt(u32, @ptrCast(self.buffer.items[0..4].ptr), .big);
        if (frame_len < @sizeOf(StreamId)) {
            return error.InvalidFrameLength;
        }
        if (frame_len > self.max_frame_len) {
            return error.FrameTooLarge;
        }

        const total_len = @sizeOf(u32) + frame_len;
        if (self.buffer.items.len < total_len) {
            return null;
        }

        const stream_id = std.mem.readInt(StreamId, @ptrCast(self.buffer.items[4..8].ptr), .big);
        const payload_len = frame_len - @sizeOf(StreamId);
        const payload = try self.allocator.alloc(u8, payload_len);
        @memcpy(payload, self.buffer.items[8..total_len]);

        const remaining_len = self.buffer.items.len - total_len;
        std.mem.copyForwards(u8, self.buffer.items[0..remaining_len], self.buffer.items[total_len..]);
        self.buffer.shrinkRetainingCapacity(remaining_len);

        return .{
            .stream_id = stream_id,
            .payload = payload,
        };
    }
};

test "decoder handles partial frames" {
    const allocator = std.testing.allocator;
    var decoder = Decoder.init(allocator, default_max_frame_len);
    defer decoder.deinit();

    const encoded = try encodeFrame(allocator, .{
        .stream_id = 42,
        .payload = "hello",
    });
    defer allocator.free(encoded);

    try decoder.feed(encoded[0..3]);
    try std.testing.expect((try decoder.next()) == null);

    try decoder.feed(encoded[3..]);
    var frame = (try decoder.next()).?;
    defer frame.deinit(allocator);

    try std.testing.expectEqual(@as(StreamId, 42), frame.stream_id);
    try std.testing.expectEqualStrings("hello", frame.payload);
    try std.testing.expect((try decoder.next()) == null);
}

test "decoder handles multiple queued frames" {
    const allocator = std.testing.allocator;
    var decoder = Decoder.init(allocator, default_max_frame_len);
    defer decoder.deinit();

    const a = try encodeFrame(allocator, .{
        .stream_id = 1,
        .payload = "a",
    });
    defer allocator.free(a);

    const b = try encodeFrame(allocator, .{
        .stream_id = 2,
        .payload = "second",
    });
    defer allocator.free(b);

    try decoder.feed(a);
    try decoder.feed(b);

    var first = (try decoder.next()).?;
    defer first.deinit(allocator);
    try std.testing.expectEqual(@as(StreamId, 1), first.stream_id);
    try std.testing.expectEqualStrings("a", first.payload);

    var second = (try decoder.next()).?;
    defer second.deinit(allocator);
    try std.testing.expectEqual(@as(StreamId, 2), second.stream_id);
    try std.testing.expectEqualStrings("second", second.payload);
}

test "decoder rejects oversized frames" {
    const allocator = std.testing.allocator;
    var decoder = Decoder.init(allocator, 8);
    defer decoder.deinit();

    const encoded = try encodeFrame(allocator, .{
        .stream_id = 7,
        .payload = "payload-too-big",
    });
    defer allocator.free(encoded);

    try decoder.feed(encoded);
    try std.testing.expectError(error.FrameTooLarge, decoder.next());
}
