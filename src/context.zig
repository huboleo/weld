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

/// Whether `path` exists relative to `ctx.cwd`. Errors other than "not found"
/// (e.g. no permission) are returned, not treated as "doesn't exist".
pub fn fileExists(ctx: Context, path: []const u8) !bool {
    return existsIn(ctx, ctx.cwd, path);
}

/// Takes an exclusive lock on `<path>.lock`, so only one weld at a time installs `path` (the
/// pinned Zig, the runtime). The caller checks for `path` again after locking: another weld may
/// have installed it while this one waited.
pub fn lockInstall(ctx: Context, path: []const u8, what: []const u8) !Io.File {
    const lock_path = try std.mem.concat(ctx.arena, u8, &.{ path, ".lock" });
    const action_message = try std.mem.concat(ctx.arena, u8, &.{ "installing ", what });
    return lockFile(ctx, ctx.cwd, lock_path, action_message);
}

/// Takes an exclusive lock on the file `path` inside `dir`, created if it doesn't exist. Closing
/// the returned file releases it; the OS also releases it when the process ends, even after a
/// crash, so it can't get stuck. If another weld holds it, weld prints "waiting for another weld
/// to finish <action_message>..." and waits.
pub fn lockFile(ctx: Context, dir: Io.Dir, path: []const u8, action_message: []const u8) !Io.File {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(ctx.io, parent);
    const file = try dir.createFile(ctx.io, path, .{ .truncate = false });
    errdefer file.close(ctx.io);

    if (!try file.tryLock(ctx.io, .exclusive)) {
        try ctx.err.print("waiting for another weld to finish {s}...\n", .{action_message});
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

/// The working directory for child processes: `dir`.
/// `Io.Dir.cwd()` isn't a real handle (on POSIX it's the special value
/// AT_FDCWD), and passing it as `.dir` makes spawning panic with BADF, so it
/// becomes `.inherit` instead.
pub fn childCwd(dir: Io.Dir) std.process.Child.Cwd {
    return if (dir.handle == Io.Dir.cwd().handle) .inherit else .{ .dir = dir };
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

/// Owns the temporary directory, arena and captured output for one test.
pub const TestContext = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    output: Io.Writer.Allocating,

    pub fn init() TestContext {
        return .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(std.testing.allocator),
            .output = .init(std.testing.allocator),
        };
    }

    pub fn deinit(self: *TestContext) void {
        self.output.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// The returned context points into self, so keep it in place until the test ends.
    pub fn context(self: *TestContext) Context {
        var ctx = testContext(self.tmp.dir, &self.output.writer);
        ctx.arena = self.arena.allocator();
        return ctx;
    }
};

test "lockInstall: another weld can't lock the same path until the lock is closed" {
    var t: TestContext = .init();
    defer t.deinit();
    const ctx = t.context();

    // home/runtime/ doesn't exist yet: lockInstall creates it.
    const lock = try lockInstall(ctx, "home/runtime/abc", "weld's runtime");
    try std.testing.expectEqualStrings("", t.output.written()); // nobody else held it, so no waiting

    // A second open of the lock file stands in for another weld: the OS locks per open file.
    const other = try t.tmp.dir.openFile(std.testing.io, "home/runtime/abc.lock", .{});
    defer other.close(std.testing.io);
    try std.testing.expect(!try other.tryLock(std.testing.io, .exclusive));

    lock.close(std.testing.io);
    try std.testing.expect(try other.tryLock(std.testing.io, .exclusive));
}
