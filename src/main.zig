const std = @import("std");
const c = @cImport({
    @cInclude("string.h");
    @cInclude("lualib.h");
});

var L: ?*c.lua_State = null;

fn luaAlloc(allocator_: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const allocator: *std.mem.Allocator = @ptrCast(@alignCast(allocator_));

    const old: []align(@alignOf(std.c.max_align_t)) u8 =
        if (ptr) |p| @alignCast(@as([*]u8, @ptrCast(p))[0..osize]) else &.{};
    if (nsize == 0) {
        allocator.free(old);
        return null;
    } else {
        const new = allocator.realloc(old, nsize) catch return null;
        return new.ptr;
    }
}

const LuaReadState = struct {
    str: []const u8,
    pos: usize = 0,
};

fn luaRead(l: ?*c.lua_State, data: ?*anyopaque, size: [*c]usize) callconv(.c) [*c]const u8 {
    _ = l;

    const state: *LuaReadState = @ptrCast(@alignCast(data.?));
    const remaining = state.str.len - state.pos;
    size.* = remaining;
    state.pos += remaining;

    return state.str.ptr;
}

const EnvoyError = error{ LuaInitError, LuaUnknownRet };

const LuaError = error{ Syntax, Mem, Run, Err };

fn luaErrWrap(ret: c_int) !void {
    switch (ret) {
        c.LUA_OK => return,
        c.LUA_ERRSYNTAX => return LuaError.Syntax,
        c.LUA_ERRMEM => return LuaError.Mem,
        c.LUA_ERRERR => return LuaError.Err,
        else => return EnvoyError.LuaUnknownRet,
    }
}

pub fn main() !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var allocator = arena.allocator();

    L = c.lua_newstate(&luaAlloc, &allocator, 6969);
    defer c.lua_close(L);

    if (L == null) {
        std.log.err("Lua: cannot initialize\n", .{});
        return EnvoyError.LuaInitError;
    }

    c.luaL_openlibs(L);

    var read_state = LuaReadState{ .str = "print(\"Hello World from Lua!\")" };
    try luaErrWrap(c.lua_load(L, &luaRead, &read_state, "myluaprog", "t"));

    try luaErrWrap(c.lua_pcallk(L, 0, 0, 0, 0, null));
}
