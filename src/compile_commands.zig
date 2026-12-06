const std = @import("std");
const context = @import("context.zig");
const description = @import("description");
const paths = @import("paths.zig");
const build_script = @import("build_script.zig");
const Home = @import("Home.zig");
const Project = @import("Project.zig");

const Context = context.Context;
const Description = description.Description;
const Target = description.Target;

const compile_commands_path = "weld-out/compile_commands.json";

const Entry = struct {
    directory: []const u8,
    file: []const u8,
    arguments: []const []const u8,
};

/// Zig's flags for clangd, one set per language (from `zig_flags.get`). They are passed in, so
/// that the tests don't depend on the machine's Zig.
const ZigFlags = @import("zig_flags.zig").Flags;

/// `home` holds the runtime the build script's entry points to.
pub fn write(ctx: Context, home: Home, project: Project, desc: Description, zig_flags: ZigFlags) !void {
    var entries: std.ArrayList(Entry) = .empty;

    // The build script comes first, so clangd also knows how to read build.c or build.cpp.
    try entries.append(ctx.arena, .{
        .directory = project.root,
        .file = switch (project.language) {
            .c => "build.c",
            .@"c++" => "build.cpp",
        },
        .arguments = try std.mem.concat(ctx.arena, []const u8, &.{
            try build_script.compileCommand(ctx, home, project.language),
            switch (project.language) {
                .c => zig_flags.c_files,
                .@"c++" => zig_flags.cpp_files,
            },
        }),
    });

    for (desc.targets, 0..) |target, index| {
        const sources = try paths.expand(ctx, project.dir, target.sources);
        const linked_includes = try linkedIncludes(ctx.arena, desc, @intCast(index));

        for (sources.files) |file| {
            const arguments = try prepareArguments(ctx, target, linked_includes, sources.directories, zig_flags, file);
            const entry: Entry = .{
                .directory = project.root,
                .file = file,
                .arguments = arguments,
            };

            try entries.append(ctx.arena, entry);
        }
    }

    const json = try std.json.Stringify.valueAlloc(ctx.arena, entries.items, .{ .whitespace = .indent_2 });
    try project.dir.writeFile(ctx.io, .{
        .sub_path = compile_commands_path,
        .data = json,
    });
}

/// The public includes of every library that `desc.targets[index]` links, directly or through
/// other libraries. Each library counts once: the ones it links itself first, then theirs, and so
/// on.
fn linkedIncludes(arena: std.mem.Allocator, desc: Description, index: u32) ![]const []const u8 {
    var includes: std.ArrayList([]const u8) = .empty;
    var visited: std.bit_set.Dynamic = try .initEmpty(arena, desc.targets.len);
    visited.set(index);

    // Targets found but not walked yet. `next` moves forward through it while new ones are added
    // at the end.
    var queue: std.ArrayList(u32) = .empty;
    try queue.append(arena, index);

    var next: usize = 0;
    while (next < queue.items.len) : (next += 1) {
        const from = queue.items[next];
        for (desc.links) |link| {
            if (link.from != from or visited.isSet(link.to)) continue;
            visited.set(link.to);
            try queue.append(arena, link.to);
            try includes.appendSlice(arena, desc.targets[link.to].public_includes);
        }
    }

    return includes.items;
}

/// `linked_includes` are the public includes of the libraries the target links (`linkedIncludes`).
/// `source_directories` are the target's directory entries in `sources`. Each one becomes
/// `-iquote`, so `#include "net/http.h"` works from any depth below it, while `<...>` includes
/// never pick up a project file.
fn prepareArguments(ctx: Context, target: Target, linked_includes: []const []const u8, source_directories: []const []const u8, zig_flags: ZigFlags, file: []const u8) ![]const []const u8 {
    var arguments: std.ArrayList([]const u8) = .empty;
    const is_c = std.mem.eql(u8, std.fs.path.extension(file), ".c");

    if (is_c) {
        try arguments.append(ctx.arena, "clang");
        try arguments.append(ctx.arena, standardFlag(target.c_standard));
    } else {
        try arguments.append(ctx.arena, "clang++");
        try arguments.append(ctx.arena, standardFlag(target.cpp_standard));
    }

    try arguments.append(ctx.arena, "-c");
    try arguments.append(ctx.arena, file);

    // A target's own files use its public includes too, not only the targets that link it.
    for ([_][]const []const u8{ target.includes, target.public_includes, linked_includes }) |list| {
        for (list) |include| {
            try arguments.append(ctx.arena, "-I");
            try arguments.append(ctx.arena, include);
        }
    }

    for (source_directories) |directory| {
        try arguments.append(ctx.arena, "-iquote");
        try arguments.append(ctx.arena, directory);
    }

    try arguments.appendSlice(ctx.arena, if (is_c) zig_flags.c_files else zig_flags.cpp_files);

    return arguments.items;
}

