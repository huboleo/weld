//! What every command works with: the Context, and small helpers shared
//! between commands.

const std = @import("std");
const builtin = @import("builtin");
const zig_release = @import("zig_release");
const test_zig = @import("test_zig");
const runtime_hash = @import("runtime_hash");
const Io = std.Io;

pub const Context = struct {
    io: Io,
    arena: std.mem.Allocator,
    cwd: Io.Dir,
    environ: *const std.process.Environ.Map,
    weld: Weld,
    out: *Io.Writer,
    err: *Io.Writer,
};

/// The paths of weld's own files, all inside one home folder.
pub const Weld = struct {
    /// Where weld keeps its own files, like the pinned Zig. See weldHome.
    home_dir: []const u8,
    /// The pinned Zig's executable, inside home_dir.
    zig_exe: []const u8,
    /// The pinned Zig's lib folder, inside home_dir. Zig's dry run prints header paths inside it.
    zig_lib_dir: []const u8,
    /// The runtime build scripts are compiled with (headers, bridge, library), inside home_dir and
    /// shared by all projects: runtime/<hash>, so each weld finds its own runtime.
    runtime_dir: []const u8,

    /// Creates weld's home `home` (from weldHome) if needed, and gives it and every path inside it
    /// as absolute paths with symlinks resolved. Zig resolves its own location the same way, so
    /// the paths it prints start with zig_lib_dir, and Zig can be run from any folder.
    pub fn resolve(io: Io, arena: std.mem.Allocator, home: []const u8) !Weld {
        var dir = try Io.Dir.cwd().createDirPathOpen(io, home, .{});
        defer dir.close(io);
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const home_dir = try arena.dupe(u8, buffer[0..try dir.realPath(io, &buffer)]);

        return .{
            .home_dir = home_dir,
            .zig_exe = try std.fs.path.join(arena, &.{ home_dir, zig_exe_sub_path }),
            .zig_lib_dir = try std.fs.path.join(arena, &.{ home_dir, zig_lib_sub_path }),
            .runtime_dir = try std.fs.path.join(arena, &.{ home_dir, runtime_sub_path }),
        };
    }
};

/// The folder inside weld's home that holds every installed Zig version.
pub const zig_dir_name = "zig";
/// The folder inside weld's home that holds every runtime, one folder per hash.
const runtime_dir_name = "runtime";
/// This weld's runtime, relative to weld's home: runtime/<hash>. The hash covers the runtime's
/// files and their layout, computed when weld is built (tools/runtime_hash.zig).
const runtime_sub_path = runtime_dir_name ++ std.fs.path.sep_str ++ runtime_hash.hash;
const zig_exe_name = if (builtin.os.tag == .windows) "zig.exe" else "zig";
/// The pinned Zig's folder, relative to weld's home: zig/0.17.1.
const zig_version_sub_path = zig_dir_name ++ std.fs.path.sep_str ++ zig_release.version;
/// The pinned Zig's executable, relative to weld's home: zig/0.17.1/zig.
const zig_exe_sub_path = zig_version_sub_path ++ std.fs.path.sep_str ++ zig_exe_name;
/// The pinned Zig's lib folder (its libc and libc++ headers, among others), relative to weld's
/// home: zig/0.17.1/lib. It's next to the executable in Zig's archive.
const zig_lib_sub_path = zig_version_sub_path ++ std.fs.path.sep_str ++ "lib";

/// The folder where weld keeps its own files: WELD_HOME if it's set, otherwise the usual place
/// for a program's data on this OS.
pub fn weldHome(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (environ.get("WELD_HOME")) |weld_home| {
        if (weld_home.len > 0) return weld_home;
    }

    switch (builtin.os.tag) {
        .macos => {
            const home = environ.get("HOME") orelse return error.HomeNotFound;
            if (home.len == 0) return error.HomeNotFound;

            return std.fs.path.join(arena, &.{ home, "Library", "Application Support", "weld" });
        },
        .windows => {
            const localappdata = environ.get("LOCALAPPDATA") orelse return error.HomeNotFound;
            if (localappdata.len == 0) return error.HomeNotFound;

            return std.fs.path.join(arena, &.{ localappdata, "weld" });
        },
        else => {
            if (environ.get("XDG_DATA_HOME")) |data_home| {
                if (data_home.len > 0) return std.fs.path.join(arena, &.{ data_home, "weld" });
            }

            const home = environ.get("HOME") orelse return error.HomeNotFound;
            if (home.len == 0) return error.HomeNotFound;

            return std.fs.path.join(arena, &.{
                home,
                ".local",
                "share",
                "weld",
            });
        },
    }
}

/// The variable weldHome needs on this OS when WELD_HOME isn't set, for the error message.
pub const home_variable = if (builtin.os.tag == .windows) "LOCALAPPDATA" else "HOME";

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

