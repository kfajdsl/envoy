const std = @import("std");

const c = @cImport({
    @cInclude("lua.h");
    @cInclude("lualib.h");
});

pub const State = c.lua_State;
pub const Reader = c.lua_Reader;

const KContext = c.lua_KContext;
const KFunction = c.lua_KFunction;

pub const LuaError = error{
    Init,
    Syntax,
    Mem,
    Run,
    Err,
    UnknownRet,
};

fn zigAlloc(allocator_: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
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

fn wrapError(ret: c_int) LuaError!void {
    switch (ret) {
        c.LUA_OK => return,
        c.LUA_ERRRUN => return LuaError.Run,
        c.LUA_ERRSYNTAX => return LuaError.Syntax,
        c.LUA_ERRMEM => return LuaError.Mem,
        c.LUA_ERRERR => return LuaError.Err,
        else => return LuaError.UnknownRet,
    }
}

pub fn newState(allocator: *std.mem.Allocator, seed: c_uint) LuaError!*State {
    return c.lua_newstate(&zigAlloc, @ptrCast(allocator), seed) orelse LuaError.Init;
}

pub fn close(l: *State) void {
    c.lua_close(l);
}

pub fn openLibs(l: *State) void {
    c.luaL_openlibs(l);
}

pub fn load(l: *State, reader: Reader, data: ?*anyopaque, chunkname: [*c]const u8, mode: [*c]const u8) LuaError!void {
    return wrapError(c.lua_load(l, reader, data, chunkname, mode));
}

pub fn pcallK(l: *State, nargs: c_int, nresults: c_int, errfunc: c_int, ctx: KContext, k: KFunction) LuaError!void {
    return wrapError(c.lua_pcallk(l, nargs, nresults, errfunc, ctx, k));
}
