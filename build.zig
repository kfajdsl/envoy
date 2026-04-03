const std = @import("std");
const Step = std.Build.Step;

const ReleaseTarget = struct {
    name: []const u8,
    query: std.Target.Query,
};

const release_targets = [_]ReleaseTarget{
    .{
        .name = "x86_64-linux-musl",
        .query = .{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            .abi = .musl,
        },
    },
    .{
        .name = "aarch64-linux-musl",
        .query = .{
            .cpu_arch = .aarch64,
            .os_tag = .linux,
            .abi = .musl,
        },
    },
    .{
        .name = "aarch64-darwin",
        .query = .{
            .cpu_arch = .aarch64,
            .os_tag = .macos,
        },
    },
};

const EnvoyModuleOptions = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    root_source_file: std.Build.LazyPath,
};

fn envoyExecutableSlug(b: *std.Build, resolved: std.Build.ResolvedTarget) []const u8 {
    const cpu = @tagName(resolved.result.cpu.arch);
    return switch (resolved.result.os.tag) {
        .macos => b.fmt("{s}-darwin", .{cpu}),
        .linux => b.fmt("{s}-linux-{s}", .{ cpu, @tagName(resolved.result.abi) }),
        else => b.fmt("{s}-{s}", .{ cpu, @tagName(resolved.result.os.tag) }),
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const release_optimize: std.builtin.OptimizeMode = switch (optimize) {
        .Debug => .ReleaseSafe,
        else => optimize,
    };

    const envoy = addEnvoyModule(b, .{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/main.zig"),
    });

    const native_slug = envoyExecutableSlug(b, target);
    const envoy_exe = b.addExecutable(.{
        .name = b.fmt("envoy-{s}", .{native_slug}),
        .root_module = envoy,
    });
    b.installArtifact(envoy_exe);

    const envoy_exe_check = b.addExecutable(.{
        .name = b.fmt("envoy-{s}-check", .{native_slug}),
        .root_module = envoy,
    });

    const test_client = b.addExecutable(.{
        .name = "envoy-test-client",
        .root_module = addEnvoyModule(b, .{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/test_client.zig"),
        }),
    });
    const check_step = b.step("check", "Check if envoy compiles");
    check_step.dependOn(&envoy_exe_check.step);
    check_step.dependOn(&test_client.step);

    const envoy_tests = b.addTest(.{
        .root_module = addEnvoyModule(b, .{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/root.zig"),
        }),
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

    const install_test_client = b.addInstallArtifact(test_client, .{
        .dest_dir = .{
            .override = .{
                .custom = "test-client/bin",
            },
        },
    });
    const test_client_step = b.step("test-client", "Build the Zig protocol test client");
    test_client_step.dependOn(&install_test_client.step);

    addReleaseSteps(b, release_optimize);
}

fn addEnvoyModule(b: *std.Build, options: EnvoyModuleOptions) *std.Build.Module {
    const lua_lib = addLuaLibrary(b, options.target, options.optimize);
    const xev_dep = b.dependency("libxev", .{
        .target = options.target,
        .optimize = options.optimize,
    });

    const envoy = b.createModule(.{
        .root_source_file = options.root_source_file,
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
    });
    envoy.linkLibrary(lua_lib);
    envoy.addIncludePath(lua_lib.getEmittedIncludeTree());
    envoy.addImport("xev", xev_dep.module("xev"));
    return envoy;
}

fn addLuaLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *Step.Compile {
    const lua_dep = b.dependency("lua", .{});
    const lua = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_flags: []const []const u8 = if (optimize == .Debug)
        &.{
            "-std=gnu99",
            "-DLUA_USE_POSIX",
            "-DLUA_USE_APICHECK",
        }
    else
        &.{
            "-std=gnu99",
            "-DLUA_USE_POSIX",
        };
    lua.addCSourceFiles(.{
        .root = lua_dep.path("src"),
        .files = &.{
            "lapi.c",     "lauxlib.c", "lbaselib.c", "lcode.c",   "lcorolib.c",
            "lctype.c",   "ldblib.c",  "ldebug.c",   "ldo.c",     "ldump.c",
            "lfunc.c",    "lgc.c",     "linit.c",    "liolib.c",  "llex.c",
            "lmathlib.c", "lmem.c",    "loadlib.c",  "lobject.c", "lopcodes.c",
            "loslib.c",   "lparser.c", "lstate.c",   "lstring.c", "lstrlib.c",
            "ltable.c",   "ltablib.c", "ltm.c",      "lundump.c", "lutf8lib.c",
            "lvm.c",      "lzio.c",
        },
        .flags = c_flags,
    });
    lua.addIncludePath(lua_dep.path("src"));

    const lua_lib = b.addLibrary(.{
        .name = "lua",
        .version = .{ .major = 5, .minor = 5, .patch = 0 },
        .root_module = lua,
    });
    inline for (.{ "lua.h", "lauxlib.h", "lualib.h", "luaconf.h" }) |h| {
        lua_lib.installHeader(lua_dep.path("src/" ++ h), h);
    }
    return lua_lib;
}

fn addReleaseSteps(b: *std.Build, release_optimize: std.builtin.OptimizeMode) void {
    const release_step = b.step("release", "Build release binaries for supported targets");

    inline for (release_targets) |release_target| {
        const target = b.resolveTargetQuery(release_target.query);
        const release_exe = b.addExecutable(.{
            .name = b.fmt("envoy-{s}", .{release_target.name}),
            .root_module = addEnvoyModule(b, .{
                .target = target,
                .optimize = release_optimize,
                .root_source_file = b.path("src/main.zig"),
            }),
        });
        const install_release = b.addInstallArtifact(release_exe, .{
            .dest_dir = .{
                .override = .{
                    .custom = b.fmt("release/{s}/bin", .{release_target.name}),
                },
            },
        });

        const target_step = b.step(
            b.fmt("release-{s}", .{release_target.name}),
            b.fmt("Build release binary for {s}", .{release_target.name}),
        );
        target_step.dependOn(&install_release.step);
        release_step.dependOn(&install_release.step);
    }
}
