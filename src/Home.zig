//! weld's home: the one folder where weld keeps its own files (installed Zig versions, the
//! runtime, caches), shared by all projects.

const std = @import("std");
const builtin = @import("builtin");
const runtime_hash = @import("runtime_hash");
const Io = std.Io;
const context = @import("context.zig");
const Context = context.Context;

const Home = @This();

/// The home folder, absolute and with symlinks resolved.
dir: []const u8,
/// The runtime build scripts are compiled with (headers, bridge, library), shared by all projects:
/// runtime/<hash> inside dir, so each weld finds its own runtime.
runtime_dir: []const u8,

/// The folder inside weld's home that holds every runtime, one folder per hash.
const runtime_dir_name = "runtime";
/// This weld's runtime, relative to weld's home: runtime/<hash>. The hash covers the runtime's
/// files and their layout, computed when weld is built (tools/runtime_hash.zig).
const runtime_sub_path = runtime_dir_name ++ std.fs.path.sep_str ++ runtime_hash.hash;

/// Finds weld's home (see weldHome), creates it if needed, and gives its paths as absolute paths
/// with symlinks resolved. Zig resolves its own location the same way, so the paths it prints
/// start with the paths inside the home, and Zig can be run from any folder. Prints its own
/// error message when the home can't be found or used. For commands that install or write.
pub fn resolve(ctx: Context) !Home {
    // Never null: with create set, a missing home is created.
    const home = try open(ctx, true);
    return home.?;
}

/// Like resolve, but never creates the home: null when it doesn't exist yet. For commands that
/// only ask: without a home, nothing is installed either.
pub fn find(ctx: Context) !?Home {
    return open(ctx, false);
}

/// Finds weld's home and opens it, creating it first if `create` is set. Null only when it's
/// missing and `create` isn't set. Prints its own error messages.
fn open(ctx: Context, create: bool) !?Home {
    const path = weldHome(ctx.arena, ctx.environ) catch |err| switch (err) {
        error.HomeNotFound => {
            try ctx.err.print(
                "{s} is not set, so weld can't find where to keep its files. Set {s}, or set WELD_HOME to a folder of your choice\n",
                .{ home_variable, home_variable },
            );
            return error.AlreadyReported;
        },
        else => return err,
    };
    const dir = realHome(ctx, path, create) catch |err| {
        if (err == error.FileNotFound and !create) return null;
        try ctx.err.print(
            "weld can't use {s} to keep its files: {t}. Set WELD_HOME to a folder weld can write to\n",
            .{ path, err },
        );
        return error.AlreadyReported;
    };

    return .{
        .dir = dir,
        .runtime_dir = try std.fs.path.join(ctx.arena, &.{ dir, runtime_sub_path }),
    };
}

/// Opens the folder `path`, creating it first if `create` is set, and gives its real path.
fn realHome(ctx: Context, path: []const u8, create: bool) ![]const u8 {
    var dir = if (create)
        try ctx.cwd.createDirPathOpen(ctx.io, path, .{})
    else
        try ctx.cwd.openDir(ctx.io, path, .{});
    defer dir.close(ctx.io);
    var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    return ctx.arena.dupe(u8, buffer[0..try dir.realPath(ctx.io, &buffer)]);
}

/// weld's home for tests: a folder inside the test's own folder, so tests never touch the real
/// one. Relative, unlike a resolved home, and not created.
pub const for_tests: Home = .{
    .dir = "weld-home",
    .runtime_dir = "weld-home" ++ std.fs.path.sep_str ++ runtime_sub_path,
};

/// The folder where weld keeps its own files: WELD_HOME if it's set, otherwise the usual place
/// for a program's data on this OS.
fn weldHome(arena: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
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
const home_variable = if (builtin.os.tag == .windows) "LOCALAPPDATA" else "HOME";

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

test "resolve: a relative home is created and becomes absolute, with the runtime inside" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    // Relative to ctx.cwd, which is the test's tmp folder.
    try environ.put("WELD_HOME", "home");
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;

    const home = try resolve(ctx);

    try std.testing.expect(std.fs.path.isAbsolute(home.dir));
    try std.testing.expectEqualStrings("home", std.fs.path.basename(home.dir));
    try tmp.dir.access(std.testing.io, "home", .{});
    const runtime_dir = try std.fs.path.join(arena.allocator(), &.{ home.dir, "runtime", runtime_hash.hash });
    try std.testing.expectEqualStrings(runtime_dir, home.runtime_dir);
}

test "resolve: a symlink is resolved to the real folder" {
    // Creating symlinks on Windows needs administrator rights or developer mode.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", "link");
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;
    try tmp.dir.createDirPath(std.testing.io, "real");
    try tmp.dir.symLink(std.testing.io, "real", "link", .{ .is_directory = true });

    const home = try resolve(ctx);

    try std.testing.expectEqualStrings("real", std.fs.path.basename(home.dir));
}

test "resolve: tells which variable to set when the home can't be found" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    // testContext has no environment variables at all.
    const ctx = context.testContext(tmp.dir, &output.writer);

    try std.testing.expectError(error.AlreadyReported, resolve(ctx));

    try std.testing.expectEqualStrings(
        home_variable ++ " is not set, so weld can't find where to keep its files. Set " ++ home_variable ++ ", or set WELD_HOME to a folder of your choice\n",
        output.written(),
    );
}

test "resolve: an error when WELD_HOME is a file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", "home");
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home", .data = "" });

    try std.testing.expectError(error.AlreadyReported, resolve(ctx));

    // The error's name differs between OSes, so only the parts around it are checked.
    try std.testing.expect(std.mem.startsWith(u8, output.written(), "weld can't use home to keep its files: "));
    try std.testing.expect(std.mem.endsWith(u8, output.written(), ". Set WELD_HOME to a folder weld can write to\n"));
}

test "find: a missing home is null and isn't created" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", "home");
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;

    try std.testing.expectEqual(null, try find(ctx));

    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "home", .{}));
    try std.testing.expectEqualStrings("", output.written());
}

test "find: an existing home gives the same paths as resolve" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("WELD_HOME", "home");
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    ctx.environ = &environ;

    const resolved = try resolve(ctx);
    const found = (try find(ctx)).?;

    try std.testing.expectEqualDeep(resolved, found);
}
