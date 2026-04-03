const std = @import("std");

const c = @cImport({
    @cInclude("lauxlib.h");
    @cInclude("lua.h");
    @cInclude("lualib.h");
});

pub const State = c.lua_State;
pub const Reader = c.lua_Reader;
pub const CFunction = c.lua_CFunction;
pub const RegistryIndex = c.LUA_REGISTRYINDEX;

pub const Type = enum(c_int) {
    none = c.LUA_TNONE,
    nil = c.LUA_TNIL,
    boolean = c.LUA_TBOOLEAN,
    lightuserdata = c.LUA_TLIGHTUSERDATA,
    number = c.LUA_TNUMBER,
    string = c.LUA_TSTRING,
    table = c.LUA_TTABLE,
    function = c.LUA_TFUNCTION,
    userdata = c.LUA_TUSERDATA,
    thread = c.LUA_TTHREAD,
};

pub const ResumeStatus = enum {
    ok,
    yield_,
};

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
    }

    const new = allocator.realloc(old, nsize) catch return null;
    return new.ptr;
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

fn cStringPtr(bytes: []const u8) [*c]const u8 {
    return if (bytes.len == 0) "".ptr else bytes.ptr;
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

pub fn openSelectedLibs(l: *State) void {
    requireLib(l, c.LUA_GNAME, c.luaopen_base, true);
    requireLib(l, c.LUA_COLIBNAME, c.luaopen_coroutine, true);
    requireLib(l, c.LUA_STRLIBNAME, c.luaopen_string, true);
    requireLib(l, c.LUA_TABLIBNAME, c.luaopen_table, true);
    requireLib(l, c.LUA_MATHLIBNAME, c.luaopen_math, true);
    requireLib(l, c.LUA_UTF8LIBNAME, c.luaopen_utf8, true);

    removeGlobal(l, "dofile");
    removeGlobal(l, "loadfile");
    removeGlobal(l, "package");
    removeGlobal(l, "require");
    removeGlobal(l, "os");
    removeGlobal(l, "io");
    removeGlobal(l, "debug");
}

fn requireLib(l: *State, name: [*:0]const u8, openf: CFunction, glb: bool) void {
    c.luaL_requiref(l, name, openf, if (glb) 1 else 0);
    pop(l, 1);
}

pub fn load(l: *State, reader: Reader, data: ?*anyopaque, chunkname: [*c]const u8, mode: [*c]const u8) LuaError!void {
    return wrapError(c.lua_load(l, reader, data, chunkname, mode));
}

pub fn loadBuffer(l: *State, source: []const u8, chunkname: [*:0]const u8, mode: [*:0]const u8) LuaError!void {
    return wrapError(c.luaL_loadbufferx(l, cStringPtr(source), source.len, chunkname, mode));
}

pub fn pcall(l: *State, nargs: c_int, nresults: c_int, errfunc: c_int) LuaError!void {
    return wrapError(c.lua_pcallk(l, nargs, nresults, errfunc, 0, null));
}

pub fn pcallK(l: *State, nargs: c_int, nresults: c_int, errfunc: c_int, ctx: KContext, k: KFunction) LuaError!void {
    return wrapError(c.lua_pcallk(l, nargs, nresults, errfunc, ctx, k));
}

pub fn resumeThread(l: *State, from: ?*State, nargs: c_int, nresults: *c_int) LuaError!ResumeStatus {
    return switch (c.lua_resume(l, from, nargs, nresults)) {
        c.LUA_OK => .ok,
        c.LUA_YIELD => .yield_,
        else => |ret| blk: {
            try wrapError(ret);
            break :blk .ok;
        },
    };
}

pub fn yieldK(l: *State, nresults: c_int, ctx: KContext, k: KFunction) c_int {
    return c.lua_yieldk(l, nresults, ctx, k);
}

pub fn getTop(l: *State) c_int {
    return c.lua_gettop(l);
}

pub fn setTop(l: *State, idx: c_int) void {
    c.lua_settop(l, idx);
}

pub fn pop(l: *State, n: c_int) void {
    c.lua_settop(l, -n - 1);
}

pub fn newThread(l: *State) *State {
    return c.lua_newthread(l).?;
}

pub fn xMove(from: *State, to: *State, n: c_int) void {
    c.lua_xmove(from, to, n);
}

pub fn ref(l: *State) c_int {
    return c.luaL_ref(l, RegistryIndex);
}

pub fn unref(l: *State, ref_value: c_int) void {
    c.luaL_unref(l, RegistryIndex, ref_value);
}

pub fn rawGetIndex(l: *State, idx: c_int, n: i64) Type {
    return @enumFromInt(c.lua_rawgeti(l, idx, n));
}

pub fn createTable(l: *State, narr: c_int, nrec: c_int) void {
    c.lua_createtable(l, narr, nrec);
}

pub fn rawSetIndex(l: *State, idx: c_int, n: i64) void {
    c.lua_rawseti(l, idx, n);
}

pub fn setField(l: *State, idx: c_int, key: [*:0]const u8) void {
    c.lua_setfield(l, idx, key);
}

pub fn getGlobal(l: *State, name: [*:0]const u8) Type {
    return @enumFromInt(c.lua_getglobal(l, name));
}

pub fn setGlobal(l: *State, name: [*:0]const u8) void {
    c.lua_setglobal(l, name);
}

pub fn removeGlobal(l: *State, name: [*:0]const u8) void {
    pushNil(l);
    setGlobal(l, name);
}

pub fn pushNil(l: *State) void {
    c.lua_pushnil(l);
}

pub fn pushBoolean(l: *State, value: bool) void {
    c.lua_pushboolean(l, if (value) 1 else 0);
}

pub fn pushInteger(l: *State, value: i64) void {
    c.lua_pushinteger(l, value);
}

pub fn pushLightUserData(l: *State, value: *anyopaque) void {
    c.lua_pushlightuserdata(l, value);
}

pub fn pushString(l: *State, value: []const u8) void {
    _ = c.lua_pushlstring(l, cStringPtr(value), value.len);
}

pub fn pushCClosure(l: *State, function: CFunction, upvalues: c_int) void {
    c.lua_pushcclosure(l, function, upvalues);
}

pub fn typeOf(l: *State, idx: c_int) Type {
    return @enumFromInt(c.lua_type(l, idx));
}

pub fn isInteger(l: *State, idx: c_int) bool {
    return c.lua_isinteger(l, idx) != 0;
}

pub fn toBoolean(l: *State, idx: c_int) bool {
    return c.lua_toboolean(l, idx) != 0;
}

pub fn toInteger(l: *State, idx: c_int) i64 {
    return c.lua_tointegerx(l, idx, null);
}

pub fn toString(l: *State, idx: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(l, idx, &len) orelse return null;
    return ptr[0..len];
}

pub fn toUserData(l: *State, idx: c_int) ?*anyopaque {
    return c.lua_touserdata(l, idx);
}

pub fn upvalueIndex(i: c_int) c_int {
    return RegistryIndex - i;
}

pub fn raiseError(l: *State, message: [*:0]const u8) c_int {
    return c.luaL_error(l, message);
}

pub fn getField(l: *State, idx: c_int, key: [*:0]const u8) Type {
    return @enumFromInt(c.lua_getfield(l, idx, key));
}

pub fn next(l: *State, idx: c_int) bool {
    return c.lua_next(l, idx) != 0;
}

pub fn rawLen(l: *State, idx: c_int) usize {
    return c.lua_rawlen(l, idx);
}

pub fn isTable(l: *State, idx: c_int) bool {
    return typeOf(l, idx) == .table;
}

pub fn isString(l: *State, idx: c_int) bool {
    return typeOf(l, idx) == .string;
}

pub fn isFunction(l: *State, idx: c_int) bool {
    return typeOf(l, idx) == .function;
}

pub fn isNil(l: *State, idx: c_int) bool {
    return typeOf(l, idx) == .nil;
}

pub fn pushNumber(l: *State, value: f64) void {
    c.lua_pushnumber(l, value);
}

pub fn toNumber(l: *State, idx: c_int) f64 {
    return c.lua_tonumberx(l, idx, null);
}

pub fn isNumber(l: *State, idx: c_int) bool {
    return c.lua_isnumber(l, idx) != 0;
}

pub fn pushLString(l: *State, s: [*]const u8, len: usize) void {
    _ = c.lua_pushlstring(l, s, len);
}

pub fn absIndex(l: *State, idx: c_int) c_int {
    return c.lua_absindex(l, idx);
}

pub fn setTable(l: *State, idx: c_int) void {
    c.lua_settable(l, idx);
}
