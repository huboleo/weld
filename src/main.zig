const std = @import("std");
const Io = std.Io;

const cli = @import("cli.zig");
const context = @import("context.zig");
const Context = context.Context;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const io = init.io;

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    var stderr_file_writer: Io.File.Writer = .initStreaming(.stderr(), io, &.{});

    const ctx: Context = .{
        .io = io,
        .arena = init.arena.allocator(),
        .cwd = Io.Dir.cwd(),
        .environ = init.environ_map,
        .out = &stdout_file_writer.interface,
        .err = &stderr_file_writer.interface,
    };

    defer ctx.out.flush() catch {};

    // Commands print their own error message and return error.AlreadyReported, so here it only
    // becomes exit code 1. Any other error is unexpected and keeps Zig's error trace.
    cli.runCommand(ctx, args) catch |err| switch (err) {
        error.AlreadyReported => return 1,
        else => return err,
    };

    return 0;
}

test {
    _ = @import("context.zig");
    _ = @import("init.zig");
    _ = @import("build_script.zig");
    _ = @import("paths.zig");
    _ = @import("compile_commands.zig");
    _ = @import("zig_flags.zig");
    _ = @import("tooling.zig");
    _ = @import("Zig.zig");
    _ = @import("Home.zig");
    _ = @import("Config.zig");
    _ = @import("Project.zig");
    _ = @import("FileUpdate.zig");
    _ = @import("Manifest.zig");
    _ = @import("resolve.zig");
}
