//! What every command works with: the Context, and small helpers shared
//! between commands.

const std = @import("std");
const builtin = @import("builtin");
const zig_release = @import("zig_release");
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

    /// Finds weld's home and every path inside it.
    pub fn resolve(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) !Weld {
        const home_dir = try weldHome(arena, environ);
        return .{
            .home_dir = home_dir,
            .zig_exe = try std.fs.path.join(arena, &.{ home_dir, zig_exe_sub_path }),
        };
    }
};

/// The folder inside weld's home that holds every installed Zig version.
pub const zig_dir_name = "zig";
const zig_exe_name = if (builtin.os.tag == .windows) "zig.exe" else "zig";
/// The pinned Zig's executable, relative to weld's home: zig/0.17.1/zig.
const zig_exe_sub_path = zig_dir_name ++ std.fs.path.sep_str ++ zig_release.version ++ std.fs.path.sep_str ++ zig_exe_name;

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
        },
        .out = writer,
        .err = writer,
    };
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

test "Weld.resolve: the pinned Zig is inside weld's home" {
    var environ = try testEnviron();
    defer environ.deinit();
    try environ.put("WELD_HOME", "/opt/weld");

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const weld = try Weld.resolve(arena.allocator(), &environ);

    try std.testing.expectEqualStrings("/opt/weld", weld.home_dir);
    const zig_exe = try std.fs.path.join(arena.allocator(), &.{ "/opt/weld", "zig", zig_release.version, zig_exe_name });
    try std.testing.expectEqualStrings(zig_exe, weld.zig_exe);
}
