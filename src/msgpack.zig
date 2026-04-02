const std = @import("std");

pub const DecodeError = error{
    UnexpectedEof,
    InvalidType,
    Unsupported,
    Overflow,
    TrailingBytes,
};

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) Encoder {
        return .{
            .allocator = allocator,
            .buffer = .empty,
        };
    }

    pub fn deinit(self: *Encoder) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn toOwnedSlice(self: *Encoder) std.mem.Allocator.Error![]u8 {
        return self.buffer.toOwnedSlice(self.allocator);
    }

    pub fn writeNil(self: *Encoder) std.mem.Allocator.Error!void {
        try self.buffer.append(self.allocator, 0xc0);
    }

    pub fn writeBool(self: *Encoder, value: bool) std.mem.Allocator.Error!void {
        try self.buffer.append(self.allocator, if (value) 0xc3 else 0xc2);
    }

    pub fn writeUInt(self: *Encoder, value: u64) std.mem.Allocator.Error!void {
        if (value <= 0x7f) {
            try self.buffer.append(self.allocator, @intCast(value));
            return;
        }

        if (value <= std.math.maxInt(u8)) {
            try self.buffer.append(self.allocator, 0xcc);
            try self.buffer.append(self.allocator, @intCast(value));
            return;
        }

        if (value <= std.math.maxInt(u16)) {
            try self.buffer.append(self.allocator, 0xcd);
            try appendInt(u16, self, @intCast(value));
            return;
        }

        if (value <= std.math.maxInt(u32)) {
            try self.buffer.append(self.allocator, 0xce);
            try appendInt(u32, self, @intCast(value));
            return;
        }

        try self.buffer.append(self.allocator, 0xcf);
        try appendInt(u64, self, value);
    }

    pub fn writeInt(self: *Encoder, value: i64) std.mem.Allocator.Error!void {
        if (value >= 0) {
            try self.writeUInt(@intCast(value));
            return;
        }

        if (value >= -32) {
            try self.buffer.append(self.allocator, @bitCast(@as(i8, @intCast(value))));
            return;
        }

        if (value >= std.math.minInt(i8)) {
            try self.buffer.append(self.allocator, 0xd0);
            try self.buffer.append(self.allocator, @bitCast(@as(i8, @intCast(value))));
            return;
        }

        if (value >= std.math.minInt(i16)) {
            try self.buffer.append(self.allocator, 0xd1);
            try appendInt(i16, self, @intCast(value));
            return;
        }

        if (value >= std.math.minInt(i32)) {
            try self.buffer.append(self.allocator, 0xd2);
            try appendInt(i32, self, @intCast(value));
            return;
        }

        try self.buffer.append(self.allocator, 0xd3);
        try appendInt(i64, self, value);
    }

    pub fn writeArrayLen(self: *Encoder, len: usize) std.mem.Allocator.Error!void {
        if (len <= 0x0f) {
            try self.buffer.append(self.allocator, 0x90 | @as(u8, @intCast(len)));
            return;
        }

        if (len <= std.math.maxInt(u16)) {
            try self.buffer.append(self.allocator, 0xdc);
            try appendInt(u16, self, @intCast(len));
            return;
        }

        try self.buffer.append(self.allocator, 0xdd);
        try appendInt(u32, self, @intCast(len));
    }

    pub fn writeMapLen(self: *Encoder, len: usize) std.mem.Allocator.Error!void {
        if (len <= 0x0f) {
            try self.buffer.append(self.allocator, 0x80 | @as(u8, @intCast(len)));
            return;
        }

        if (len <= std.math.maxInt(u16)) {
            try self.buffer.append(self.allocator, 0xde);
            try appendInt(u16, self, @intCast(len));
            return;
        }

        try self.buffer.append(self.allocator, 0xdf);
        try appendInt(u32, self, @intCast(len));
    }

    pub fn writeString(self: *Encoder, value: []const u8) std.mem.Allocator.Error!void {
        if (value.len <= 31) {
            try self.buffer.append(self.allocator, 0xa0 | @as(u8, @intCast(value.len)));
        } else if (value.len <= std.math.maxInt(u8)) {
            try self.buffer.append(self.allocator, 0xd9);
            try self.buffer.append(self.allocator, @intCast(value.len));
        } else if (value.len <= std.math.maxInt(u16)) {
            try self.buffer.append(self.allocator, 0xda);
            try appendInt(u16, self, @intCast(value.len));
        } else {
            try self.buffer.append(self.allocator, 0xdb);
            try appendInt(u32, self, @intCast(value.len));
        }

        try self.buffer.appendSlice(self.allocator, value);
    }

    pub fn writeBinary(self: *Encoder, value: []const u8) std.mem.Allocator.Error!void {
        if (value.len <= std.math.maxInt(u8)) {
            try self.buffer.append(self.allocator, 0xc4);
            try self.buffer.append(self.allocator, @intCast(value.len));
        } else if (value.len <= std.math.maxInt(u16)) {
            try self.buffer.append(self.allocator, 0xc5);
            try appendInt(u16, self, @intCast(value.len));
        } else {
            try self.buffer.append(self.allocator, 0xc6);
            try appendInt(u32, self, @intCast(value.len));
        }

        try self.buffer.appendSlice(self.allocator, value);
    }
};