/// Returns the compiler's flag for a C or C++ standard, e.g. "-std=c++20". `inline else` makes one
/// case per standard, so every flag is put together at compile time.
fn standardFlag(standard: anytype) []const u8 {
    return switch (standard) {
        inline else => |s| "-std=" ++ @tagName(s),
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;
const testContext = context.testContext;

fn testTarget(sources: []const []const u8, includes: []const []const u8) Target {
    return .{
        .kind = .executable,
        .name = "app",
        .sources = sources,
        .includes = includes,
        .public_includes = &.{},
        .c_standard = .gnu17,
        .cpp_standard = .@"c++23",
    };
}

/// Checks the arguments `prepareArguments` gives for `file` in `target`.
fn expectArguments(expected: []const []const u8, target: Target, source_directories: []const []const u8, file: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();

    try testing.expectEqualDeep(expected, try prepareArguments(ctx, target, &.{}, source_directories, no_zig_flags, file));
}

const no_zig_flags: ZigFlags = .{ .c_files = &.{}, .cpp_files = &.{} };

// Stand-ins for Zig's real flags, which depend on the machine.
const test_zig_flags: ZigFlags = .{ .c_files = &.{"--zig-c"}, .cpp_files = &.{"--zig-cpp"} };

test "prepareArguments: Zig's flags for the file's language come last" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    const target = testTarget(&.{}, &.{});

    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "clang", "-std=gnu17", "-c", "main.c", "--zig-c" }),
        try prepareArguments(ctx, target, &.{}, &.{}, test_zig_flags, "main.c"),
    );
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "clang++", "-std=c++23", "-c", "main.cpp", "--zig-cpp" }),
        try prepareArguments(ctx, target, &.{}, &.{}, test_zig_flags, "main.cpp"),
    );
}

test "prepareArguments: C files use clang, C++ files clang++" {
    const target = testTarget(&.{}, &.{});

    try expectArguments(&.{ "clang", "-std=gnu17", "-c", "main.c" }, target, &.{}, "main.c");
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.cc" }, target, &.{}, "main.cc");
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.cpp" }, target, &.{}, "main.cpp");
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.cxx" }, target, &.{}, "main.cxx");
    try expectArguments(&.{ "clang++", "-std=c++23", "-c", "main.c++" }, target, &.{}, "main.c++");
}

test "prepareArguments: the standards come from the target" {
    var target = testTarget(&.{}, &.{});
    target.c_standard = .c11;
    target.cpp_standard = .@"c++20";

    try expectArguments(&.{ "clang", "-std=c11", "-c", "main.c" }, target, &.{}, "main.c");
    try expectArguments(&.{ "clang++", "-std=c++20", "-c", "main.cpp" }, target, &.{}, "main.cpp");
}

test "prepareArguments: every include gets its own -I, in order" {
    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "include/" },
        testTarget(&.{}, &.{"include/"}),
        &.{},
        "main.c",
    );
    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "include/", "-I", "deps/json/" },
        testTarget(&.{}, &.{ "include/", "deps/json/" }),
        &.{},
        "main.c",
    );
}

test "prepareArguments: a target's own public includes get -I too, after its includes" {
    var target = testTarget(&.{}, &.{"internal/"});
    target.public_includes = &.{"include/"};

    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "internal/", "-I", "include/" },
        target,
        &.{},
        "main.c",
    );
}

test "prepareArguments: linked libraries' includes come after the target's own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    var target = testTarget(&.{}, &.{"internal/"});
    target.public_includes = &.{"include/"};

    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "clang", "-std=gnu17", "-c", "main.c", "-I", "internal/", "-I", "include/", "-I", "shapes/include/" }),
        try prepareArguments(ctx, target, &.{"shapes/include/"}, &.{}, no_zig_flags, "main.c"),
    );
}

test "linkedIncludes: follows links through the chain, and counts every library once" {
    // app links shapes and ui, which both link math: math is reached twice, but listed once.
    const includes = [_][]const u8{ "app/", "shapes/", "ui/", "math/" };
    var targets: [4]Target = undefined;
    for (&targets, 0..) |*target, i| {
        target.* = testTarget(&.{}, &.{});
        target.public_includes = includes[i .. i + 1];
    }
    const desc: Description = .{
        .version = description.current_version,
        .targets = &targets,
        .links = &.{
            .{ .from = 0, .to = 1 },
            .{ .from = 0, .to = 2 },
            .{ .from = 1, .to = 3 },
            .{ .from = 2, .to = 3 },
        },
    };

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectEqualDeep(@as([]const []const u8, &.{ "shapes/", "ui/", "math/" }), try linkedIncludes(arena.allocator(), desc, 0));
    try testing.expectEqualDeep(@as([]const []const u8, &.{"math/"}), try linkedIncludes(arena.allocator(), desc, 1));
    try testing.expectEqualDeep(@as([]const []const u8, &.{}), try linkedIncludes(arena.allocator(), desc, 3));
}

