const std = @import("std");
const builtin = @import("builtin");
const Zig = @import("Zig.zig");
const context = @import("context.zig");
const Context = context.Context;

const Project = @This();

/// The project's root: the first folder with weld.zon, from the current folder up. Absolute.
root: []const u8,
/// The root, opened. Project files ("build.c", "weld-out/...") are read and written through it.
dir: std.Io.Dir,
/// Where the project's build runner, description and other outputs go: <root>/weld-out/.
/// A dependency's will be inside the main project's weld-out/.
out_dir: []const u8,
/// The Zig from weld.zon.
zig_release: Zig.Release,
/// The language of a project, and so of its build script (`build.c` or `build.cpp`).
language: Language,

pub const Language = enum { c, @"c++" };
pub const script_names = std.EnumArray(Language, []const u8).init(.{ .c = "build.c", .@"c++" = "build.cpp" });

/// Finds the project from ctx.cwd: walks up to the first folder with weld.zon, build.c or build.cpp.
pub fn find(ctx: Context) !Project {
    const start = try ctx.cwd.realPathFileAlloc(ctx.io, ".", ctx.arena);
    var root: []const u8 = start;

    while (true) {
        var dir = try ctx.cwd.openDir(ctx.io, root, .{});
        errdefer dir.close(ctx.io);

        const has_weld_zon = try context.existsIn(ctx, dir, "weld.zon");
        const has_c = try context.existsIn(ctx, dir, "build.c");
        const has_cpp = try context.existsIn(ctx, dir, "build.cpp");

        if (!has_weld_zon and !has_c and !has_cpp) {
            const parent = std.fs.path.dirname(root) orelse {
                try ctx.err.print("no weld.zon found in {s} or any parent folder\n", .{start});
                return error.AlreadyReported;
            };
            // dir is being closed after orelse block, because in case of error errdefer runs.
            dir.close(ctx.io);
            root = parent;
            continue;
        }

        if (has_c and has_cpp) {
            try ctx.err.print("both build.c and build.cpp exist in {s}, a project can only have one\n", .{root});
            return error.AlreadyReported;
        }

        const script_name = if (has_c) "build.c" else "build.cpp";

        if (!has_weld_zon) {
            try ctx.err.print("{s} found in {s}, but no weld.zon\n", .{ script_name, root });
            return error.AlreadyReported;
        }

        if (!has_c and !has_cpp) {
            try ctx.err.print("weld.zon found in {s}, but no build.c or build.cpp\n", .{root});
            return error.AlreadyReported;
        }

        return .{
            .root = root,
            .dir = dir,
            .out_dir = try std.fs.path.join(ctx.arena, &.{ root, "weld-out" }),
            .zig_release = try readWeldZon(ctx, dir),
            .language = if (has_c) .c else .@"c++",
        };
    }
}

pub fn close(project: Project, io: std.Io) void {
    project.dir.close(io);
}

/// A project in `dir` for tests that don't need find: weld's default Zig, a made-up root, and
/// outputs in weld-out/ inside `dir`.
pub fn forTests(dir: std.Io.Dir, language: Language) Project {
    return .{ .root = "project-root", .dir = dir, .out_dir = "weld-out", .zig_release = Zig.default_release, .language = language };
}

const WeldZon = struct {
    zig: []const u8,
};

fn readWeldZon(ctx: Context, dir: std.Io.Dir) !Zig.Release {
    const source = try dir.readFileAllocOptions(ctx.io, "weld.zon", ctx.arena, .limited(64 * 1024), .of(u8), 0);

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const weld_zon = std.zon.parse.fromSlice(WeldZon, .{
        .gpa = ctx.arena,
        .arena = ctx.arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.ParseZon => {
            try ctx.err.print("{f}\n", .{diagnostics.fmt("weld.zon")});
            return error.AlreadyReported;
        },
        else => return err,
    };

    return Zig.findRelease(weld_zon.zig) orelse {
        try ctx.err.print("weld.zon: Zig {s} isn't supported, weld supports {s}\n", .{ weld_zon.zig, Zig.supported_versions });
        return error.AlreadyReported;
    };
}

const testing = std.testing;

/// A valid weld.zon with weld's default Zig.
const test_weld_zon = ".{ .zig = \"" ++ Zig.default_release.version ++ "\" }";

test "find: weld.zon and build.c in the current folder" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = test_weld_zon });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = "" });

    const project = try find(ctx);
    defer project.close(testing.io);

    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator()), project.root);
    try testing.expectEqualStrings(try std.fs.path.join(arena.allocator(), &.{ project.root, "weld-out" }), project.out_dir);
    try testing.expectEqual(Language.c, project.language);
    try testing.expectEqualStrings(Zig.default_release.version, project.zig_release.version);
}

test "find: walks up from a subfolder to the root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = test_weld_zon });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.cpp", .data = "" });
    // weld runs two folders below the root.
    var net = try tmp.dir.createDirPathOpen(testing.io, "src/net", .{});
    defer net.close(testing.io);
    var ctx = context.testContext(net, &output.writer);
    ctx.arena = arena.allocator();

    const project = try find(ctx);
    defer project.close(testing.io);

    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator()), project.root);
    try testing.expectEqual(Language.@"c++", project.language);
    // dir is the root too, not the folder weld runs in.
    try project.dir.access(testing.io, "build.cpp", .{});
}

test "find: a build script without weld.zon is an error, even with a weld.zon further up" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // Another project around this one: it must not be picked.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = test_weld_zon });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = "" });
    var app = try tmp.dir.createDirPathOpen(testing.io, "app", .{});
    defer app.close(testing.io);
    try app.writeFile(testing.io, .{ .sub_path = "build.c", .data = "" });
    var ctx = context.testContext(app, &output.writer);
    ctx.arena = arena.allocator();

    try testing.expectError(error.AlreadyReported, find(ctx));

    const app_path = try app.realPathFileAlloc(testing.io, ".", arena.allocator());
    const expected = try std.fmt.allocPrint(arena.allocator(), "build.c found in {s}, but no weld.zon\n", .{app_path});
    try testing.expectEqualStrings(expected, output.written());
}

test "find: weld.zon without a build script is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = test_weld_zon });

    try testing.expectError(error.AlreadyReported, find(ctx));

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const expected = try std.fmt.allocPrint(arena.allocator(), "weld.zon found in {s}, but no build.c or build.cpp\n", .{root});
    try testing.expectEqualStrings(expected, output.written());
}

test "find: both build scripts is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = test_weld_zon });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.c", .data = "" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.cpp", .data = "" });

    try testing.expectError(error.AlreadyReported, find(ctx));

    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    const expected = try std.fmt.allocPrint(arena.allocator(), "both build.c and build.cpp exist in {s}, a project can only have one\n", .{root});
    try testing.expectEqualStrings(expected, output.written());
}

test "readWeldZon: a version weld doesn't support is an error that lists the supported ones" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = ".{ .zig = \"0.0.0\" }" });

    try testing.expectError(error.AlreadyReported, readWeldZon(ctx, tmp.dir));

    try testing.expectEqualStrings("weld.zon: Zig 0.0.0 isn't supported, weld supports " ++ Zig.supported_versions ++ "\n", output.written());
}

test "readWeldZon: a weld.zon without .zig is an error with its line and column" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx = context.testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "weld.zon", .data = ".{}" });

    try testing.expectError(error.AlreadyReported, readWeldZon(ctx, tmp.dir));

    try testing.expectEqualStrings("weld.zon:1:2: error: missing required field zig\n", output.written());
}
