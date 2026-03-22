const std = @import("std");
const lua = @import("lua.zig");

const LuaReadState = struct {
    str: []const u8,
    pos: usize = 0,
};

fn luaRead(l: ?*lua.State, data: ?*anyopaque, size: [*c]usize) callconv(.c) [*c]const u8 {
    _ = l;

    const state: *LuaReadState = @ptrCast(@alignCast(data.?));
    const remaining = state.str.len - state.pos;
    size.* = remaining;
    state.pos += remaining;

    return state.str.ptr;
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var allocator = arena.allocator();

    const L = lua.newState(&allocator, 6969) catch |err| switch (err) {
        error.Init => {
            std.log.err("Lua: cannot initialize\n", .{});
            return err;
        },
        else => return err,
    };
    defer lua.close(L);

    lua.openLibs(L);

    var read_state = LuaReadState{ .str = "print(\"Hello World from Lua!\")" };
    try lua.load(L, &luaRead, &read_state, "myluaprog", "t");

    try lua.pcallK(L, 0, 0, 0, 0, null);
}