test "prepareArguments: every source directory gets its own -iquote, after the includes" {
    try expectArguments(
        &.{ "clang", "-std=gnu17", "-c", "src/main.c", "-I", "include/", "-iquote", "src", "-iquote", "lib" },
        testTarget(&.{}, &.{"include/"}),
        &.{ "src", "lib" },
        "src/main.c",
    );
}

/// The runtime's include folder in Home.for_tests, as build_script.compileCommand gives it.
const test_runtime_include = Home.for_tests.runtime_dir ++ std.fs.path.sep_str ++ "include";

test "write: one entry for every file of every target" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    // weld runs in another folder: everything must go through the project, not ctx.cwd.
    var elsewhere = try tmp.dir.createDirPathOpen(testing.io, "elsewhere", .{});
    defer elsewhere.close(testing.io);
    var ctx = testContext(elsewhere, &output.writer);
    ctx.arena = arena.allocator();
    for ([_][]const u8{ "weld-out", "src", "net" }) |dir| try tmp.dir.createDirPath(testing.io, dir);
    for ([_][]const u8{ "src/main.cpp", "src/util.c", "net/http.c" }) |file| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = "" });
    }
    const project = Project.forTests(tmp.dir, .c);

    try write(ctx, Home.for_tests, project, .{
        .version = description.current_version,
        .targets = &.{
            testTarget(&.{"src/"}, &.{"include/"}),
            testTarget(&.{"net/"}, &.{}),
        },
        .links = &.{},
    }, test_zig_flags);

    // The path is spelled out because clangd only finds a file with exactly this name.
    const json = try tmp.dir.readFileAlloc(testing.io, "weld-out/compile_commands.json", ctx.arena, .unlimited);
    const entries = try std.json.parseFromSliceLeaky([]const Entry, ctx.arena, json, .{});

    const root = project.root;

    // File paths are in the system's own form: src/main.cpp, or src\main.cpp on Windows.
    const main_cpp = "src" ++ std.fs.path.sep_str ++ "main.cpp";
    const util_c = "src" ++ std.fs.path.sep_str ++ "util.c";
    const http_c = "net" ++ std.fs.path.sep_str ++ "http.c";

    try testing.expectEqualDeep(@as([]const Entry, &.{
        .{ .directory = root, .file = "build.c", .arguments = &.{ "clang", "-std=gnu17", "-isystem", test_runtime_include, "-c", "build.c", "--zig-c" } },
        .{ .directory = root, .file = main_cpp, .arguments = &.{ "clang++", "-std=c++23", "-c", main_cpp, "-I", "include/", "-iquote", "src", "--zig-cpp" } },
        .{ .directory = root, .file = util_c, .arguments = &.{ "clang", "-std=gnu17", "-c", util_c, "-I", "include/", "-iquote", "src", "--zig-c" } },
        .{ .directory = root, .file = http_c, .arguments = &.{ "clang", "-std=gnu17", "-c", http_c, "-iquote", "net", "--zig-c" } },
    }), entries);
}

test "write: a build.cpp gets clang++ and C++23" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "weld-out");

    try write(ctx, Home.for_tests, Project.forTests(tmp.dir, .@"c++"), .{ .version = description.current_version, .targets = &.{}, .links = &.{} }, test_zig_flags);

    const json = try tmp.dir.readFileAlloc(testing.io, compile_commands_path, ctx.arena, .unlimited);
    const entries = try std.json.parseFromSliceLeaky([]const Entry, ctx.arena, json, .{});

    try testing.expectEqual(1, entries.len);
    try testing.expectEqualStrings("build.cpp", entries[0].file);
    try testing.expectEqualDeep(
        @as([]const []const u8, &.{ "clang++", "-std=c++23", "-isystem", test_runtime_include, "-c", "build.cpp", "--zig-cpp" }),
        entries[0].arguments,
    );
}

test "write: a missing source is reported and no file is written" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var output: std.Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    var ctx = testContext(tmp.dir, &output.writer);
    ctx.arena = arena.allocator();
    try tmp.dir.createDirPath(testing.io, "weld-out");

    try testing.expectError(error.AlreadyReported, write(ctx, Home.for_tests, Project.forTests(tmp.dir, .c), .{
        .version = description.current_version,
        .targets = &.{testTarget(&.{"src/"}, &.{})},
        .links = &.{},
    }, test_zig_flags));

    try testing.expectEqualStrings("source 'src/' not found\n", output.written());
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, compile_commands_path, .{}));
}
