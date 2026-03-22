const std = @import("std");

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    const lua_dep = b.dependency("lua", .{});
    const lua = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    lua.addCSourceFiles(.{
        .root = lua_dep.path("src"),
        .files = &.{
            "lapi.c", "lauxlib.c", "lbaselib.c", "lcode.c", "lcorolib.c",
            "lctype.c", "ldblib.c", "ldebug.c", "ldo.c", "ldump.c", "lfunc.c",
            "lgc.c", "linit.c", "liolib.c", "llex.c", "lmathlib.c", "lmem.c",
            "loadlib.c", "lobject.c", "lopcodes.c", "loslib.c", "lparser.c",
            "lstate.c", "lstring.c", "lstrlib.c", "ltable.c", "ltablib.c",
            "ltm.c", "lundump.c", "lutf8lib.c", "lvm.c", "lzio.c"
        },
        .flags = &.{
            "-std=gnu99",
            "-DLUA_USE_POSIX",

            if (optimize == .Debug) "-DLUA_USE_APICHECK" else "",
        }
    });
    lua.addIncludePath(lua_dep.path("src"));

    const lua_lib = b.addLibrary(.{
        .name = "lua",
        .version = .{ .major = 5, .minor =  5, .patch = 0 },
        .root_module = lua,
    });
    inline for (.{"lua.h", "lauxlib.h", "lualib.h", "luaconf.h"}) |h| {
        lua_lib.installHeader(lua_dep.path("src/" ++ h), h);
    }

    const envoy = b.addModule("envoy", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true
    });
    envoy.linkLibrary(lua_lib);
    envoy.addIncludePath(lua_lib.getEmittedIncludeTree());

    const envoy_exe = b.addExecutable(.{
        .name = "envoy",
        .root_module = envoy
    });
    b.installArtifact(envoy_exe);

    const envoy_exe_check = b.addExecutable(.{
        .name = "envoy",
        .root_module = envoy
    });
    const check_step = b.step("check", "Check if compiles");
    check_step.dependOn(&envoy_exe_check.step);

    const envoy_tests = b.addTest(.{
        .root_module = envoy,
    });
    const run_envoy_tests = b.addRunArtifact(envoy_tests);
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_envoy_tests.step);

    const run_envoy_exe = b.addRunArtifact(envoy_exe);
    if (b.args) |args| {
        run_envoy_exe.addArgs(args);
    }

    const run_step = b.step("run", "Run the application");
    run_step.dependOn(&run_envoy_exe.step);
}