pub const Decoder = struct {
    input: []const u8,
    index: usize = 0,

    pub fn init(input: []const u8) Decoder {
        return .{
            .input = input,
        };
    }

    pub fn isDone(self: Decoder) bool {
        return self.index == self.input.len;
    }

    pub fn ensureDone(self: Decoder) DecodeError!void {
        if (!self.isDone()) {
            return error.TrailingBytes;
        }
    }

    pub fn readNil(self: *Decoder) DecodeError!void {
        const marker = try self.readByte();
        if (marker != 0xc0) {
            return error.InvalidType;
        }
    }

    pub fn readBool(self: *Decoder) DecodeError!bool {
        return switch (try self.readByte()) {
            0xc2 => false,
            0xc3 => true,
            else => error.InvalidType,
        };
    }

    pub fn readUInt(self: *Decoder) DecodeError!u64 {
        const marker = try self.peekByte();
        if (marker <= 0x7f) {
            _ = try self.readByte();
            return marker;
        }

        switch (marker) {
            0xcc => {
                _ = try self.readByte();
                return try self.readSizedInt(u8);
            },
            0xcd => {
                _ = try self.readByte();
                return try self.readSizedInt(u16);
            },
            0xce => {
                _ = try self.readByte();
                return try self.readSizedInt(u32);
            },
            0xcf => {
                _ = try self.readByte();
                return try self.readSizedInt(u64);
            },
            else => return error.InvalidType,
        }
    }

    pub fn readInt(self: *Decoder) DecodeError!i64 {
        const marker = try self.peekByte();
        if (marker <= 0x7f) {
            _ = try self.readByte();
            return marker;
        }
        if (marker >= 0xe0) {
            _ = try self.readByte();
            return @as(i8, @bitCast(marker));
        }

        switch (marker) {
            0xcc => return std.math.cast(i64, try self.readUIntAfterMarker()) orelse error.Overflow,
            0xcd => return std.math.cast(i64, try self.readUIntAfterMarker()) orelse error.Overflow,
            0xce => return std.math.cast(i64, try self.readUIntAfterMarker()) orelse error.Overflow,
            0xcf => return std.math.cast(i64, try self.readUIntAfterMarker()) orelse error.Overflow,
            0xd0 => {
                _ = try self.readByte();
                return try self.readSizedInt(i8);
            },
            0xd1 => {
                _ = try self.readByte();
                return try self.readSizedInt(i16);
            },
            0xd2 => {
                _ = try self.readByte();
                return try self.readSizedInt(i32);
            },
            0xd3 => {
                _ = try self.readByte();
                return try self.readSizedInt(i64);
            },
            else => return error.InvalidType,
        }
    }

    pub fn readArrayLen(self: *Decoder) DecodeError!usize {
        const marker = try self.peekByte();
        if ((marker & 0xf0) == 0x90) {
            _ = try self.readByte();
            return marker & 0x0f;
        }

        switch (marker) {
            0xdc => {
                _ = try self.readByte();
                return try self.readSizedInt(u16);
            },
            0xdd => {
                _ = try self.readByte();
                return try self.readSizedInt(u32);
            },
            else => return error.InvalidType,
        }
    }

    pub fn readMapLen(self: *Decoder) DecodeError!usize {
        const marker = try self.peekByte();
        if ((marker & 0xf0) == 0x80) {
            _ = try self.readByte();
            return marker & 0x0f;
        }

        switch (marker) {
            0xde => {
                _ = try self.readByte();
                return try self.readSizedInt(u16);
            },
            0xdf => {
                _ = try self.readByte();
                return try self.readSizedInt(u32);
            },
            else => return error.InvalidType,
        }
    }

    pub fn readString(self: *Decoder) DecodeError![]const u8 {
        const len = try self.readStringLen();
        return try self.readBytes(len);
    }

    pub fn readBinary(self: *Decoder) DecodeError![]const u8 {
        const marker = try self.readByte();
        const len = switch (marker) {
            0xc4 => try self.readSizedInt(u8),
            0xc5 => try self.readSizedInt(u16),
            0xc6 => try self.readSizedInt(u32),
            else => return error.InvalidType,
        };
        return try self.readBytes(len);
    }

    pub fn skip(self: *Decoder) DecodeError!void {
        const marker = try self.peekByte();
        if (marker <= 0x7f or marker >= 0xe0) {
            _ = try self.readByte();
            return;
        }

        if ((marker & 0xf0) == 0x80) {
            const len = try self.readMapLen();
            for (0..len) |_| {
                try self.skip();
                try self.skip();
            }
            return;
        }

        if ((marker & 0xf0) == 0x90) {
            const len = try self.readArrayLen();
            for (0..len) |_| {
                try self.skip();
            }
            return;
        }

        if ((marker & 0xe0) == 0xa0) {
            _ = try self.readString();
            return;
        }

        switch (marker) {
            0xc0 => try self.readNil(),
            0xc2, 0xc3 => _ = try self.readBool(),
            0xc4, 0xc5, 0xc6 => _ = try self.readBinary(),
            0xcc, 0xcd, 0xce, 0xcf => _ = try self.readUInt(),
            0xd0, 0xd1, 0xd2, 0xd3 => _ = try self.readInt(),
            0xd9, 0xda, 0xdb => _ = try self.readString(),
            0xdc, 0xdd => {
                const len = try self.readArrayLen();
                for (0..len) |_| {
                    try self.skip();
                }
            },
            0xde, 0xdf => {
                const len = try self.readMapLen();
                for (0..len) |_| {
                    try self.skip();
                    try self.skip();
                }
            },
            else => return error.Unsupported,
        }
    }

    fn readUIntAfterMarker(self: *Decoder) DecodeError!u64 {
        _ = try self.readByte();
        return switch (self.input[self.index - 1]) {
            0xcc => try self.readSizedInt(u8),
            0xcd => try self.readSizedInt(u16),
            0xce => try self.readSizedInt(u32),
            0xcf => try self.readSizedInt(u64),
            else => unreachable,
        };
    }

    fn readStringLen(self: *Decoder) DecodeError!usize {
        const marker = try self.peekByte();
        if ((marker & 0xe0) == 0xa0) {
            _ = try self.readByte();
            return marker & 0x1f;
        }

        switch (marker) {
            0xd9 => {
                _ = try self.readByte();
                return try self.readSizedInt(u8);
            },
            0xda => {
                _ = try self.readByte();
                return try self.readSizedInt(u16);
            },
            0xdb => {
                _ = try self.readByte();
                return try self.readSizedInt(u32);
            },
            else => return error.InvalidType,
        }
    }

    fn readByte(self: *Decoder) DecodeError!u8 {
        if (self.index >= self.input.len) {
            return error.UnexpectedEof;
        }

        const byte = self.input[self.index];
        self.index += 1;
        return byte;
    }

    pub fn peekByte(self: *Decoder) DecodeError!u8 {
        if (self.index >= self.input.len) {
            return error.UnexpectedEof;
        }

        return self.input[self.index];
    }

    fn readBytes(self: *Decoder, len: usize) DecodeError![]const u8 {
        if (self.index + len > self.input.len) {
            return error.UnexpectedEof;
        }

        const bytes = self.input[self.index .. self.index + len];
        self.index += len;
        return bytes;
    }

    fn readSizedInt(self: *Decoder, comptime T: type) DecodeError!T {
        const len = @sizeOf(T);
        const bytes = try self.readBytes(len);
        return std.mem.readInt(T, @ptrCast(bytes.ptr), .big);
    }
};

