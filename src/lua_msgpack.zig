const std = @import("std");
const lua = @import("lua.zig");
const msgpack = @import("msgpack.zig");

pub const Error = msgpack.DecodeError || std.mem.Allocator.Error || error{
    UnsupportedLuaType,
    NestingTooDeep,
};

const max_nesting: usize = 64;

pub fn pushMsgpackValue(state: *lua.State, decoder: *msgpack.Decoder) Error!void {
    return pushMsgpackValueDepth(state, decoder, 0);
}

fn pushMsgpackValueDepth(state: *lua.State, decoder: *msgpack.Decoder, depth: usize) Error!void {
    if (depth > max_nesting) return error.NestingTooDeep;

    const marker = try decoder.peekByte();

    if (marker == 0xc0) {
        try decoder.readNil();
        lua.pushNil(state);
        return;
    }

    if (marker == 0xc2 or marker == 0xc3) {
        lua.pushBoolean(state, try decoder.readBool());
        return;
    }

    if (marker <= 0x7f or (marker >= 0xcc and marker <= 0xcf) or
        (marker >= 0xd0 and marker <= 0xd3) or marker >= 0xe0)
    {
        lua.pushInteger(state, try decoder.readInt());
        return;
    }

    if ((marker & 0xe0) == 0xa0 or marker == 0xd9 or marker == 0xda or marker == 0xdb) {
        const str = try decoder.readString();
        lua.pushString(state, str);
        return;
    }

    if (marker == 0xc4 or marker == 0xc5 or marker == 0xc6) {
        const bin = try decoder.readBinary();
        lua.pushString(state, bin);
        return;
    }

    if ((marker & 0xf0) == 0x90 or marker == 0xdc or marker == 0xdd) {
        const len = try decoder.readArrayLen();
        lua.createTable(state, @intCast(len), 0);
        for (1..len + 1) |i| {
            try pushMsgpackValueDepth(state, decoder, depth + 1);
            lua.rawSetIndex(state, -2, @intCast(i));
        }
        return;
    }

    if ((marker & 0xf0) == 0x80 or marker == 0xde or marker == 0xdf) {
        const len = try decoder.readMapLen();
        lua.createTable(state, 0, @intCast(len));
        for (0..len) |_| {
            try pushMsgpackValueDepth(state, decoder, depth + 1);
            try pushMsgpackValueDepth(state, decoder, depth + 1);
            lua.setTable(state, -3);
        }
        return;
    }

    return error.Unsupported;
}

pub fn encodeLuaValue(state: *lua.State, index: c_int, encoder: *msgpack.Encoder) Error!void {
    return encodeLuaValueDepth(state, index, encoder, 0);
}

fn encodeLuaValueDepth(state: *lua.State, index: c_int, encoder: *msgpack.Encoder, depth: usize) Error!void {
    if (depth > max_nesting) return error.NestingTooDeep;

    const abs_idx = lua.absIndex(state, index);

    switch (lua.typeOf(state, abs_idx)) {
        .nil => try encoder.writeNil(),
        .boolean => try encoder.writeBool(lua.toBoolean(state, abs_idx)),
        .number => {
            if (lua.isInteger(state, abs_idx)) {
                try encoder.writeInt(lua.toInteger(state, abs_idx));
            } else {
                const n = lua.toNumber(state, abs_idx);
                const as_int: i64 = @intFromFloat(n);
                if (@as(f64, @floatFromInt(as_int)) == n) {
                    try encoder.writeInt(as_int);
                } else {
                    return error.UnsupportedLuaType;
                }
            }
        },
        .string => {
            const str = lua.toString(state, abs_idx) orelse "";
            try encoder.writeString(str);
        },
        .table => try encodeTable(state, abs_idx, encoder, depth),
        else => return error.UnsupportedLuaType,
    }
}

fn encodeTable(state: *lua.State, idx: c_int, encoder: *msgpack.Encoder, depth: usize) Error!void {
    const abs_idx = lua.absIndex(state, idx);
    const arr_len = lua.rawLen(state, abs_idx);

    if (arr_len > 0 or isEmptyTable(state, abs_idx)) {
        try encoder.writeArrayLen(arr_len);
        for (1..arr_len + 1) |i| {
            _ = lua.rawGetIndex(state, abs_idx, @intCast(i));
            defer lua.pop(state, 1);
            try encodeLuaValueDepth(state, -1, encoder, depth + 1);
        }
    } else {
        const map_len = countTableKeys(state, abs_idx);
        try encoder.writeMapLen(map_len);
        lua.pushNil(state);
        while (lua.next(state, abs_idx)) {
            // stack: key at -2, value at -1
            try encodeLuaValueDepth(state, -2, encoder, depth + 1);
            try encodeLuaValueDepth(state, -1, encoder, depth + 1);
            lua.pop(state, 1);
        }
    }
}

fn isEmptyTable(state: *lua.State, idx: c_int) bool {
    lua.pushNil(state);
    if (lua.next(state, idx)) {
        lua.pop(state, 2);
        return false;
    }
    return true;
}

fn countTableKeys(state: *lua.State, idx: c_int) usize {
    var count: usize = 0;
    lua.pushNil(state);
    while (lua.next(state, idx)) {
        count += 1;
        lua.pop(state, 1);
    }
    return count;
}

test "pushMsgpackValue decodes array to Lua table" {
    const allocator = std.testing.allocator;
    var encoder = msgpack.Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.writeArrayLen(3);
    try encoder.writeString("hello");
    try encoder.writeInt(42);
    try encoder.writeBool(true);

    const bytes = try encoder.toOwnedSlice();
    defer allocator.free(bytes);

    var state_alloc = allocator;
    const state = try lua.newState(&state_alloc, 0);
    defer lua.close(state);

    var decoder = msgpack.Decoder.init(bytes);
    try pushMsgpackValue(state, &decoder);

    try std.testing.expect(lua.isTable(state, -1));
    _ = lua.rawGetIndex(state, -1, 1);
    try std.testing.expectEqualStrings("hello", lua.toString(state, -1) orelse "");
    lua.pop(state, 1);

    _ = lua.rawGetIndex(state, -1, 2);
    try std.testing.expectEqual(@as(i64, 42), lua.toInteger(state, -1));
    lua.pop(state, 1);

    _ = lua.rawGetIndex(state, -1, 3);
    try std.testing.expect(lua.toBoolean(state, -1));
    lua.pop(state, 2);
}

test "encodeLuaValue roundtrips through msgpack" {
    const allocator = std.testing.allocator;
    var state_alloc = allocator;
    const state = try lua.newState(&state_alloc, 0);
    defer lua.close(state);

    lua.createTable(state, 3, 0);
    lua.pushString(state, "test");
    lua.rawSetIndex(state, -2, 1);
    lua.pushInteger(state, 99);
    lua.rawSetIndex(state, -2, 2);
    lua.pushBoolean(state, false);
    lua.rawSetIndex(state, -2, 3);

    var encoder = msgpack.Encoder.init(allocator);
    defer encoder.deinit();
    try encodeLuaValue(state, -1, &encoder);
    lua.pop(state, 1);

    const bytes = try encoder.toOwnedSlice();
    defer allocator.free(bytes);

    var decoder = msgpack.Decoder.init(bytes);
    try std.testing.expectEqual(@as(usize, 3), try decoder.readArrayLen());
    try std.testing.expectEqualStrings("test", try decoder.readString());
    try std.testing.expectEqual(@as(i64, 99), try decoder.readInt());
    try std.testing.expectEqual(false, try decoder.readBool());
}
