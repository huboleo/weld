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

    const home = context.weldHome(init.arena.allocator(), init.environ_map) catch |err| switch (err) {
        error.HomeNotFound => {
            try stderr_file_writer.interface.print(
                "{s} is not set, so weld can't find where to keep its files. Set {s}, or set WELD_HOME to a folder of your choice\n",
                .{ context.home_variable, context.home_variable },
            );
            return 1;
        },
        else => return err,
    };
    const weld = context.Weld.resolve(io, init.arena.allocator(), home) catch |err| {
        try stderr_file_writer.interface.print(
            "weld can't use {s} to keep its files: {t}. Set WELD_HOME to a folder weld can write to\n",
            .{ home, err },
        );
        return 1;
    };

    const ctx: Context = .{
        .io = io,
        .arena = init.arena.allocator(),
        .cwd = Io.Dir.cwd(),
        .environ = init.environ_map,
        .weld = weld,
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
    _ = @import("script.zig");
    _ = @import("paths.zig");
    _ = @import("compile_commands.zig");
    _ = @import("zig_flags.zig");
    _ = @import("tooling.zig");
}