/// A Context for tests: files go to `dir`, and both output streams to `writer`. weld's home is a
/// folder inside `dir` too, so tests never touch the real one.
pub fn testContext(dir: Io.Dir, writer: *Io.Writer) Context {
    return .{
        .io = std.testing.io,
        .arena = std.testing.allocator,
        .cwd = dir,
        .environ = &empty_environ,
        .weld = .{
            .home_dir = "weld-home",
            .zig_exe = "weld-home" ++ std.fs.path.sep_str ++ zig_exe_sub_path,
            .zig_lib_dir = "weld-home" ++ std.fs.path.sep_str ++ zig_lib_sub_path,
            .runtime_dir = "weld-home" ++ std.fs.path.sep_str ++ runtime_sub_path,
        },
        .out = writer,
        .err = writer,
    };
}

/// Like testContext, but with the Zig running `zig build test` as the pinned Zig, for tests that
/// really compile something. Never for tests that write at ctx.weld.zig_exe: that's a real Zig.
pub fn testContextWithZig(dir: Io.Dir, writer: *Io.Writer) Context {
    var ctx = testContext(dir, writer);
    ctx.weld.zig_exe = test_zig.zig_exe;
    ctx.weld.zig_lib_dir = test_zig.zig_lib_dir;
    return ctx;
}

/// What weldHome gives on the OS the tests run on, with HOME and LOCALAPPDATA from testEnviron.
const test_os_folder = switch (builtin.os.tag) {
    .macos => "/home/me/Library/Application Support/weld",
    .windows => "C:\\Users\\me\\AppData\\Local\\weld",
    else => "/home/me/.local/share/weld",
};

/// An environment with the home variables of every OS, so the same test works on all of them.
fn testEnviron() !std.process.Environ.Map {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    errdefer environ.deinit();
    try environ.put("HOME", "/home/me");
    try environ.put("LOCALAPPDATA", "C:\\Users\\me\\AppData\\Local");
    return environ;
}

test "weldHome: the folder of this OS" {
    var environ = try testEnviron();
    defer environ.deinit();

    const home = try weldHome(std.testing.allocator, &environ);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings(test_os_folder, home);
}

test "weldHome: WELD_HOME wins over the folder of the OS" {
    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("WELD_HOME", "/opt/weld");

    // Returned as it is, not allocated, so there's nothing to free.
    try std.testing.expectEqualStrings("/opt/weld", try weldHome(std.testing.allocator, &environ));
}

test "weldHome: an empty WELD_HOME counts as not set" {
    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("WELD_HOME", "");

    const home = try weldHome(std.testing.allocator, &environ);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings(test_os_folder, home);
}

test "weldHome: XDG_DATA_HOME comes first on Linux and the BSDs" {
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) return error.SkipZigTest;

    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("XDG_DATA_HOME", "/data");

    const home = try weldHome(std.testing.allocator, &environ);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings("/data/weld", home);
}

test "weldHome: an error when the variable it needs is missing" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();

    try std.testing.expectError(error.HomeNotFound, weldHome(std.testing.allocator, &environ));
}

test "testContextWithZig: points to a real Zig and its lib folder" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const ctx = testContextWithZig(Io.Dir.cwd(), &output.writer);

    try std.testing.expect(try fileExists(ctx, ctx.weld.zig_exe));
    const std_zig = try std.fs.path.join(std.testing.allocator, &.{ ctx.weld.zig_lib_dir, "std", "std.zig" });
    defer std.testing.allocator.free(std_zig);
    try std.testing.expect(try fileExists(ctx, std_zig));
}

/// The path of `name` inside a test's tmp folder, relative to the current directory, like a
/// relative WELD_HOME. std.testing.tmpDir puts its folders in .zig-cache/tmp/.
fn tmpPath(arena: std.mem.Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

test "Weld.resolve: a relative home is created and becomes absolute, with the pinned Zig inside" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const weld = try Weld.resolve(std.testing.io, arena.allocator(), try tmpPath(arena.allocator(), &tmp, "home"));

    try std.testing.expect(std.fs.path.isAbsolute(weld.home_dir));
    try std.testing.expectEqualStrings("home", std.fs.path.basename(weld.home_dir));
    try tmp.dir.access(std.testing.io, "home", .{});
    const zig_exe = try std.fs.path.join(arena.allocator(), &.{ weld.home_dir, "zig", zig_release.version, zig_exe_name });
    try std.testing.expectEqualStrings(zig_exe, weld.zig_exe);
    const zig_lib_dir = try std.fs.path.join(arena.allocator(), &.{ weld.home_dir, "zig", zig_release.version, "lib" });
    try std.testing.expectEqualStrings(zig_lib_dir, weld.zig_lib_dir);
    const runtime_dir = try std.fs.path.join(arena.allocator(), &.{ weld.home_dir, "runtime", runtime_hash.hash });
    try std.testing.expectEqualStrings(runtime_dir, weld.runtime_dir);
}

test "Weld.resolve: a symlink is resolved to the real folder" {
    // Creating symlinks on Windows needs administrator rights or developer mode.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try tmp.dir.createDirPath(std.testing.io, "real");
    try tmp.dir.symLink(std.testing.io, "real", "link", .{ .is_directory = true });

    const weld = try Weld.resolve(std.testing.io, arena.allocator(), try tmpPath(arena.allocator(), &tmp, "link"));

    try std.testing.expectEqualStrings("real", std.fs.path.basename(weld.home_dir));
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