fn appendInt(comptime T: type, encoder: *Encoder, value: T) std.mem.Allocator.Error!void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .big);
    try encoder.buffer.appendSlice(encoder.allocator, &buf);
}

test "encoder and decoder roundtrip simple values" {
    const allocator = std.testing.allocator;
    var encoder = Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.writeArrayLen(4);
    try encoder.writeString("hello");
    try encoder.writeInt(-5);
    try encoder.writeUInt(42);
    try encoder.writeBool(true);

    const bytes = try encoder.toOwnedSlice();
    defer allocator.free(bytes);

    var decoder = Decoder.init(bytes);
    try std.testing.expectEqual(@as(usize, 4), try decoder.readArrayLen());
    try std.testing.expectEqualStrings("hello", try decoder.readString());
    try std.testing.expectEqual(@as(i64, -5), try decoder.readInt());
    try std.testing.expectEqual(@as(u64, 42), try decoder.readUInt());
    try std.testing.expectEqual(true, try decoder.readBool());
    try decoder.ensureDone();
}

test "skip walks nested structures" {
    const allocator = std.testing.allocator;
    var encoder = Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.writeArrayLen(2);
    try encoder.writeMapLen(1);
    try encoder.writeString("key");
    try encoder.writeArrayLen(2);
    try encoder.writeInt(1);
    try encoder.writeInt(2);
    try encoder.writeString("tail");

    const bytes = try encoder.toOwnedSlice();
    defer allocator.free(bytes);

    var decoder = Decoder.init(bytes);
    try std.testing.expectEqual(@as(usize, 2), try decoder.readArrayLen());
    try decoder.skip();
    try std.testing.expectEqualStrings("tail", try decoder.readString());
    try decoder.ensureDone();
}
