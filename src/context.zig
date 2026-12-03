//! What every command works with: the Context, and small helpers shared
//! between commands.

const std = @import("std");
const Io = std.Io;

/// What main passes to every command: the process's I/O, memory, folder, environment and output.
/// Anything a command needs beyond that (weld's home, a Zig) it resolves itself, after checking
/// its arguments.
pub const Context = struct {
    io: Io,
    arena: std.mem.Allocator,
    cwd: Io.Dir,
    environ: *const std.process.Environ.Map,
    out: *Io.Writer,
    err: *Io.Writer,
};

/// The language of a project, and so of its build script (`build.c` or `build.cpp`).
pub const Language = enum { c, @"c++" };

/// Whether `path` exists relative to `ctx.cwd`. Errors other than "not found"
/// (e.g. no permission) are returned, not treated as "doesn't exist".
pub fn fileExists(ctx: Context, path: []const u8) !bool {
    return existsIn(ctx, ctx.cwd, path);
}

/// Takes an exclusive lock on `<path>.lock`, so only one weld at a time installs `path` (the
/// pinned Zig, the runtime). Closing the returned file releases it; the OS also releases it when
/// the process ends, even after a crash, so it can't get stuck. The caller checks for `path`
/// again after locking: another weld may have installed it while this one waited.
pub fn lockInstall(ctx: Context, path: []const u8, what: []const u8) !Io.File {
    const lock_path = try std.mem.concat(ctx.arena, u8, &.{ path, ".lock" });
    if (std.fs.path.dirname(lock_path)) |parent| try ctx.cwd.createDirPath(ctx.io, parent);
    const file = try ctx.cwd.createFile(ctx.io, lock_path, .{ .truncate = false });
    errdefer file.close(ctx.io);

    if (!try file.tryLock(ctx.io, .exclusive)) {
        try ctx.err.print("waiting for another weld to finish installing {s}...\n", .{what});
        try file.lock(ctx.io, .exclusive);
    }
    return file;
}

/// Whether `path` exists inside `dir`, as a file or a folder. Errors other than "not found"
/// (e.g. no permission) are returned, not treated as "doesn't exist".
pub fn existsIn(ctx: Context, dir: Io.Dir, path: []const u8) !bool {
    dir.access(ctx.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// The working directory for child processes: the same as `ctx.cwd`.
/// `Io.Dir.cwd()` isn't a real handle (on POSIX it's the special value
/// AT_FDCWD), and passing it as `.dir` makes spawning panic with BADF, so it
/// becomes `.inherit` instead.
pub fn childCwd(ctx: Context) std.process.Child.Cwd {
    return if (ctx.cwd.handle == Io.Dir.cwd().handle) .inherit else .{ .dir = ctx.cwd };
}

/// No environment variables at all, for tests that don't set any.
const empty_environ: std.process.Environ.Map = .init(std.testing.allocator);

/// A Context for tests: files go to `dir`, and both output streams to `writer`. It has no
/// environment variables, so a test that resolves weld's home sets WELD_HOME itself; tests that
/// only need its paths use Home.for_tests and Zig.fake_for_tests or Zig.real_for_tests.
pub fn testContext(dir: Io.Dir, writer: *Io.Writer) Context {
    return .{
        .io = std.testing.io,
        .arena = std.testing.allocator,
        .cwd = dir,
        .environ = &empty_environ,
        .out = writer,
        .err = writer,
    };
}

test "lockInstall: another weld can't lock the same path until the lock is closed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();

    // home/runtime/ doesn't exist yet: lockInstall creates it.
    const lock = try lockInstall(ctx, "home/runtime/abc", "weld's runtime");
    try std.testing.expectEqualStrings("", output.written()); // nobody else held it, so no waiting

    // A second open of the lock file stands in for another weld: the OS locks per open file.
    const other = try tmp.dir.openFile(std.testing.io, "home/runtime/abc.lock", .{});
    defer other.close(std.testing.io);
    try std.testing.expect(!try other.tryLock(std.testing.io, .exclusive));

    lock.close(std.testing.io);
    try std.testing.expect(try other.tryLock(std.testing.io, .exclusive));
}
