const std = @import("std");
const daemon = @import("daemon.zig");

pub fn main() !void {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer {
        const status = debug_allocator.deinit();
        if (status == .leak) {
            std.log.debug("memory leak detected", .{});
        } else {
            std.log.debug("no memory leaks", .{});
        }
    }
    const allocator = debug_allocator.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var socket_path = try daemon.defaultSocketPath(allocator);
    defer allocator.free(socket_path);

    var index: usize = 1;
    while (index < args.len) {
        if (std.mem.eql(u8, args[index], "--socket")) {
            index += 1;
            if (index >= args.len) {
                return error.InvalidArguments;
            }

            allocator.free(socket_path);
            socket_path = try allocator.dupe(u8, args[index]);
        } else {
            return error.InvalidArguments;
        }
        index += 1;
    }

    const server = try daemon.Daemon.create(allocator, .{
        .socket_path = socket_path,
    });
    defer server.destroy();

    try server.run();
}
